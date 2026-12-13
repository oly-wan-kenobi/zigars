//! InteractiveProcess port implementation: a subprocess whose stdin zigars
//! writes and whose stdout it reads while it runs (the Zig build server
//! protocol, `zig build --listen=-`).
//!
//! It shares the command runner's guarantees: the child runs in its own
//! process tree (process_tree.zig) that timeout, cancellation, an output
//! limit, or `deinit` terminate as a whole; one deadline covers the session
//! from spawn to exit; the environment follows the request's policy; and every
//! blocking call (a write, a read, the final wait) runs between the
//! cancellation token's beginBlocking/endBlocking, touching only the session,
//! so the stdio dispatcher can release its runtime lock meanwhile. stderr is
//! drained whenever the session waits, so a chatty child cannot block on a
//! full pipe; its first `max_stderr_bytes` are kept.
const std = @import("std");

const ports = @import("../../app/ports.zig");
const child_env_mod = @import("child_env.zig");
const command = @import("command.zig");
const command_runner = @import("command_runner.zig");
const process_tree = @import("process_tree.zig");

/// Most stdout bytes a session reads when the request sets no limit.
pub const default_stdout_limit: usize = 64 * 1024 * 1024;
/// With a cancellation token, waits are cut into slices this long so a quiet
/// child still lets the session observe a cancellation.
const poll_interval_ms: i64 = 50;
/// Largest sleep between exit checks once the child closed its output.
const exit_poll_max_ms: i64 = 50;

/// InteractiveProcess port backed by real child processes. Borrowed state
/// (counters, environments) must outlive the runner.
pub const Runner = struct {
    io: std.Io,
    default_cwd: []const u8,
    default_timeout_ms: i64,
    command_calls: ?*usize = null,
    cancellation_token: ?ports.CancellationToken = null,
    count_command_calls: bool = true,
    child_env: ?*const child_env_mod.ChildEnv = null,
    trace: ?ports.TraceEnvironment = null,

    const Self = @This();

    /// Takes the same options as the command runner for the same call.
    pub fn init(options: command_runner.Options) Self {
        return .{
            .io = options.io,
            .default_cwd = options.default_cwd,
            .default_timeout_ms = options.default_timeout_ms,
            .command_calls = options.command_calls,
            .cancellation_token = options.cancellation_token,
            .count_command_calls = options.count_command_calls,
            .child_env = options.child_env,
            .trace = options.trace,
        };
    }

    /// Exposes this runner through the app port vtable.
    pub fn port(self: *Self) ports.InteractiveProcess {
        return .{ .ptr = self, .vtable = &.{ .start = start } };
    }

    fn start(ptr: *anyopaque, allocator: std.mem.Allocator, request: ports.InteractiveRequest) ports.PortError!ports.InteractiveSession {
        const self: *Self = @ptrCast(@alignCast(ptr));
        if (self.cancellation_token) |token| {
            if (token.isCancelled()) return error.Cancelled;
        }
        // Same rule as `command_runner.Runner.run`: an argument with an
        // embedded NUL would run as something other than what was checked.
        if (command_runner.argvHasNul(request.argv)) return error.InvalidRequest;
        if (self.count_command_calls) {
            if (self.command_calls) |counter| counter.* += 1;
        }
        const timeout_ms = if (request.timeout_ms) |value| std.math.cast(i64, value) orelse std.math.maxInt(i64) else self.default_timeout_ms;
        var fallback_env: ?child_env_mod.Map = null;
        defer if (fallback_env) |*map| map.deinit();
        const environ_map = command_runner.resolveEnviron(self.child_env, if (self.trace) |*value| value else null, request.env, allocator, &fallback_env) catch return error.OutOfMemory;

        const session = try allocator.create(Session);
        errdefer allocator.destroy(session);
        const argv = try dupeArgv(allocator, request.argv);
        errdefer freeArgv(allocator, argv);
        const tree = process_tree.ProcessTree.spawn(self.io, .{
            .argv = argv,
            .cwd = .{ .path = request.cwd orelse self.default_cwd },
            .environ_map = environ_map,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        }) catch |err| return command_runner.mapPortError(err);
        session.* = .{
            .allocator = allocator,
            .io = self.io,
            .argv = argv,
            .tree = tree,
            .token = self.cancellation_token,
            .deadline = .start(self.io, timeout_ms),
            .stdout_limit = request.max_stdout_bytes orelse default_stdout_limit,
            .stderr_limit = request.max_stderr_bytes orelse command.output_limit,
        };
        session.multi_reader.init(allocator, self.io, session.multi_reader_buffer.toStreams(), &.{ session.tree.child.stdout.?, session.tree.child.stderr.? });
        return session.port();
    }
};

/// One running session; heap-allocated so the reader state stays in place.
const Session = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    tree: process_tree.ProcessTree,
    /// The child has not been reaped or terminated yet.
    alive: bool = true,
    token: ?ports.CancellationToken,
    deadline: Deadline,
    multi_reader: std.Io.File.MultiReader = undefined,
    multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined,
    stdout_read: usize = 0,
    stdout_limit: usize,
    stderr: std.ArrayList(u8) = .empty,
    stderr_limit: usize,
    stderr_truncated: bool = false,
    /// Exit status, set once the child is reaped.
    term: std.process.Child.Term = .{ .unknown = 0 },

    fn port(self: *Session) ports.InteractiveSession {
        return .{ .ptr = self, .vtable = &.{
            .write = write,
            .read_exact = readExact,
            .report_progress = reportProgress,
            .finish = finish,
            .deinit = deinit,
        } };
    }

    fn write(ptr: *anyopaque, bytes: []const u8) ports.PortError!void {
        const self: *Session = @ptrCast(@alignCast(ptr));
        if (self.cancelled()) return self.stop(error.Cancelled);
        const stdin = self.tree.child.stdin orelse return error.BrokenPipe;
        self.beginBlocking();
        defer self.endBlocking();
        stdin.writeStreamingAll(self.io, bytes) catch |err| return command_runner.mapPortError(err);
    }

    fn readExact(ptr: *anyopaque, buffer: []u8) ports.PortError!void {
        const self: *Session = @ptrCast(@alignCast(ptr));
        if (self.stdout_limit - @min(self.stdout_limit, self.stdout_read) < buffer.len) return self.stop(error.StreamTooLong);
        self.beginBlocking();
        defer self.endBlocking();
        const stdout = self.multi_reader.reader(0);
        while (stdout.bufferedLen() < buffer.len) {
            if (self.cancelled()) return self.stop(error.Cancelled);
            if (self.streamEnded(0)) return error.EndOfStream;
            self.fillOnce() catch |err| switch (err) {
                error.EndOfStream => return error.EndOfStream,
                else => |e| return e,
            };
        }
        @memcpy(buffer, stdout.buffered()[0..buffer.len]);
        stdout.toss(buffer.len);
        self.stdout_read += buffer.len;
    }

    fn reportProgress(ptr: *anyopaque, step: ports.StepProgress) void {
        const self: *Session = @ptrCast(@alignCast(ptr));
        const token = self.token orelse return;
        token.reportProgress(.{ .argv = self.argv, .elapsed_ms = @intCast(@max(0, self.deadline.elapsedMs(self.io))), .step = step });
    }

    fn finish(ptr: *anyopaque, allocator: std.mem.Allocator) ports.PortError!ports.InteractiveResult {
        const self: *Session = @ptrCast(@alignCast(ptr));
        if (self.tree.child.stdin) |stdin| {
            stdin.close(self.io);
            self.tree.child.stdin = null;
        }
        {
            self.beginBlocking();
            defer self.endBlocking();
            // Drain both pipes to EOF (stdout left unread is discarded), then
            // wait for exit; the deadline and the token stay in force.
            while (true) {
                if (self.cancelled()) return self.stop(error.Cancelled);
                self.fillOnce() catch |err| switch (err) {
                    error.EndOfStream => break,
                    else => |e| return e,
                };
                const stdout = self.multi_reader.reader(0);
                stdout.toss(stdout.bufferedLen());
            }
            var poll_ms: i64 = 1;
            while (self.alive) {
                if (self.tree.pollExit(self.io) catch |err| return self.stop(command_runner.mapPortError(err))) |term| {
                    self.alive = false;
                    self.term = term;
                    break;
                }
                if (self.cancelled()) return self.stop(error.Cancelled);
                const remaining = self.deadline.remainingMs(self.io) orelse return self.stop(error.Timeout);
                self.io.sleep(std.Io.Duration.fromMilliseconds(@min(poll_ms, remaining)), .awake) catch {};
                poll_ms = @min(poll_ms * 2, exit_poll_max_ms);
            }
        }
        return .{
            .term = commandTerm(self.term),
            .stderr = try allocator.dupe(u8, self.stderr.items),
            .stderr_truncated = self.stderr_truncated,
            .duration_ms = @intCast(@max(0, self.deadline.elapsedMs(self.io))),
            .owns_stderr = true,
        };
    }

    fn deinit(ptr: *anyopaque) void {
        const self: *Session = @ptrCast(@alignCast(ptr));
        const allocator = self.allocator;
        // Stop the background reads before the tree goes away.
        self.multi_reader.deinit();
        if (self.alive) self.tree.terminate(self.io);
        if (self.tree.child.stdin) |stdin| stdin.close(self.io);
        self.stderr.deinit(allocator);
        freeArgv(allocator, self.argv);
        allocator.destroy(self);
    }

    /// Waits once for more output within the deadline (in slices when a token
    /// can cancel), then moves new stderr into the kept prefix.
    fn fillOnce(self: *Session) ports.PortError!void {
        const remaining = self.deadline.remainingMs(self.io) orelse return self.stop(error.Timeout);
        const wait_ms = if (self.token != null) @min(remaining, poll_interval_ms) else remaining;
        const timeout: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = std.Io.Duration.fromMilliseconds(@max(1, wait_ms)) } };
        self.multi_reader.fill(64, timeout) catch |err| switch (err) {
            error.EndOfStream => return error.EndOfStream,
            error.Timeout => {},
            else => return self.stop(error.Unavailable),
        };
        try self.keepStderr();
    }

    fn keepStderr(self: *Session) ports.PortError!void {
        const stderr = self.multi_reader.reader(1);
        const bytes = stderr.buffered();
        const room = self.stderr_limit - @min(self.stderr_limit, self.stderr.items.len);
        if (bytes.len > room) self.stderr_truncated = true;
        try self.stderr.appendSlice(self.allocator, bytes[0..@min(room, bytes.len)]);
        stderr.toss(bytes.len);
    }

    /// True once stream `index` reached EOF or failed.
    fn streamEnded(self: *Session, index: usize) bool {
        return self.multi_reader.streams.contexts()[index].err != null;
    }

    fn cancelled(self: *Session) bool {
        const token = self.token orelse return false;
        return token.isCancelled();
    }

    /// Terminates the tree and returns `err`.
    fn stop(self: *Session, err: ports.PortError) ports.PortError {
        if (self.alive) {
            self.multi_reader.batch.cancel(self.io);
            self.tree.terminate(self.io);
            self.alive = false;
        }
        return err;
    }

    fn beginBlocking(self: *Session) void {
        if (self.token) |token| token.beginBlocking();
    }

    fn endBlocking(self: *Session) void {
        if (self.token) |token| token.endBlocking();
    }
};

/// Monotonic session deadline.
const Deadline = struct {
    started_ns: i96,
    deadline_ns: i96,

    fn start(io: std.Io, timeout_ms: i64) Deadline {
        const now = std.Io.Clock.now(.awake, io).nanoseconds;
        return .{ .started_ns = now, .deadline_ns = now +| @as(i96, @max(0, timeout_ms)) *| std.time.ns_per_ms };
    }

    fn remainingMs(self: Deadline, io: std.Io) ?i64 {
        const now = @max(std.Io.Clock.now(.awake, io).nanoseconds, self.started_ns);
        if (now >= self.deadline_ns) return null;
        return @intCast(@divTrunc(self.deadline_ns - now + std.time.ns_per_ms - 1, std.time.ns_per_ms));
    }

    fn elapsedMs(self: Deadline, io: std.Io) i64 {
        const now = @max(std.Io.Clock.now(.awake, io).nanoseconds, self.started_ns);
        return @intCast(@divTrunc(now - self.started_ns, std.time.ns_per_ms));
    }
};

fn commandTerm(term: std.process.Child.Term) ports.CommandTerm {
    return switch (term) {
        .exited => |code| .{ .exited = @intCast(code) },
        .signal => .signal,
        .stopped => .stopped,
        .unknown => .unknown,
    };
}

fn dupeArgv(allocator: std.mem.Allocator, argv: []const []const u8) ![]const []const u8 {
    const out = try allocator.alloc([]const u8, argv.len);
    var done: usize = 0;
    errdefer {
        for (out[0..done]) |arg| allocator.free(arg);
        allocator.free(out);
    }
    for (argv, 0..) |arg, i| {
        out[i] = try allocator.dupe(u8, arg);
        done += 1;
    }
    return out;
}

fn freeArgv(allocator: std.mem.Allocator, argv: []const []const u8) void {
    for (argv) |arg| allocator.free(arg);
    allocator.free(argv);
}
