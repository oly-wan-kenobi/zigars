//! How the coverage command reports a failure: the excerpt of a failed
//! command's output kept in the summary, the full output saved next to it,
//! and the stderr lines that say which gate failed. Separate from the
//! command orchestration in coverage.zig.
const std = @import("std");

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Replaces or creates `path` with `bytes` relative to the current directory.
fn writeFile(io: Io, path: []const u8, bytes: []const u8) !void {
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
}

/// Records the first failure of a coverage subcommand with an excerpt of
/// its output that names what failed.
pub fn recordCommandFailure(allocator: Allocator, error_message: *?[]const u8, phase: []const u8, stdout: []const u8, stderr: []const u8) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (error_message.* != null) return;
    const stderr_text = std.mem.trim(u8, stderr, " \t\r\n");
    const stdout_text = std.mem.trim(u8, stdout, " \t\r\n");
    const detail = if (stderr_text.len > 0) stderr_text else stdout_text;
    if (detail.len == 0) {
        error_message.* = try std.fmt.allocPrint(allocator, "{s} exited unsuccessfully without output", .{phase});
        return;
    }
    const kept = failureDetail(detail);
    const elided = @intFromPtr(kept.ptr) != @intFromPtr(detail.ptr);
    error_message.* = try std.fmt.allocPrint(allocator, "{s} exited unsuccessfully: {s}{s}", .{ phase, if (elided) "..." else "", kept });
}

/// Writes a failed command's whole stdout and stderr to
/// `<out_dir>/kcov/<name>.failure.log`, next to the summary that CI uploads,
/// since the summary keeps only an excerpt. Best effort.
pub fn saveFailureOutput(allocator: Allocator, io: Io, out_dir: []const u8, name: []const u8, stdout: []const u8, stderr: []const u8) void {
    const path = std.fmt.allocPrint(allocator, "{s}/kcov/{s}.failure.log", .{ out_dir, name }) catch return;
    defer allocator.free(path);
    const text = std.mem.concat(allocator, u8, &.{ "== stdout ==\n", stdout, "\n== stderr ==\n", stderr }) catch return;
    defer allocator.free(text);
    writeFile(io, path, text) catch {};
}

/// Most bytes of a failed command's output kept in the summary.
pub const failure_detail_limit: usize = 4096;

/// The part of `detail` that names what failed, at most
/// `failure_detail_limit` bytes: from the line of the first test the Zig
/// test runner marks `FAIL (` (its error and stack trace follow; a test that
/// printed output gets the mark on a line of its own), or else the end of
/// the output, where a crash or the pass/fail totals appear.
fn failureDetail(detail: []const u8) []const u8 {
    if (std.mem.indexOf(u8, detail, "FAIL (")) |mark| {
        const line_start = if (std.mem.lastIndexOfScalar(u8, detail[0..mark], '\n')) |nl| nl + 1 else 0;
        return detail[line_start..@min(detail.len, line_start + failure_detail_limit)];
    }
    return detail[detail.len - @min(detail.len, failure_detail_limit) ..];
}

/// One stderr line per reason the coverage gate failed.
pub fn coverageFailureReason(allocator: Allocator, kcov_error: ?[]const u8, suite_tests_ok: bool, total_tests_ok: bool, total_tests: i64, min_tests: i64) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const w = &out.writer;
    if (!suite_tests_ok) try w.writeAll("coverage failed: a test binary failed or reported fewer tests than its floor (see coverage/summary.json)\n");
    if (!total_tests_ok) try w.print("coverage failed: {d} tests in total, below the floor of {d}\n", .{ total_tests, min_tests });
    if (kcov_error) |text| try w.print("coverage failed: {s}\n", .{text});
    if (out.written().len == 0) try w.writeAll("coverage failed (see coverage/summary.json)\n");
    return out.toOwnedSlice();
}

test "a failed command keeps the end of its output" {
    const allocator = std.testing.allocator;
    var short: ?[]const u8 = null;
    try recordCommandFailure(allocator, &short, "lib", "", "1/2 a...OK\n2/2 b...OK\n");
    allocator.free(short.?);
    short = null;
    try recordCommandFailure(allocator, &short, "lib", "", "1/2 a...OK\n2/2 b...FAIL (TestUnexpectedResult)\n");
    defer allocator.free(short.?);
    try std.testing.expectEqualStrings("lib exited unsuccessfully: ...2/2 b...FAIL (TestUnexpectedResult)", short.?);

    var progress: [failure_detail_limit * 2]u8 = @splat('.');
    const tail = "error: 'x.test.flaky' failed";
    @memcpy(progress[progress.len - tail.len ..], tail);
    var long: ?[]const u8 = null;
    try recordCommandFailure(allocator, &long, "lib", "", &progress);
    defer allocator.free(long.?);
    try std.testing.expect(std.mem.endsWith(u8, long.?, tail));
    try std.testing.expect(std.mem.startsWith(u8, long.?, "lib exited unsuccessfully: ..."));
    try std.testing.expect(long.?.len < failure_detail_limit + 64);

    // A FAIL line far before the end is kept, not the trailing progress.
    var mid: [failure_detail_limit * 3]u8 = @splat('.');
    const fail_line = "\n7/9 x.test.flaky...FAIL (TestUnexpectedResult)\n";
    @memcpy(mid[failure_detail_limit .. failure_detail_limit + fail_line.len], fail_line);
    var failed: ?[]const u8 = null;
    try recordCommandFailure(allocator, &failed, "lib", "", &mid);
    defer allocator.free(failed.?);
    try std.testing.expect(std.mem.startsWith(u8, failed.?, "lib exited unsuccessfully: ...7/9 x.test.flaky...FAIL"));
}

test "the coverage failure reason names each failed gate" {
    const allocator = std.testing.allocator;
    const reason = try coverageFailureReason(allocator, "kcov exited unsuccessfully", false, false, 10, 500);
    defer allocator.free(reason);
    try std.testing.expect(std.mem.indexOf(u8, reason, "a test binary failed") != null);
    try std.testing.expect(std.mem.indexOf(u8, reason, "10 tests in total, below the floor of 500") != null);
    try std.testing.expect(std.mem.indexOf(u8, reason, "kcov exited unsuccessfully") != null);
}
