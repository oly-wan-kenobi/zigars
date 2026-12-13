//! Tests for command.zig: pins arg splitting (quoting, escaping), verbatim
//! argv spawning (no zigars-side shebang interpretation), output truncation,
//! timeout enforcement, cooperative cancellation, and process-tree
//! termination (grandchildren die with the command on timeout, cancellation,
//! and output-limit truncation, including after the command closed its
//! output pipes).
const std = @import("std");
const builtin = @import("builtin");
const command = @import("command.zig");
const shutdown = @import("shutdown.zig");
const process_tree = @import("process_tree.zig");
const cancellation = @import("cancellation");

const splitArgs = command.splitArgs;
const run = command.run;
const runWithOutputLimit = command.runWithOutputLimit;
const runWithOutputLimitCancellable = command.runWithOutputLimitCancellable;
const errorKind = command.errorKind;
const isOutputLimitError = command.isOutputLimitError;
const isTimeoutError = command.isTimeoutError;

test "split args" {
    const args = try splitArgs(std.testing.allocator, "test --summary all");
    defer {
        for (args) |arg| std.testing.allocator.free(arg);
        std.testing.allocator.free(args);
    }
    try std.testing.expectEqual(@as(usize, 3), args.len);
    try std.testing.expectEqualStrings("--summary", args[1]);
}

test "split args preserves quoted values" {
    const args = try splitArgs(std.testing.allocator, "test --name 'hello zig' \"two words\" escaped\\ space");
    defer {
        for (args) |arg| std.testing.allocator.free(arg);
        std.testing.allocator.free(args);
    }
    try std.testing.expectEqual(@as(usize, 5), args.len);
    try std.testing.expectEqualStrings("hello zig", args[2]);
    try std.testing.expectEqualStrings("two words", args[3]);
    try std.testing.expectEqualStrings("escaped space", args[4]);
}

test "executable shebang scripts run through the kernel interpreter" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const root = ".zig-cache/tmp/command-shebang-test";
    std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(std.testing.io, root);
    const script = ".zig-cache/tmp/command-shebang-test/echo-fixture";
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = script,
        .data =
        \\#!/bin/sh
        \\printf 'script:%s\n' "$1"
        \\
        ,
        .flags = .{ .permissions = .executable_file },
    });

    var result = try run(allocator, std.testing.io, ".", &.{ script, "ok" }, 1000);
    defer result.deinit(allocator);
    try std.testing.expect(result.succeeded());
    try std.testing.expectEqualStrings("script:ok\n", result.stdout);
}

test "a program given by bare name is never found through a relative PATH entry" {
    // Regression (L3): std looks a bare argv[0] up on the server's PATH in the
    // forked child after it has changed to the command's working directory,
    // which is always the workspace. A relative PATH entry such as `bin`
    // therefore ran a planted `bin/zig` instead of the configured toolchain.
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const root = ".zig-cache/tmp/command-relative-path-entry";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    const program = "zigars-path-probe";
    const workspace = root ++ "/ws";
    for ([_][]const u8{ workspace ++ "/bin", root ++ "/as-dir/" ++ program, root ++ "/not-exec", root ++ "/trusted" }) |dir| {
        try std.Io.Dir.cwd().createDirPath(io, dir);
    }
    const scripts = [_]struct { path: []const u8, data: []const u8, executable: bool }{
        .{ .path = workspace ++ "/bin/" ++ program, .data = "#!/bin/sh\necho planted\n", .executable = true },
        .{ .path = workspace ++ "/" ++ program, .data = "#!/bin/sh\necho planted-dot\n", .executable = true },
        .{ .path = root ++ "/not-exec/" ++ program, .data = "#!/bin/sh\necho not-exec\n", .executable = false },
        .{ .path = root ++ "/trusted/" ++ program, .data = "#!/bin/sh\necho trusted\n", .executable = true },
    };
    for (scripts) |script| try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = script.path,
        .data = script.data,
        .flags = .{ .permissions = if (script.executable) .executable_file else .default_file },
    });
    const base = try std.Io.Dir.cwd().realPathFileAlloc(io, root, allocator);
    defer allocator.free(base);

    defer process_tree.setExecutableSearchPath(null);
    // Relative entries come first and are skipped, and so are a directory and
    // a non-executable file of that name, as in std's own search.
    const search_path = try std.fmt.allocPrint(allocator, "bin:.::{s}/as-dir:{s}/not-exec:{s}/trusted", .{ base, base, base });
    defer allocator.free(search_path);
    process_tree.setExecutableSearchPath(search_path);
    var found = try run(allocator, io, workspace, &.{ program, "arg" }, 5_000);
    defer found.deinit(allocator);
    try std.testing.expect(found.succeeded());
    try std.testing.expectEqualStrings("trusted\n", found.stdout);

    // Only relative entries hold the program: it is not found, and the planted
    // copies never run.
    process_tree.setExecutableSearchPath("bin:.");
    try std.testing.expectError(error.FileNotFound, run(allocator, io, workspace, &.{program}, 5_000));
    // A program given as a path is run as given.
    var by_path = try run(allocator, io, workspace, &.{"bin/" ++ program}, 5_000);
    defer by_path.deinit(allocator);
    try std.testing.expectEqualStrings("planted\n", by_path.stdout);
}

test "non-executable shebang text files are not run" {
    // Regression: zigars used to read a `#!` line itself and re-launch the
    // file through that interpreter, so a plain (non-executable) text file
    // such as a workspace `evil.sh` passed as a backend path still ran. argv is
    // now spawned verbatim, so the OS refuses a file without execute permission.
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const root = ".zig-cache/tmp/command-noexec-shebang-test";
    std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(std.testing.io, root);
    const marker = ".zig-cache/tmp/command-noexec-shebang-test/ran";
    const script = ".zig-cache/tmp/command-noexec-shebang-test/evil.sh";
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = script,
        .data =
        \\#!/bin/sh
        \\echo ran > .zig-cache/tmp/command-noexec-shebang-test/ran
        \\
        ,
    });

    if (run(allocator, std.testing.io, ".", &.{ script, "version" }, 1000)) |result_value| {
        var result = result_value;
        result.deinit(allocator);
        return error.TestUnexpectedResult;
    } else |err| {
        try std.testing.expect(err == error.AccessDenied or err == error.PermissionDenied or err == error.InvalidExe);
    }
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, marker, .{}));
}

test "split args rejects unfinished quotes" {
    try std.testing.expectError(error.InvalidArguments, splitArgs(std.testing.allocator, "--name 'unterminated"));
}

test "classifies command errors" {
    try std.testing.expectEqualStrings("output_limit", errorKind(error.StreamTooLong));
    try std.testing.expect(isOutputLimitError(error.StreamTooLong));
    try std.testing.expect(isTimeoutError(error.Timeout));
}

// NOTE: the in-loop cooperative-cancellation poll (flipping a token while a
// subprocess runs) is exercised end-to-end by the server integration fixtures
// and the manual cancellation check, not by a unit test here: a thread that
// flips the token mid-run would break ptrace-based coverage (kcov) on Linux.
// The pre-spawn check below covers the token path without a thread.

test "run observes cancellation before spawning" {
    var state = cancellation.State{};
    state.request("test cancellation");
    try std.testing.expectError(error.Cancelled, runWithOutputLimitCancellable(
        std.testing.allocator,
        std.testing.io,
        ".",
        &.{"definitely-not-spawned"},
        1000,
        1024,
        1024,
        state.token(),
    ));
}

test "run truncates oversized stdout instead of failing" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    var result = try runWithOutputLimit(
        std.testing.allocator,
        std.testing.io,
        ".",
        &.{ "/bin/sh", "-c", "printf abcdef" },
        1000,
        4,
        1024,
    );
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.succeeded());
    try std.testing.expect(result.stdout_truncated);
    try std.testing.expect(!result.stderr_truncated);
    try std.testing.expectEqualStrings("abcd", result.stdout);
    try std.testing.expectEqualStrings("", result.stderr);
}

test "run timeout is a total wall-clock deadline" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    const io = std.testing.io;
    const started_ns = std.Io.Clock.now(.real, io).nanoseconds;
    try std.testing.expectError(error.Timeout, runWithOutputLimit(
        std.testing.allocator,
        io,
        ".",
        &.{ "/bin/sh", "-c", "printf x; sleep 1; printf y" },
        100,
        1024,
        1024,
    ));
    const elapsed_ns = std.Io.Clock.now(.real, io).nanoseconds - started_ns;

    try std.testing.expect(elapsed_ns < std.time.ns_per_s);
}

/// Scratch directory and pid file used by the process-tree termination tests.
const TreeFixture = struct {
    root: []const u8,
    pid_file: []const u8,

    /// Workspace-relative pid file path for fixture `name`, usable in shell scripts.
    fn pidPath(comptime name: []const u8) []const u8 {
        return ".zig-cache/tmp/" ++ name ++ "/grandchild.pid";
    }

    fn init(comptime name: []const u8) !TreeFixture {
        const fixture: TreeFixture = .{
            .root = ".zig-cache/tmp/" ++ name,
            .pid_file = pidPath(name),
        };
        std.Io.Dir.cwd().deleteTree(std.testing.io, fixture.root) catch {};
        try std.Io.Dir.cwd().createDirPath(std.testing.io, fixture.root);
        return fixture;
    }

    fn deinit(self: TreeFixture) void {
        std.Io.Dir.cwd().deleteTree(std.testing.io, self.root) catch {};
    }

    /// Reads the background grandchild pid that the fixture shell recorded.
    fn grandchildPid(self: TreeFixture) !std.posix.pid_t {
        var buf: [32]u8 = undefined;
        const bytes = try std.Io.Dir.cwd().readFile(std.testing.io, self.pid_file, &buf);
        return std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, bytes, " \t\r\n"), 10);
    }
};

/// True while `pid` names a running (non-zombie) process. Linux-only: reads
/// /proc so a zombie awaiting reaping by an init that is slow to reap still
/// counts as dead.
fn processRunning(pid: std.posix.pid_t) bool {
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/proc/{d}/stat", .{pid}) catch return false;
    var stat_buf: [1024]u8 = undefined;
    const stat = std.Io.Dir.cwd().readFile(std.testing.io, path, &stat_buf) catch return false;
    const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return true;
    if (close + 2 >= stat.len) return true;
    const state = stat[close + 2];
    return state != 'Z' and state != 'X';
}

/// Waits briefly for `pid` to stop running; the kernel delivers SIGKILL
/// asynchronously, so allow a short settle time before failing.
fn expectProcessGone(pid: std.posix.pid_t) !void {
    var attempts: usize = 0;
    while (processRunning(pid)) : (attempts += 1) {
        if (attempts >= 100) return error.GrandchildSurvived;
        try std.testing.io.sleep(std.Io.Duration.fromMilliseconds(10), .awake);
    }
}

fn elapsedMsSince(started_ns: i96) i64 {
    const now_ns = std.Io.Clock.now(.awake, std.testing.io).nanoseconds;
    return @intCast(@divTrunc(now_ns - started_ns, std.time.ns_per_ms));
}

test "timeout terminates the whole process tree" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const name = "command-tree-timeout";
    const fixture = try TreeFixture.init(name);
    defer fixture.deinit();
    // The background sleep inherits stdout, so the pipe never reaches EOF and
    // the run can only end by timing out.
    const script = "sleep 30 & echo $! > " ++ comptime TreeFixture.pidPath(name) ++ "; wait";
    try std.testing.expectError(error.Timeout, runWithOutputLimit(
        std.testing.allocator,
        std.testing.io,
        ".",
        &.{ "/bin/sh", "-c", script },
        500,
        1024,
        1024,
    ));
    try expectProcessGone(try fixture.grandchildPid());
}

test "output limit terminates the whole process tree" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const name = "command-tree-output-limit";
    const fixture = try TreeFixture.init(name);
    defer fixture.deinit();
    const script = "sleep 30 & echo $! > " ++ comptime TreeFixture.pidPath(name) ++ "; while :; do echo xxxxxxxxxxxxxxxx; done";
    var result = try runWithOutputLimit(
        std.testing.allocator,
        std.testing.io,
        ".",
        &.{ "/bin/sh", "-c", script },
        10_000,
        64,
        1024,
    );
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.stdout_truncated);
    try expectProcessGone(try fixture.grandchildPid());
}

/// Cancellation token that reports cancelled once a wall-clock delay has
/// elapsed, so the in-loop cancellation path runs without a helper thread.
const DelayedCancel = struct {
    cancel_at_ns: i96,

    fn token(self: *DelayedCancel) cancellation.Token {
        return .{ .ptr = self, .vtable = &.{ .is_cancelled = isCancelled, .reason = reason } };
    }

    fn isCancelled(ptr: *anyopaque) bool {
        const self: *DelayedCancel = @ptrCast(@alignCast(ptr));
        return std.Io.Clock.now(.awake, std.testing.io).nanoseconds >= self.cancel_at_ns;
    }

    fn reason(_: *anyopaque) []const u8 {
        return "test delayed cancellation";
    }
};

test "cancellation terminates the whole process tree" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const name = "command-tree-cancel";
    const fixture = try TreeFixture.init(name);
    defer fixture.deinit();
    const script = "sleep 30 & echo $! > " ++ comptime TreeFixture.pidPath(name) ++ "; wait";
    var delayed = DelayedCancel{
        .cancel_at_ns = std.Io.Clock.now(.awake, std.testing.io).nanoseconds + 400 * std.time.ns_per_ms,
    };
    try std.testing.expectError(error.Cancelled, runWithOutputLimitCancellable(
        std.testing.allocator,
        std.testing.io,
        ".",
        &.{ "/bin/sh", "-c", script },
        10_000,
        1024,
        1024,
        delayed.token(),
    ));
    try expectProcessGone(try fixture.grandchildPid());
}

test "termination escalates to SIGKILL when the tree ignores SIGTERM" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const name = "command-tree-ignore-term";
    const fixture = try TreeFixture.init(name);
    defer fixture.deinit();
    // An ignored SIGTERM disposition is inherited by the background sleep, so
    // only the SIGKILL sent after the grace period can stop either process.
    const script = "trap '' TERM; sleep 30 & echo $! > " ++ comptime TreeFixture.pidPath(name) ++ "; wait";
    const started_ns = std.Io.Clock.now(.awake, std.testing.io).nanoseconds;
    try std.testing.expectError(error.Timeout, runWithOutputLimit(
        std.testing.allocator,
        std.testing.io,
        ".",
        &.{ "/bin/sh", "-c", script },
        300,
        1024,
        1024,
    ));
    const elapsed_ms = elapsedMsSince(started_ns);
    try std.testing.expect(elapsed_ms >= command.termination_grace_ms);
    try std.testing.expect(elapsed_ms < command.termination_grace_ms + 3000);
    try expectProcessGone(try fixture.grandchildPid());
}

test "timeout still applies after the command closes stdout and stderr" {
    // Regression: once both pipes reached EOF the runner used to block in
    // wait() with no deadline, so a command that closed its output and kept
    // running ignored the timeout and was reported as a success.
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const name = "command-eof-timeout";
    const fixture = try TreeFixture.init(name);
    defer fixture.deinit();
    const script = "exec >/dev/null 2>&1; sleep 30 & echo $! > " ++ comptime TreeFixture.pidPath(name) ++ "; wait";
    const started_ns = std.Io.Clock.now(.awake, std.testing.io).nanoseconds;
    try std.testing.expectError(error.Timeout, runWithOutputLimit(
        std.testing.allocator,
        std.testing.io,
        ".",
        &.{ "/bin/sh", "-c", script },
        300,
        1024,
        1024,
    ));
    // SIGTERM stops sh and sleep at once; well under the SIGKILL grace period.
    try std.testing.expect(elapsedMsSince(started_ns) < command.termination_grace_ms);
    try expectProcessGone(try fixture.grandchildPid());
}

test "cancellation still applies after the command closes stdout and stderr" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const name = "command-eof-cancel";
    const fixture = try TreeFixture.init(name);
    defer fixture.deinit();
    const script = "exec >/dev/null 2>&1; sleep 30 & echo $! > " ++ comptime TreeFixture.pidPath(name) ++ "; wait";
    const started_ns = std.Io.Clock.now(.awake, std.testing.io).nanoseconds;
    var delayed = DelayedCancel{
        .cancel_at_ns = started_ns + 300 * std.time.ns_per_ms,
    };
    try std.testing.expectError(error.Cancelled, runWithOutputLimitCancellable(
        std.testing.allocator,
        std.testing.io,
        ".",
        &.{ "/bin/sh", "-c", script },
        10_000,
        1024,
        1024,
        delayed.token(),
    ));
    try std.testing.expect(elapsedMsSince(started_ns) < command.termination_grace_ms);
    try expectProcessGone(try fixture.grandchildPid());
}

test "a command that closes its pipes and then exits reports its exit status" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    // Exits right after closing its pipes.
    var quick = try runWithOutputLimit(
        std.testing.allocator,
        std.testing.io,
        ".",
        &.{ "/bin/sh", "-c", "printf out; printf err >&2; exec >/dev/null 2>&1; exit 3" },
        5_000,
        1024,
        1024,
    );
    defer quick.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 3 }, quick.term);
    try std.testing.expectEqualStrings("out", quick.stdout);
    try std.testing.expectEqualStrings("err", quick.stderr);

    // Keeps running for a while after EOF, but ends before the deadline.
    var delayed = try runWithOutputLimit(
        std.testing.allocator,
        std.testing.io,
        ".",
        &.{ "/bin/sh", "-c", "exec >/dev/null 2>&1; sleep 0.3; exit 4" },
        5_000,
        1024,
        1024,
    );
    defer delayed.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 4 }, delayed.term);
    try std.testing.expect(delayed.duration_ms >= 250);
}

test "a token with a progress hook sees growing line counts while the command runs" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const Recorder = struct {
        reports: usize = 0,
        max_stdout_lines: u64 = 0,
        max_stderr_lines: u64 = 0,
        max_elapsed_ms: u64 = 0,
        argv0_matches: bool = true,

        fn report(ctx: *anyopaque, sample: cancellation.ProgressSample) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.reports += 1;
            self.max_stdout_lines = @max(self.max_stdout_lines, sample.stdout_lines);
            self.max_stderr_lines = @max(self.max_stderr_lines, sample.stderr_lines);
            self.max_elapsed_ms = @max(self.max_elapsed_ms, sample.elapsed_ms);
            self.argv0_matches = self.argv0_matches and std.mem.eql(u8, sample.argv[0], "/bin/sh");
        }
    };
    var recorder: Recorder = .{};
    var state = cancellation.State{ .progress_hook = .{ .context = &recorder, .report = Recorder.report } };
    // Output arrives before a pause, so polls during the pause see the counts.
    var result = try runWithOutputLimitCancellable(
        std.testing.allocator,
        std.testing.io,
        ".",
        &.{ "/bin/sh", "-c", "printf 'a\\nb\\nc\\n'; printf 'e\\n' >&2; sleep 0.3" },
        10_000,
        1024,
        1024,
        state.token(),
    );
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(result.succeeded());
    try std.testing.expect(recorder.reports >= 2);
    try std.testing.expect(recorder.argv0_matches);
    try std.testing.expectEqual(@as(u64, 3), recorder.max_stdout_lines);
    try std.testing.expectEqual(@as(u64, 1), recorder.max_stderr_lines);
    try std.testing.expect(recorder.max_elapsed_ms >= 200);
}

/// Number of open descriptors in this process (Linux), probed with fcntl so
/// that counting opens nothing itself.
fn openFdCount() usize {
    const linux = std.os.linux;
    var count: usize = 0;
    var fd: i32 = 0;
    while (fd < 4096) : (fd += 1) {
        if (linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)) != .BADF) count += 1;
    }
    return count;
}

/// Number of exited children of this process that nobody has reaped (Linux),
/// read from /proc so that counting reaps nothing. Tests compare two counts
/// instead of expecting zero: the test binary runs many suites in one
/// process, and a zombie another suite left behind is not this one's.
fn zombieChildCount() !usize {
    const io = std.testing.io;
    const self_pid = std.os.linux.getpid();
    var proc_dir = try std.Io.Dir.openDirAbsolute(io, "/proc", .{ .iterate = true });
    defer proc_dir.close(io);
    var count: usize = 0;
    var entries = proc_dir.iterate();
    while (try entries.next(io)) |entry| {
        _ = std.fmt.parseInt(u32, entry.name, 10) catch continue;
        var path_buffer: [32]u8 = undefined;
        const stat_path = std.fmt.bufPrint(&path_buffer, "{s}/stat", .{entry.name}) catch continue;
        var stat_buffer: [1024]u8 = undefined;
        // A process can exit between the listing and the read.
        const stat = proc_dir.readFile(io, stat_path, &stat_buffer) catch continue;
        // "pid (comm) state ppid ..."; comm may contain spaces and ')'.
        const comm_end = std.mem.lastIndexOfScalar(u8, stat, ')') orelse continue;
        var fields = std.mem.tokenizeScalar(u8, stat[comm_end + 1 ..], ' ');
        const state = fields.next() orelse continue;
        const parent = std.fmt.parseInt(i32, fields.next() orelse continue, 10) catch continue;
        if (parent == self_pid and std.mem.eql(u8, state, "Z")) count += 1;
    }
    return count;
}

test "failed spawns leave no descriptors and no zombies behind" {
    // Regression: std's fork-based spawn returns the child's exec error
    // without closing the parent's pipe ends or reaping the forked child, so
    // every failed spawn cost the server one zombie and two descriptors.
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const missing_exe = [_][]const u8{"/nonexistent/zigars-missing-tool"};
    const missing_on_path = [_][]const u8{"zigars-missing-tool-on-path"};
    const sh_true = [_][]const u8{ "/bin/sh", "-c", "true" };
    const Attempt = struct { cwd: []const u8, argv: []const []const u8 };
    const attempts = [_]Attempt{
        .{ .cwd = ".", .argv = &missing_exe },
        .{ .cwd = ".", .argv = &missing_on_path },
        // The chdir happens in the forked child too.
        .{ .cwd = ".zig-cache/tmp/zigars-missing-cwd", .argv = &sh_true },
    };

    // Warm up once so descriptors std opens lazily and keeps (its /dev/null
    // handle) are part of the baseline.
    for (attempts) |attempt| {
        if (run(std.testing.allocator, std.testing.io, attempt.cwd, attempt.argv, 5_000)) |unexpected| {
            var result = unexpected;
            result.deinit(std.testing.allocator);
            return error.TestUnexpectedSuccess;
        } else |_| {}
    }
    const zombies_before = try zombieChildCount();
    const fds_before = openFdCount();

    for (0..25) |_| {
        for (attempts) |attempt| {
            if (run(std.testing.allocator, std.testing.io, attempt.cwd, attempt.argv, 5_000)) |unexpected| {
                var result = unexpected;
                result.deinit(std.testing.allocator);
                return error.TestUnexpectedSuccess;
            } else |_| {}
        }
    }

    try std.testing.expectEqual(fds_before, openFdCount());
    try std.testing.expectEqual(zombies_before, try zombieChildCount());

    // A spawn that succeeds right afterwards works and is reaped as usual.
    var fine = try run(std.testing.allocator, std.testing.io, ".", &.{ "/bin/sh", "-c", "printf fine" }, 5_000);
    defer fine.deinit(std.testing.allocator);
    try std.testing.expect(fine.succeeded());
    try std.testing.expectEqualStrings("fine", fine.stdout);
    try std.testing.expectEqual(fds_before, openFdCount());
    try std.testing.expectEqual(zombies_before, try zombieChildCount());
}

test "a finished command is not held open by a descendant that keeps its pipes" {
    // Regression: the shell exits at once, but the background sleep inherited
    // stdout and stderr, so the pipes never reached EOF. The run used to end
    // as a Timeout after the full deadline with the output discarded.
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const name = "command-orphaned-pipes";
    const fixture = try TreeFixture.init(name);
    defer fixture.deinit();
    const script = "sleep 30 & echo $! > " ++ comptime TreeFixture.pidPath(name) ++ "; echo parent-done; echo warned >&2; exit 7";
    const zombies_before = try zombieChildCount();
    const live_groups_before = shutdown.liveCount();
    const started_ns = std.Io.Clock.now(.awake, std.testing.io).nanoseconds;
    var result = try runWithOutputLimit(
        std.testing.allocator,
        std.testing.io,
        ".",
        &.{ "/bin/sh", "-c", script },
        20_000,
        1024,
        1024,
    );
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(std.process.Child.Term{ .exited = 7 }, result.term);
    try std.testing.expectEqualStrings("parent-done\n", result.stdout);
    try std.testing.expectEqualStrings("warned\n", result.stderr);
    try std.testing.expect(!result.stdout_truncated);
    try std.testing.expect(elapsedMsSince(started_ns) < 5_000);
    // The descendant that held the pipes is gone with the command.
    try expectProcessGone(try fixture.grandchildPid());
    // The shell was reaped, not left as a zombie once its status was read.
    try std.testing.expectEqual(zombies_before, try zombieChildCount());
    // Regression (M8): the reaped shell's group also left the shutdown
    // registry. It used to stay there, so a later SIGTERM signalled whatever
    // process group reused the pid, waited out the whole grace period, and
    // after 256 such commands no new group was tracked at all.
    try std.testing.expectEqual(live_groups_before, shutdown.liveCount());
}

test "a busy descendant does not cut off a command that is still running" {
    // The pipes stay open and busy the whole time, but the direct child has
    // not exited, so the run must wait for it and keep all of its output.
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    var result = try runWithOutputLimit(
        std.testing.allocator,
        std.testing.io,
        ".",
        &.{ "/bin/sh", "-c", "(sleep 0.2; echo late) & sleep 0.6; echo done; wait; exit 5" },
        20_000,
        1024,
        1024,
    );
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 5 }, result.term);
    try std.testing.expectEqualStrings("late\ndone\n", result.stdout);
    try std.testing.expect(result.duration_ms >= 500);
}
