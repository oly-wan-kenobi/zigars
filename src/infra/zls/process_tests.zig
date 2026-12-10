//! Tests for ZlsProcess lifecycle: init state, pipe access, kill, detach,
//! and the max-restart enforcement logic (without spawning real binaries).
const std = @import("std");
const process_mod = @import("process.zig");

const ZlsProcess = process_mod.ZlsProcess;

/// Builds a bounded in-memory I/O fixture for tests.
fn testIo() std.Io {
    var threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    return threaded.io();
}

test "ZlsProcess init state" {
    const alloc = std.testing.allocator;
    const io = testIo();
    var proc = ZlsProcess.init(alloc, io, "/workspace", "/usr/bin/zls");
    defer proc.deinit();
    try std.testing.expect(!proc.isAlive());
    try std.testing.expect(proc.getStdin() == null);
    try std.testing.expect(proc.getStdout() == null);
    try std.testing.expect(proc.getStderr() == null);
    try std.testing.expectEqualStrings("/workspace", proc.workspace_path);
    try std.testing.expectEqual(@as(u32, 0), proc.restart_count);
}

test "ZlsProcess detachPipes on null child" {
    const alloc = std.testing.allocator;
    const io = testIo();
    var proc = ZlsProcess.init(alloc, io, "/workspace", "/usr/bin/zls");
    proc.detachPipes(); // should not crash
    try std.testing.expect(!proc.isAlive());
}

test "ZlsProcess kill on null child" {
    const alloc = std.testing.allocator;
    const io = testIo();
    var proc = ZlsProcess.init(alloc, io, "/workspace", "/usr/bin/zls");
    proc.kill(); // should not crash
    try std.testing.expect(!proc.isAlive());
}

test "ZlsProcess max restart count logic" {
    const alloc = std.testing.allocator;
    const io = testIo();
    var proc = ZlsProcess.init(alloc, io, "/workspace", "/nonexistent-zls-binary");
    defer proc.deinit();
    proc.max_restarts = 3;

    // Simulate restart count reaching max (without actually spawning)
    proc.restart_count = 3;

    // Should return false (max exceeded) without attempting spawn
    const can_restart = proc.restart() catch false;
    try std.testing.expect(!can_restart);
    try std.testing.expectEqual(@as(u32, 3), proc.restart_count);
}

test "ZlsProcess restart records failed spawn attempts" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var proc = ZlsProcess.init(alloc, io, ".", "/nonexistent-zls-binary");
    defer proc.deinit();
    proc.max_restarts = 1;

    const can_restart = try proc.restart();
    try std.testing.expect(!can_restart);
    try std.testing.expectEqual(@as(u32, 1), proc.restart_count);
}

test "ZlsProcess failed spawns do not leak pipe descriptors" {
    // Regression: with ZLS not installed every start attempt left the three
    // parent pipe ends open (and the forked child as a zombie), because std's
    // spawn does not clean up after a failed exec. The spawn now goes through
    // process_tree.spawnChild, whose own test covers the zombie side.
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const openFds = struct {
        fn count() usize {
            var open: usize = 0;
            var fd: i32 = 0;
            while (fd < 4096) : (fd += 1) {
                if (linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)) != .BADF) open += 1;
            }
            return open;
        }
    }.count;

    var proc = ZlsProcess.init(std.testing.allocator, std.testing.io, ".", "/nonexistent-zls-binary");
    defer proc.deinit();
    // The first attempt lets std open what it keeps for the process lifetime.
    try std.testing.expectError(error.FileNotFound, proc.spawn());
    const before = openFds();
    for (0..10) |_| try std.testing.expectError(error.FileNotFound, proc.spawn());
    try std.testing.expectEqual(before, openFds());
    try std.testing.expect(!proc.isAlive());
}

test "ZlsProcess restart succeeds for a spawnable process" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var proc = ZlsProcess.init(alloc, io, ".", "/bin/sh");
    defer proc.deinit();
    proc.max_restarts = 1;

    const can_restart = try proc.restart();
    try std.testing.expect(can_restart);
    try std.testing.expect(proc.isAlive());
    try std.testing.expectEqual(@as(u32, 1), proc.restart_count);
}
