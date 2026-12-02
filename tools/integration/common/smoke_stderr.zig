//! Captures a spawned zigars server's stderr so smoke drivers can fail on
//! DebugAllocator leak reports.
//!
//! Debug builds of zigars use `std.process.Init.gpa`, a DebugAllocator whose
//! leak reports (`memory address 0x… leaked:`) go to stderr at exit but never
//! change the exit code. A smoke run that only checks the exit status therefore
//! passes while the server leaks on every request. The child's stderr is sent
//! to a file under `.zig-cache/` instead of a pipe: a file never fills up, so a
//! chatty child cannot block, and it is read once the child has exited.

const std = @import("std");
const smoke_assert = @import("smoke_assert.zig");
const smoke_port = @import("smoke_port.zig");

const Io = std.Io;
const stderrPrint = smoke_assert.stderrPrint;

/// Largest captured stderr read back for leak scanning and diagnostics.
const max_capture_bytes: usize = 16 * 1024 * 1024;
/// Tail of the captured stderr echoed when a smoke run fails.
const echo_tail_bytes: usize = 64 * 1024;

/// A child's stderr redirected into a uniquely named file under `.zig-cache/`.
pub const StderrCapture = struct {
    /// Capture file path relative to the working directory; owned.
    path: []u8,
    /// Write handle handed to the child. The parent closes its copy right after
    /// spawning via `releaseParentHandle`; the child keeps its own descriptor.
    file: ?Io.File,

    /// Creates an empty capture file tagged with `label` and a timestamp.
    pub fn create(allocator: std.mem.Allocator, io: Io, label: []const u8) !StderrCapture {
        try Io.Dir.cwd().createDirPath(io, ".zig-cache");
        const path = try std.fmt.allocPrint(allocator, ".zig-cache/zigars-{s}-stderr-{d}.log", .{ label, smoke_port.nowNs(io) });
        errdefer allocator.free(path);
        const file = try Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
        return .{ .path = path, .file = file };
    }

    /// Returns the spawn option that routes the child's stderr into the file.
    pub fn stdio(self: *const StderrCapture) std.process.SpawnOptions.StdIo {
        return .{ .file = self.file.? };
    }

    /// Closes the parent's write handle once the child has inherited it.
    pub fn releaseParentHandle(self: *StderrCapture, io: Io) void {
        if (self.file) |file| file.close(io);
        self.file = null;
    }

    /// Releases the handle and deletes the capture file.
    pub fn deinit(self: *StderrCapture, allocator: std.mem.Allocator, io: Io) void {
        self.releaseParentHandle(io);
        Io.Dir.cwd().deleteFile(io, self.path) catch {};
        allocator.free(self.path);
        self.* = undefined;
    }

    /// Reads everything the child has written so far; caller owns the bytes.
    pub fn read(self: *const StderrCapture, allocator: std.mem.Allocator, io: Io) ![]u8 {
        return Io.Dir.cwd().readFileAlloc(io, self.path, allocator, .limited(max_capture_bytes));
    }

    /// Fails with `error.AssertionFailed` when the exited child reported
    /// DebugAllocator leaks. Only the summary line is printed here; callers pair
    /// this with an `errdefer echo` that prints the captured stderr tail (the
    /// leak stack traces) exactly once.
    pub fn expectNoLeaks(self: *const StderrCapture, allocator: std.mem.Allocator, io: Io, label: []const u8) !void {
        const text = try self.read(allocator, io);
        defer allocator.free(text);
        const leaks = leakReportCount(text);
        if (leaks == 0) return;
        try stderrPrint(io, "{s}: server stderr reported {d} DebugAllocator leak(s) at exit\n", .{ label, leaks });
        return error.AssertionFailed;
    }

    /// Best-effort echo of the captured stderr tail, used on failure paths so
    /// the child's diagnostics still reach the smoke output.
    pub fn echo(self: *const StderrCapture, allocator: std.mem.Allocator, io: Io, label: []const u8) void {
        const text = self.read(allocator, io) catch |err| {
            stderrPrint(io, "{s}: could not read captured server stderr {s}: {s}\n", .{ label, self.path, @errorName(err) }) catch {};
            return;
        };
        defer allocator.free(text);
        if (text.len == 0) return;
        stderrPrint(io, "{s}: captured server stderr (tail):\n{s}\n", .{ label, tail(text) }) catch {};
    }
};

/// Counts DebugAllocator leak reports in captured stderr. A report is a line
/// carrying both `memory address 0x` and `leaked`, the shape the allocator logs
/// for every leaked allocation, so tool payloads that merely mention leaks (for
/// example `zig_leak_triage` inputs) are not counted unless they reproduce the
/// full report line.
pub fn leakReportCount(text: []const u8) usize {
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "memory address 0x") != null and std.mem.indexOf(u8, line, "leaked") != null) count += 1;
    }
    return count;
}

/// Returns at most the last `echo_tail_bytes` of `text`.
fn tail(text: []const u8) []const u8 {
    return if (text.len > echo_tail_bytes) text[text.len - echo_tail_bytes ..] else text;
}

test "leak report counter matches DebugAllocator lines only" {
    try std.testing.expectEqual(@as(usize, 0), leakReportCount(""));
    try std.testing.expectEqual(@as(usize, 0), leakReportCount("zigars: listening on 127.0.0.1:41000\nTool handler failed\n"));
    try std.testing.expectEqual(@as(usize, 0), leakReportCount("zig_leak_triage: nothing leaked here\n"));
    try std.testing.expectEqual(@as(usize, 2), leakReportCount(
        \\error(DebugAllocator): memory address 0x7f00000a0000 leaked:
        \\/src/adapters/mcp/resources.zig:397:5: 0x1 in jsonContent (zigars)
        \\error(gpa): memory address 0x7f00000a0010 leaked:
        \\
    ));
}

test "stderr capture round-trips child output and flags leaks" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var capture = try StderrCapture.create(allocator, io, "smoke-stderr-selftest");
    defer capture.deinit(allocator, io);
    var writer = capture.file.?.writer(io, &.{});
    try writer.interface.writeAll("error(DebugAllocator): memory address 0x10 leaked:\n");
    capture.releaseParentHandle(io);

    const text = try capture.read(allocator, io);
    defer allocator.free(text);
    try std.testing.expectEqual(@as(usize, 1), leakReportCount(text));
}
