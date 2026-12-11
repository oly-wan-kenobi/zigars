//! Tests for ZlsProcess lifecycle: init state, pipe access, kill, detach,
//! the max-restart enforcement logic (without spawning real binaries), and
//! the bounded stop of a real child process.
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

/// Milliseconds since `started_ns` on the awake clock.
fn elapsedMs(io: std.Io, started_ns: i96) i64 {
    return @intCast(@divTrunc(std.Io.Clock.now(.awake, io).nanoseconds - started_ns, std.time.ns_per_ms));
}

test "ZlsProcess stop ends a process that ignores its stdin, in bounded time" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "fake-zls", .data = "#!/bin/sh\nexec sleep 30\n", .flags = .{ .permissions = .executable_file } });
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_path);
    const zls_path = try std.fs.path.join(alloc, &.{ dir_path, "fake-zls" });
    defer alloc.free(zls_path);

    var proc = ZlsProcess.init(alloc, io, dir_path, zls_path);
    defer proc.deinit();
    try proc.spawn();
    try std.testing.expect(proc.isAlive());
    const pid = proc.tree.?.child.id.?;

    const started_ns = std.Io.Clock.now(.awake, io).nanoseconds;
    proc.stop(0);
    try std.testing.expect(elapsedMs(io, started_ns) < 10_000);
    try std.testing.expect(!proc.isAlive());
    // Reaped, so the pid no longer names a process.
    const probe: std.posix.SIG = @fromBackingInt(0);
    try std.testing.expectError(error.ProcessNotFound, std.posix.kill(pid, probe));
}

test "ZlsProcess stop returns as soon as the process exits within the grace" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const cat_path: []const u8 = for ([_][]const u8{ "/bin/cat", "/usr/bin/cat" }) |candidate| {
        std.Io.Dir.accessAbsolute(io, candidate, .{}) catch continue;
        break candidate;
    } else return error.SkipZigTest;

    var proc = ZlsProcess.init(alloc, io, ".", cat_path);
    defer proc.deinit();
    try proc.spawn();
    // `cat` exits by itself once its stdin closes, as ZLS does after `exit`.
    if (proc.tree) |*tree| {
        tree.child.stdin.?.close(io);
        tree.child.stdin = null;
    }

    const started_ns = std.Io.Clock.now(.awake, io).nanoseconds;
    proc.stop(20_000);
    try std.testing.expect(elapsedMs(io, started_ns) < 10_000);
    try std.testing.expect(!proc.isAlive());
}

/// True once `pid` no longer runs: gone, or a zombie waiting for its reaper.
fn processEnded(io: std.Io, pid: std.posix.pid_t) bool {
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/proc/{d}/stat", .{pid}) catch return false;
    var stat_buf: [512]u8 = undefined;
    const stat = std.Io.Dir.cwd().readFile(io, path, &stat_buf) catch return true;
    // The state letter follows the parenthesised command name.
    const close_paren = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return false;
    if (close_paren + 2 >= stat.len) return false;
    return stat[close_paren + 2] == 'Z' or stat[close_paren + 2] == 'X';
}

test "ZlsProcess stop ends the process group when ZLS exits by itself within the grace" {
    // Linux only: the check reads /proc.
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Like ZLS after `exit`: it leaves while a `zig` child it started still runs.
    try tmp.dir.writeFile(io, .{
        .sub_path = "fake-zls",
        .data = "#!/bin/sh\nsleep 30 >/dev/null 2>&1 &\necho $! > grandchild.pid\nexit 0\n",
        .flags = .{ .permissions = .executable_file },
    });
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_path);
    const zls_path = try std.fs.path.join(alloc, &.{ dir_path, "fake-zls" });
    defer alloc.free(zls_path);

    var proc = ZlsProcess.init(alloc, io, dir_path, zls_path);
    defer proc.deinit();
    try proc.spawn();

    const started_ns = std.Io.Clock.now(.awake, io).nanoseconds;
    proc.stop(20_000);
    try std.testing.expect(elapsedMs(io, started_ns) < 10_000);
    try std.testing.expect(!proc.isAlive());

    var pid_buf: [32]u8 = undefined;
    const pid_text = try tmp.dir.readFile(io, "grandchild.pid", &pid_buf);
    const grandchild = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, pid_text, " \r\n"), 10);
    // SIGKILL is delivered asynchronously; allow it a moment to land.
    var waited_ms: u32 = 0;
    while (!processEnded(io, grandchild) and waited_ms < 5_000) : (waited_ms += 20) {
        try io.sleep(std.Io.Duration.fromMilliseconds(20), .awake);
    }
    const ended = processEnded(io, grandchild);
    if (!ended) {
        // Do not leave the stray process behind when the assertion fails.
        const kill_sig: std.posix.SIG = .KILL;
        std.posix.kill(grandchild, kill_sig) catch |err| std.log.warn("cleanup kill failed: {}", .{err});
    }
    try std.testing.expect(ended);
}
