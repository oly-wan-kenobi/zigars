//! Tests for command.zig: pins arg splitting (quoting, escaping), verbatim
//! argv spawning (no zigars-side shebang interpretation), output truncation,
//! timeout enforcement, cooperative cancellation, and process-tree
//! termination (grandchildren die with the command on timeout, cancellation,
//! and output-limit truncation, including after the command closed its
//! output pipes).
const std = @import("std");
const builtin = @import("builtin");
const command = @import("command.zig");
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
