//! Tests for interactive.zig against real `/bin/sh` children: a write/read
//! round trip with stderr capture, EOF before the requested bytes, the stdout
//! and stderr limits, the session deadline, cancellation, and that every
//! blocking call runs between the token's beginBlocking/endBlocking.
const std = @import("std");
const builtin = @import("builtin");
const cancellation = @import("cancellation");

const ports = @import("../../app/ports.zig");
const interactive = @import("interactive.zig");

fn runner(token: ?ports.CancellationToken) interactive.Runner {
    return interactive.Runner.init(.{ .io = std.testing.io, .default_cwd = ".", .default_timeout_ms = 10_000, .cancellation_token = token });
}

const ShellOptions = struct {
    timeout_ms: ?u64 = null,
    max_stdout_bytes: ?usize = null,
    max_stderr_bytes: ?usize = null,
};

fn startShell(r: *interactive.Runner, script: []const u8, options: ShellOptions) !ports.InteractiveSession {
    return r.port().start(std.testing.allocator, .{
        .argv = &.{ "/bin/sh", "-c", script },
        .timeout_ms = options.timeout_ms,
        .max_stdout_bytes = options.max_stdout_bytes,
        .max_stderr_bytes = options.max_stderr_bytes,
    });
}

/// Counts blocking hooks and checks they pair up.
const Blocking = struct {
    begins: usize = 0,
    ends: usize = 0,
    open: bool = false,
    unpaired: bool = false,

    fn begin(ctx: *anyopaque) void {
        const self: *Blocking = @ptrCast(@alignCast(ctx));
        if (self.open) self.unpaired = true;
        self.open = true;
        self.begins += 1;
    }

    fn end(ctx: *anyopaque) void {
        const self: *Blocking = @ptrCast(@alignCast(ctx));
        if (!self.open) self.unpaired = true;
        self.open = false;
        self.ends += 1;
    }
};

test "a session writes stdin, reads stdout exactly, and keeps stderr" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var blocking: Blocking = .{};
    var state: cancellation.State = .{ .blocking_hook = .{ .context = &blocking, .begin = Blocking.begin, .end = Blocking.end } };
    var r = runner(state.token());
    const session = try startShell(&r, "IFS= read -r line; printf '%s-ok' \"$line\"; printf warn >&2; printf tail", .{});
    defer session.deinit();
    try session.write("hi\n");
    var buffer: [5]u8 = undefined;
    try session.readExact(&buffer);
    try std.testing.expectEqualStrings("hi-ok", &buffer);
    const result = try session.finish(std.testing.allocator);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?i64, 0), result.term.exitCode());
    try std.testing.expectEqualStrings("warn", result.stderr);
    try std.testing.expect(!result.stderr_truncated);
    // write, readExact, and finish each opened and closed one section.
    try std.testing.expectEqual(@as(usize, 3), blocking.begins);
    try std.testing.expectEqual(blocking.begins, blocking.ends);
    try std.testing.expect(!blocking.unpaired and !blocking.open);
}

test "a session reports EOF, enforces both output limits, and bounds stderr" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var r = runner(null);
    {
        const session = try startShell(&r, "printf ab", .{});
        defer session.deinit();
        var buffer: [4]u8 = undefined;
        try std.testing.expectError(error.EndOfStream, session.readExact(&buffer));
    }
    {
        const session = try startShell(&r, "printf abcdef", .{ .max_stdout_bytes = 2 });
        defer session.deinit();
        var buffer: [3]u8 = undefined;
        try std.testing.expectError(error.StreamTooLong, session.readExact(&buffer));
    }
    {
        const session = try startShell(&r, "printf 0123456789 >&2; printf x", .{ .max_stderr_bytes = 4 });
        defer session.deinit();
        var buffer: [1]u8 = undefined;
        try session.readExact(&buffer);
        const result = try session.finish(std.testing.allocator);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("0123", result.stderr);
        try std.testing.expect(result.stderr_truncated);
    }
}

test "a session stops at its deadline and on cancellation" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var r = runner(null);
    {
        const session = try startShell(&r, "sleep 5", .{ .timeout_ms = 100 });
        defer session.deinit();
        var buffer: [1]u8 = undefined;
        const started = std.Io.Clock.now(.awake, std.testing.io).nanoseconds;
        try std.testing.expectError(error.Timeout, session.readExact(&buffer));
        const elapsed_ms = @divTrunc(std.Io.Clock.now(.awake, std.testing.io).nanoseconds - started, std.time.ns_per_ms);
        try std.testing.expect(elapsed_ms < 4_000);
    }
    var state: cancellation.State = .{};
    var cancellable = runner(state.token());
    const session = try startShell(&cancellable, "sleep 5", .{});
    defer session.deinit();
    state.request("test cancellation");
    var buffer: [1]u8 = undefined;
    try std.testing.expectError(error.Cancelled, session.readExact(&buffer));
    // A session that was never started cannot be cancelled later.
    try std.testing.expectError(error.Cancelled, startShell(&cancellable, "true", .{}));
}

test "step progress reaches the token's progress hook" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const Recorder = struct {
        last: ?ports.StepProgress = null,
        fn report(ctx: *anyopaque, sample: cancellation.ProgressSample) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.last = sample.step;
        }
    };
    var recorder: Recorder = .{};
    var state: cancellation.State = .{ .progress_hook = .{ .context = &recorder, .report = Recorder.report } };
    var r = runner(state.token());
    const session = try startShell(&r, "true", .{});
    defer session.deinit();
    session.reportProgress(.{ .completed = 2, .total = 5, .name = "install", .status = "success" });
    try std.testing.expectEqual(@as(u32, 2), recorder.last.?.completed);
    try std.testing.expectEqualStrings("install", recorder.last.?.name);
}
