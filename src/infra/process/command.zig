//! Runs subprocesses with bounded output capture and timeout enforcement.
//! Every command runs in its own process tree (see process_tree.zig): on
//! timeout, cancellation, or output-limit truncation the whole tree is
//! terminated, not just the direct child. The timeout and cancellation stay
//! in force until the direct child exits, even after it closed its output.
const std = @import("std");
const cancellation = @import("cancellation");
const process_tree = @import("process_tree.zig");

/// Grace period between SIGTERM and SIGKILL when a command tree is terminated.
pub const termination_grace_ms = process_tree.termination_grace_ms;

/// Default byte cap for stdout and stderr capture.
pub const output_limit: usize = 1024 * 1024;
/// When a cancellation token is present, the output wait is capped to this many
/// milliseconds so a silent (no-output) subprocess still lets the loop re-check
/// cancellation roughly this often, instead of blocking until the child exits or
/// the full command deadline elapses. Bounds worst-case cancellation latency.
const cancellation_poll_interval_ms: i64 = 50;
/// First and largest sleep between non-blocking exit checks once both pipes
/// reached EOF. Starting small keeps the usual "pipes close, then the process
/// exits" case fast; the cap bounds timeout and cancellation latency.
const exit_poll_initial_ms: i64 = 1;
const exit_poll_max_ms: i64 = 50;
/// How long the output pipes may stay open after the direct child has exited.
/// A pipe that outlives the child is held by a descendant the child left
/// behind (`sh -c 'sleep 600 & exit 0'`); waiting for it would turn a finished
/// command into a timeout and discard its output. Everything the child itself
/// wrote is already in the pipe when it exits, so this only has to cover the
/// time it takes to read that backlog.
const orphaned_pipe_grace_ms: i64 = 250;
/// Upper bound on one output wait, so the loop notices the direct child's exit
/// (and, with a token, a cancellation) even when nothing is written.
const exit_check_interval_ms: i64 = cancellation_poll_interval_ms;
/// Stable label describing output-limit behavior in result contracts.
pub const output_limit_mode = "truncate_on_limit";

/// Owned process output captured after applying byte limits and termination policy.
const OwnedOutput = struct {
    bytes: []u8,
    truncated: bool,
};

/// Owned result of a subprocess run; caller must deinit captured streams.
pub const RunResult = struct {
    term: std.process.Child.Term,
    stdout: []u8,
    stderr: []u8,
    stdout_truncated: bool = false,
    stderr_truncated: bool = false,
    stdout_limit: usize = output_limit,
    stderr_limit: usize = output_limit,
    duration_ms: i64 = 0,

    /// Frees captured stdout and stderr buffers and clears the consumed slices.
    pub fn deinit(self: *RunResult, allocator: std.mem.Allocator) void {
        // Only release owned state here to avoid invalidating borrowed data.
        allocator.free(self.stdout);
        allocator.free(self.stderr);
        self.stdout = emptyMutableBytes();
        self.stderr = emptyMutableBytes();
        self.stdout_truncated = false;
        self.stderr_truncated = false;
        self.duration_ms = 0;
    }

    /// True when the process exited with status code zero.
    pub fn succeeded(self: RunResult) bool {
        return switch (self.term) {
            .exited => |code| code == 0,
            else => false,
        };
    }
};

/// Runs argv with default stdout/stderr limits.
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    argv: []const []const u8,
    timeout_ms: i64,
) !RunResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return runWithOutputLimit(allocator, io, cwd, argv, timeout_ms, output_limit, output_limit);
}

/// Runs argv with explicit stdout/stderr caps and timeout enforcement.
pub fn runWithOutputLimit(
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    argv: []const []const u8,
    timeout_ms: i64,
    stdout_limit: usize,
    stderr_limit: usize,
) !RunResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return runWithOutputLimitCancellable(allocator, io, cwd, argv, timeout_ms, stdout_limit, stderr_limit, null);
}

/// Runs argv with explicit stdout/stderr caps, timeout enforcement, and optional cooperative cancellation.
pub fn runWithOutputLimitCancellable(
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    argv: []const []const u8,
    timeout_ms: i64,
    stdout_limit: usize,
    stderr_limit: usize,
    token: ?cancellation.Token,
) !RunResult {
    return runWithOutputLimitCancellableEnv(allocator, io, cwd, argv, timeout_ms, stdout_limit, stderr_limit, token, null);
}

/// Runs argv as `runWithOutputLimitCancellable`, additionally replacing the
/// child environment when `environ_map` is non-null. A null map preserves the
/// default behavior of inheriting the parent environment; a non-null map (built
/// by the caller from an allowlist) becomes the child's complete environment.
pub fn runWithOutputLimitCancellableEnv(
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    argv: []const []const u8,
    timeout_ms: i64,
    stdout_limit: usize,
    stderr_limit: usize,
    token: ?cancellation.Token,
    environ_map: ?*const std.process.Environ.Map,
) !RunResult {
    if (isCancelled(token)) return error.Cancelled;
    // argv is passed to the OS verbatim: zigars never reads a script to pick an
    // interpreter, so a file runs only if the OS itself would execute it (it is
    // executable, and any `#!` line is honored by the kernel, not by zigars).
    var tree = try process_tree.ProcessTree.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = environ_map,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    var child_active = true;
    // Error paths (deadline, read errors, OOM) tear down the whole tree; the
    // multi-reader deinit below runs first and cancels pending pipe reads.
    defer if (child_active) tree.terminate(io);

    var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(allocator, io, multi_reader_buffer.toStreams(), &.{ tree.child.stdout.?, tree.child.stderr.? });
    defer multi_reader.deinit();

    const stdout_reader = multi_reader.reader(0);
    const stderr_reader = multi_reader.reader(1);
    var stdout_truncated = false;
    var stderr_truncated = false;
    var term: std.process.Child.Term = .{ .unknown = 0 };
    const deadline = CommandDeadline.start(io, timeout_ms);
    var progress: ProgressCounter = .{ .argv = argv };
    // Elapsed time at which the direct child was first seen to have exited
    // while an output pipe was still open.
    var child_exit_seen_ms: ?i64 = null;
    var pipes_orphaned = false;

    while (true) {
        if (isCancelled(token)) {
            multi_reader.batch.cancel(io);
            tree.terminate(io);
            child_active = false;
            return error.Cancelled;
        }
        if (token) |value| progress.report(value, stdout_reader.buffered(), stderr_reader.buffered(), deadline.elapsedMs(io));
        const remaining_ms = deadline.remainingMs(io) orelse return error.Timeout;
        if (child_exit_seen_ms) |seen_ms| {
            if (deadline.elapsedMs(io) - seen_ms >= orphaned_pipe_grace_ms) {
                // The command itself is done; only a descendant still holds
                // the pipes. Stop reading, kill what is left of the process
                // group while the unreaped child still names it, then collect
                // the child's real exit status (it is a zombie, so the wait
                // returns at once).
                multi_reader.batch.cancel(io);
                tree.killGroup();
                term = try tree.wait(io);
                child_active = false;
                pipes_orphaned = true;
                break;
            }
        } else if (tree.exitedUnreaped()) {
            child_exit_seen_ms = deadline.elapsedMs(io);
        }
        // Cap the wait so a quiet subprocess still wakes the loop to observe
        // a cancellation, the direct child's exit, and the real deadline.
        const wait_ms = @min(remaining_ms, exit_check_interval_ms);
        const timeout = std.Io.Timeout{ .duration = .{ .clock = .awake, .raw = std.Io.Duration.fromMilliseconds(@max(1, wait_ms)) } };
        multi_reader.fill(64, timeout) catch |err| switch (err) {
            error.EndOfStream => break,
            // Poll-interval timeout with a quiet child: loop back to re-check
            // cancellation and the real deadline (enforced at the loop top).
            error.Timeout => continue,
            else => |e| return e,
        };
        if (stdout_reader.buffered().len > stdout_limit) stdout_truncated = true;
        if (stderr_reader.buffered().len > stderr_limit) stderr_truncated = true;
        if (stdout_truncated or stderr_truncated) {
            // Stop background reads before terminating the tree to avoid hanging batch waiters.
            multi_reader.batch.cancel(io);
            tree.terminate(io);
            child_active = false;
            break;
        }
    }

    if (!stdout_truncated and !stderr_truncated and !pipes_orphaned) {
        try multi_reader.checkAnyError();
        // Both pipes reached EOF, but the child can close or redirect its
        // stdout and stderr and keep running. A blocking wait here would
        // ignore the deadline and the cancellation token, so poll for exit
        // and keep enforcing both until the child is gone.
        var poll_ms = exit_poll_initial_ms;
        while (true) {
            if (try tree.pollExit(io)) |exit_term| {
                term = exit_term;
                child_active = false;
                break;
            }
            if (isCancelled(token)) {
                tree.terminate(io);
                child_active = false;
                return error.Cancelled;
            }
            if (token) |value| progress.report(value, stdout_reader.buffered(), stderr_reader.buffered(), deadline.elapsedMs(io));
            // The deferred terminate stops the tree on timeout.
            const remaining_ms = deadline.remainingMs(io) orelse return error.Timeout;
            try io.sleep(std.Io.Duration.fromMilliseconds(@min(poll_ms, remaining_ms)), .awake);
            poll_ms = @min(poll_ms * 2, exit_poll_max_ms);
        }
    }

    const stdout = try takeOwnedLimited(&multi_reader, allocator, 0, stdout_limit);
    var stdout_owned = true;
    defer if (stdout_owned) allocator.free(stdout.bytes);
    const stderr = try takeOwnedLimited(&multi_reader, allocator, 1, stderr_limit);
    var stderr_owned = true;
    defer if (stderr_owned) allocator.free(stderr.bytes);

    stdout_owned = false;
    stderr_owned = false;
    return .{
        .term = term,
        .stdout = stdout.bytes,
        .stderr = stderr.bytes,
        .stdout_truncated = stdout_truncated or stdout.truncated,
        .stderr_truncated = stderr_truncated or stderr.truncated,
        .stdout_limit = stdout_limit,
        .stderr_limit = stderr_limit,
        .duration_ms = deadline.elapsedMs(io),
    };
}

/// Counts captured output lines incrementally and reports them through the
/// cancellation token while the caller waits on the subprocess.
const ProgressCounter = struct {
    argv: []const []const u8,
    stdout: LineCount = .{},
    stderr: LineCount = .{},

    const LineCount = struct {
        scanned: usize = 0,
        lines: u64 = 0,

        /// Counts newlines in bytes captured since the previous call. Capture
        /// only grows (nothing is consumed while the child runs).
        fn update(self: *LineCount, captured: []const u8) void {
            if (captured.len <= self.scanned) return;
            self.lines += std.mem.countScalar(u8, captured[self.scanned..], '\n');
            self.scanned = captured.len;
        }
    };

    fn report(self: *ProgressCounter, token: cancellation.Token, stdout: []const u8, stderr: []const u8, elapsed_ms: i64) void {
        self.stdout.update(stdout);
        self.stderr.update(stderr);
        token.reportProgress(.{
            .argv = self.argv,
            .elapsed_ms = @intCast(@max(0, elapsed_ms)),
            .stdout_lines = self.stdout.lines,
            .stderr_lines = self.stderr.lines,
            .stdout_bytes = stdout.len,
            .stderr_bytes = stderr.len,
        });
    }
};

fn isCancelled(token: ?cancellation.Token) bool {
    return if (token) |value| value.isCancelled() else false;
}

/// Returns a stable empty mutable slice for consumed process output.
fn emptyMutableBytes() []u8 {
    return @constCast((&[_]u8{})[0..]);
}

/// Monotonic deadline helper for subprocess timeout calculations.
const CommandDeadline = struct {
    started_ns: i128,
    deadline_ns: i128,

    fn start(io: std.Io, timeout_ms: i64) CommandDeadline {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const started_ns = monotonicNs(io);
        const clamped_timeout_ms: i128 = @max(0, @as(i128, timeout_ms));
        const timeout_ns = clamped_timeout_ms *| @as(i128, std.time.ns_per_ms);
        return .{
            .started_ns = started_ns,
            .deadline_ns = started_ns +| timeout_ns,
        };
    }

    fn remainingMs(self: CommandDeadline, io: std.Io) ?i64 {
        return self.remainingMsAt(monotonicNs(io));
    }

    fn remainingMsAt(self: CommandDeadline, now_ns: i128) ?i64 {
        const clamped_now = @max(now_ns, self.started_ns);
        if (clamped_now >= self.deadline_ns) return null;
        const remaining_ns = self.deadline_ns - clamped_now;
        return @intCast(@divTrunc(remaining_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms));
    }

    fn elapsedMs(self: CommandDeadline, io: std.Io) i64 {
        const clamped_now = @max(monotonicNs(io), self.started_ns);
        const elapsed_ns = clamped_now - self.started_ns;
        return @intCast(@divTrunc(elapsed_ns, std.time.ns_per_ms));
    }
};

fn monotonicNs(io: std.Io) i128 {
    return @intCast(std.Io.Clock.now(.awake, io).nanoseconds);
}

/// Transfers captured bytes into owned output after enforcing the byte limit.
fn takeOwnedLimited(multi_reader: *std.Io.File.MultiReader, allocator: std.mem.Allocator, index: usize, limit: usize) !OwnedOutput {
    const bytes = try multi_reader.toOwnedSlice(index);
    var bytes_owned = true;
    defer if (bytes_owned) allocator.free(bytes);
    if (bytes.len <= limit) {
        bytes_owned = false;
        return .{ .bytes = bytes, .truncated = false };
    }

    // Preserve deterministic upper bounds even if read buffers raced past `limit`.
    const trimmed = try allocator.dupe(u8, bytes[0..limit]);
    allocator.free(bytes);
    bytes_owned = false;
    return .{ .bytes = trimmed, .truncated = true };
}

/// Classifies process errors into stable user-facing categories.
pub fn errorKind(err: anyerror) []const u8 {
    // Preserve a single error-shaping path so callers receive consistent metadata.
    return switch (err) {
        error.Timeout => "timeout",
        error.StreamTooLong => "output_limit",
        error.FileNotFound => "executable_not_found",
        error.AccessDenied, error.PermissionDenied => "permission",
        else => "execution",
    };
}

/// True when an error came from bounded output capture.
pub fn isOutputLimitError(err: anyerror) bool {
    return err == error.StreamTooLong;
}

/// True when an error came from timeout enforcement.
pub fn isTimeoutError(err: anyerror) bool {
    return err == error.Timeout;
}

/// Splits shell-like extra arguments into an owned argv list.
/// Handles single/double quoting and backslash escaping but does NOT perform
/// variable expansion, glob expansion, or any shell interpolation — the result
/// is always passed directly to execve without a shell intermediary.
/// Caller owns the returned slice; each element must also be freed.
/// Returns InvalidArguments on an unclosed quote or trailing backslash.
pub fn splitArgs(allocator: std.mem.Allocator, text: ?[]const u8) ![]const []const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var list: std.ArrayList([]const u8) = .empty;
    var current: std.ArrayList(u8) = .empty;
    errdefer {
        for (list.items) |arg| allocator.free(arg);
        list.deinit(allocator);
        current.deinit(allocator);
    }
    if (text) |value| {
        var quote: ?u8 = null;
        var escaping = false;
        var in_token = false;
        for (value) |c| {
            if (escaping) {
                try current.append(allocator, c);
                in_token = true;
                escaping = false;
                continue;
            }
            if (c == '\\') {
                escaping = true;
                in_token = true;
                continue;
            }
            if (quote) |q| {
                if (c == q) {
                    quote = null;
                } else {
                    try current.append(allocator, c);
                }
                in_token = true;
                continue;
            }
            switch (c) {
                '\'', '"' => {
                    quote = c;
                    in_token = true;
                },
                ' ', '\t', '\r', '\n' => {
                    if (in_token) {
                        try finishArg(allocator, &list, &current);
                        in_token = false;
                    }
                },
                else => {
                    try current.append(allocator, c);
                    in_token = true;
                },
            }
        }
        if (escaping or quote != null) return error.InvalidArguments;
        if (in_token) try finishArg(allocator, &list, &current);
    }
    return list.toOwnedSlice(allocator);
}

/// Completes the current argument token while parsing a shell command line.
fn finishArg(allocator: std.mem.Allocator, list: *std.ArrayList([]const u8), current: *std.ArrayList(u8)) !void {
    const arg = try current.toOwnedSlice(allocator);
    var arg_owned = true;
    defer if (arg_owned) allocator.free(arg);
    try list.append(allocator, arg);
    arg_owned = false;
}

/// Concatenates two borrowed argv lists into an owned argv slice.
pub fn joinArgv(allocator: std.mem.Allocator, base: []const []const u8, extra: []const []const u8) ![]const []const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var out = try std.ArrayList([]const u8).initCapacity(allocator, base.len + extra.len);
    var out_owned = true;
    defer if (out_owned) out.deinit(allocator);
    try out.appendSlice(allocator, base);
    try out.appendSlice(allocator, extra);
    const argv = try out.toOwnedSlice(allocator);
    out_owned = false;
    return argv;
}

/// Formats command output and captured stderr/stdout into a caller-owned text block.
pub fn formatRunResult(allocator: std.mem.Allocator, title: []const u8, result: RunResult) ![]u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return std.fmt.allocPrint(allocator,
        \\{s}
        \\status: {s}
        \\
        \\stdout{s}:
        \\{s}
        \\
        \\stderr{s}:
        \\{s}
        \\
    , .{
        title,
        termText(result.term),
        if (result.stdout_truncated) " (truncated)" else "",
        result.stdout,
        if (result.stderr_truncated) " (truncated)" else "",
        result.stderr,
    });
}

/// Converts child termination state to stable text.
pub fn termText(term: std.process.Child.Term) []const u8 {
    return switch (term) {
        .exited => |code| if (code == 0) "exit 0" else "non-zero exit",
        .signal => "signal",
        .stopped => "stopped",
        .unknown => "unknown",
    };
}

test "run result deinit clears consumed output slices" {
    var result = RunResult{
        .term = .{ .exited = 0 },
        .stdout = try std.testing.allocator.dupe(u8, "stdout"),
        .stderr = try std.testing.allocator.dupe(u8, "stderr"),
        .stdout_truncated = true,
        .stderr_truncated = true,
        .duration_ms = 42,
    };

    result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), result.stdout.len);
    try std.testing.expectEqual(@as(usize, 0), result.stderr.len);
    try std.testing.expect(!result.stdout_truncated);
    try std.testing.expect(!result.stderr_truncated);
    try std.testing.expectEqual(@as(i64, 0), result.duration_ms);

    result.deinit(std.testing.allocator);
}

test "command deadline uses monotonic clamped remaining time" {
    const ns_per_ms: i128 = std.time.ns_per_ms;
    const deadline = CommandDeadline{
        .started_ns = 10 * ns_per_ms,
        .deadline_ns = 13 * ns_per_ms,
    };

    try std.testing.expectEqual(@as(i64, 3), deadline.remainingMsAt(9 * ns_per_ms).?);
    try std.testing.expectEqual(@as(i64, 1), deadline.remainingMsAt(12 * ns_per_ms + 1).?);
    try std.testing.expect(deadline.remainingMsAt(13 * ns_per_ms) == null);
}
