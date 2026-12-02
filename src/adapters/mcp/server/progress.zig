//! MCP progress notifications (`notifications/progress`) for long-running
//! tool calls.
//!
//! A `tools/call` whose `params._meta.progressToken` is a string or an integer
//! and that runs on a tool worker (the stdio worker, or the worker record an
//! HTTP request adopts) gets a `Reporter`. The command runner reports
//! a `cancellation.ProgressSample` on every poll of its subprocess (about every
//! 50 ms); the reporter passes one on at most every `default_interval_ms`, with
//! the elapsed time of the call as a strictly increasing `progress` value (no
//! `total`: the end is unknown) and the command, its elapsed time, and its
//! stdout/stderr line counts as `message`. A build that reports its steps (the
//! Zig build server protocol, see `cancellation.StepProgress`) gets one
//! notification per finished step, unthrottled: `progress` counts finished
//! steps and `total` the steps the build will finish, both on top of the
//! progress already sent, and `message` names the step and its status. Reports
//! stop when the call returns, so no notification follows the response.
const std = @import("std");
const cancellation = @import("cancellation");

/// Default minimum time between two progress notifications of one call.
pub const default_interval_ms: u64 = 2_000;

/// Returns `params._meta.progressToken` when it is a string or an integer
/// (the MCP `ProgressToken` types); the value borrows from `params`.
pub fn tokenFromParams(params: ?std.json.Value) ?std.json.Value {
    const value = params orelse return null;
    if (value != .object) return null;
    const meta = value.object.get("_meta") orelse return null;
    if (meta != .object) return null;
    const token = meta.object.get("progressToken") orelse return null;
    return switch (token) {
        .string, .integer => token,
        else => null,
    };
}

/// One progress notification to send.
pub const Notification = struct {
    progress: f64,
    /// Known only for step progress.
    total: ?f64 = null,
    message: []const u8,
};

/// Progress state of one tool call, owned by its worker.
pub const Reporter = struct {
    /// Borrowed from the worker's parsed request.
    token: std.json.Value,
    started_ms: u64,
    interval_ms: u64 = default_interval_ms,
    last_emit_ms: ?u64 = null,
    last_progress: f64 = 0,
    sent: u64 = 0,
    /// Progress already sent when the first step report arrived; step counts
    /// are added to it so `progress` keeps increasing.
    step_base: ?f64 = null,

    /// Returns the notification to send for `sample` at `now_ms`, or null when
    /// the previous one (or the call start) is less than `interval_ms` ago.
    /// Step samples are never throttled. `message` is written into `buffer`.
    pub fn next(self: *Reporter, now_ms: u64, sample: cancellation.ProgressSample, buffer: []u8) ?Notification {
        if (sample.step) |step| return self.nextStep(now_ms, step, buffer);
        const reference = self.last_emit_ms orelse self.started_ms;
        if (now_ms -| reference < self.interval_ms) return null;
        // Call time in seconds, to a tenth; nudged up when two reports land in
        // the same tenth so the value always increases.
        var progress = @as(f64, @floatFromInt((now_ms -| self.started_ms) / 100)) / 10.0;
        if (self.sent > 0 and progress <= self.last_progress) progress = self.last_progress + 0.1;
        self.last_progress = progress;
        self.last_emit_ms = now_ms;
        self.sent += 1;
        return .{ .progress = progress, .message = formatMessage(buffer, sample) };
    }

    /// One notification per finished step, counted on top of `step_base`.
    fn nextStep(self: *Reporter, now_ms: u64, step: cancellation.StepProgress, buffer: []u8) Notification {
        const base = self.step_base orelse self.last_progress;
        self.step_base = base;
        var progress = base + @as(f64, @floatFromInt(step.completed));
        if (self.sent > 0 and progress <= self.last_progress) progress = self.last_progress + 0.1;
        const total = @max(progress, base + @as(f64, @floatFromInt(step.total)));
        self.last_progress = progress;
        self.last_emit_ms = now_ms;
        self.sent += 1;
        return .{ .progress = progress, .total = total, .message = formatStepMessage(buffer, step) };
    }
};

/// "step 'install': success (3/12)", the name and status bounded.
pub fn formatStepMessage(buffer: []u8, step: cancellation.StepProgress) []const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    writer.print("step '{s}': {s} ({d}/{d})", .{ step.name[0..@min(step.name.len, 64)], step.status[0..@min(step.status.len, 16)], step.completed, step.total }) catch {};
    return writer.buffered();
}

/// "zig build: 4.2s, stdout 3 lines, stderr 40 lines" (phase from argv).
pub fn formatMessage(buffer: []u8, sample: cancellation.ProgressSample) []const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    writePhase(&writer, sample.argv) catch {};
    writer.print(": {d}.{d}s, stdout {d} line{s}, stderr {d} line{s}", .{
        sample.elapsed_ms / 1000,
        (sample.elapsed_ms % 1000) / 100,
        sample.stdout_lines,
        plural(sample.stdout_lines),
        sample.stderr_lines,
        plural(sample.stderr_lines),
    }) catch {};
    return writer.buffered();
}

/// Executable basename plus the first argument when it is a subcommand
/// (`zig build`, `zig test`), each bounded so a long path cannot crowd out
/// the counts.
fn writePhase(writer: *std.Io.Writer, argv: []const []const u8) !void {
    if (argv.len == 0) return writer.writeAll("command");
    const exe = std.fs.path.basename(argv[0]);
    try writer.writeAll(exe[0..@min(exe.len, 48)]);
    if (argv.len > 1 and argv[1].len > 0 and argv[1][0] != '-') {
        try writer.print(" {s}", .{argv[1][0..@min(argv[1].len, 32)]});
    }
}

fn plural(count: u64) []const u8 {
    return if (count == 1) "" else "s";
}

test "tokenFromParams accepts string and integer tokens only" {
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\[{"_meta":{"progressToken":"tok-1"}},{"_meta":{"progressToken":7}},{"_meta":{"progressToken":1.5}},{"_meta":{}},{"name":"x"},3]
    , .{});
    defer parsed.deinit();
    const items = parsed.value.array.items;
    try std.testing.expectEqualStrings("tok-1", tokenFromParams(items[0]).?.string);
    try std.testing.expectEqual(@as(i64, 7), tokenFromParams(items[1]).?.integer);
    try std.testing.expect(tokenFromParams(items[2]) == null);
    try std.testing.expect(tokenFromParams(items[3]) == null);
    try std.testing.expect(tokenFromParams(items[4]) == null);
    try std.testing.expect(tokenFromParams(items[5]) == null);
    try std.testing.expect(tokenFromParams(null) == null);
}

test "reporter throttles to the interval and keeps progress increasing" {
    var reporter: Reporter = .{ .token = .{ .string = "t" }, .started_ms = 1_000 };
    var buffer: [128]u8 = undefined;
    const sample: cancellation.ProgressSample = .{ .argv = &.{ "/usr/bin/zig", "build", "--summary", "all" }, .elapsed_ms = 4_250, .stdout_lines = 1, .stderr_lines = 40 };

    try std.testing.expect(reporter.next(2_999, sample, &buffer) == null);
    const first = reporter.next(3_000, sample, &buffer).?;
    try std.testing.expectEqual(@as(f64, 2.0), first.progress);
    try std.testing.expectEqualStrings("zig build: 4.2s, stdout 1 line, stderr 40 lines", first.message);
    try std.testing.expect(reporter.next(4_999, sample, &buffer) == null);
    const second = reporter.next(5_050, sample, &buffer).?;
    try std.testing.expectEqual(@as(f64, 4.0), second.progress);

    // With no interval every report is passed on, still strictly increasing.
    var eager: Reporter = .{ .token = .{ .integer = 1 }, .started_ms = 0, .interval_ms = 0 };
    const a = eager.next(10, sample, &buffer).?;
    const b = eager.next(10, sample, &buffer).?;
    try std.testing.expect(b.progress > a.progress);
}

test "progress messages name the command and bound long arguments" {
    var buffer: [160]u8 = undefined;
    const flag_first = formatMessage(&buffer, .{ .argv = &.{ "zig", "--version" }, .elapsed_ms = 50 });
    try std.testing.expectEqualStrings("zig: 0.0s, stdout 0 lines, stderr 0 lines", flag_first);
    const empty = formatMessage(&buffer, .{ .argv = &.{}, .elapsed_ms = 1_000 });
    try std.testing.expectEqualStrings("command: 1.0s, stdout 0 lines, stderr 0 lines", empty);
    const long: [200]u8 = @splat('x');
    const bounded = formatMessage(&buffer, .{ .argv = &.{ &long, &long }, .elapsed_ms = 0 });
    try std.testing.expect(bounded.len < 120);
}

test "step samples report every finished step with a total above the time progress" {
    var reporter: Reporter = .{ .token = .{ .string = "t" }, .started_ms = 0 };
    var buffer: [160]u8 = undefined;
    // Time-based progress first (configuration probes before the session).
    const command: cancellation.ProgressSample = .{ .argv = &.{ "zig", "build" }, .elapsed_ms = 2_500 };
    const time = reporter.next(2_500, command, &buffer).?;
    try std.testing.expectEqual(@as(f64, 2.5), time.progress);
    try std.testing.expect(time.total == null);
    // Steps are never throttled, count from the time progress, and carry a total.
    const first = reporter.next(2_501, .{ .argv = &.{}, .elapsed_ms = 0, .step = .{ .completed = 1, .total = 5, .name = "compile exe demo", .status = "success" } }, &buffer).?;
    try std.testing.expectEqual(@as(f64, 3.5), first.progress);
    try std.testing.expectEqual(@as(f64, 7.5), first.total.?);
    try std.testing.expectEqualStrings("step 'compile exe demo': success (1/5)", first.message);
    const last = reporter.next(2_502, .{ .argv = &.{}, .elapsed_ms = 0, .step = .{ .completed = 5, .total = 5, .name = "install", .status = "failure" } }, &buffer).?;
    try std.testing.expectEqual(@as(f64, 7.5), last.progress);
    try std.testing.expectEqual(@as(f64, 7.5), last.total.?);
    // A later time sample still increases.
    const after = reporter.next(10_000, command, &buffer).?;
    try std.testing.expect(after.progress > last.progress);
}
