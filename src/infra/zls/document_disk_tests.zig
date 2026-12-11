//! Tests for reading ZLS documents from disk: a FIFO or directory named like
//! a Zig file is refused at once as the caller's error (never an `open` that
//! blocks), on first open, on the re-sync of a tracked document, and on the
//! replay after a ZLS restart.
const builtin = @import("builtin");
const std = @import("std");
const documents = @import("documents.zig");
const LspClient = @import("client.zig").LspClient;
const testPipe = @import("client_test_support.zig").testPipe;

const DocumentState = documents.DocumentState;

/// Creates a temporary workspace root for tests.
fn tmpRoot(allocator: std.mem.Allocator, io: std.Io, tmp_sub_path: []const u8) ![]u8 {
    const rel_base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp_sub_path });
    defer allocator.free(rel_base);
    const base_z = try std.Io.Dir.cwd().realPathFileAlloc(io, rel_base, allocator);
    defer allocator.free(base_z);
    return try std.fs.path.join(allocator, &.{ base_z[0..], "root" });
}

/// Creates a FIFO with no writer at `sub_path`: a blocking open of it never returns.
fn makeFifo(dir: std.Io.Dir, sub_path: [*:0]const u8) !void {
    const linux = std.os.linux;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknodat(dir.handle, sub_path, linux.S.IFIFO | 0o644, 0)));
}

/// Milliseconds since `started_ns` on the awake clock.
fn elapsedMs(io: std.Io, started_ns: i96) i64 {
    return @intCast(@divTrunc(std.Io.Clock.now(.awake, io).nanoseconds - started_ns, std.time.ns_per_ms));
}

test "DocumentState refuses a FIFO or directory named like a Zig file without blocking" {
    // Linux only: the FIFO is made with mknodat.
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root/dir.zig");
    try makeFifo(tmp.dir, "root/pipe.zig");
    const root = try tmpRoot(alloc, io, tmp.sub_path[0..]);
    defer alloc.free(root);

    var ds = DocumentState.initWithIo(alloc, root, io);
    defer ds.deinit();
    ds.setLogger(.disabled());
    var client = LspClient.init(alloc, io);
    defer client.deinit();
    const pipe = try testPipe();
    defer pipe.read_end.close(io);
    client.zls_stdin = pipe.write_end;

    const started_ns = std.Io.Clock.now(.awake, io).nanoseconds;
    const fifo_path = try std.fs.path.join(alloc, &.{ root, "pipe.zig" });
    defer alloc.free(fifo_path);
    try std.testing.expectError(error.NotRegularFile, ds.readDiskDocument(fifo_path));
    try std.testing.expectError(error.NotRegularFile, ds.ensureOpen(&client, "pipe.zig", alloc));
    try std.testing.expectError(error.NotRegularFile, ds.ensureOpen(&client, "dir.zig", alloc));
    try std.testing.expect(elapsedMs(io, started_ns) < 10_000);
    // Nothing was opened in ZLS for them.
    try std.testing.expectEqual(@as(usize, 0), ds.summary().open_documents);
}

test "DocumentState closes a tracked document whose file became a FIFO, and replays around it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/a.zig", .data = "const a = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "root/b.zig", .data = "const b = 1;\n" });
    const root = try tmpRoot(alloc, io, tmp.sub_path[0..]);
    defer alloc.free(root);

    var ds = DocumentState.initWithIo(alloc, root, io);
    defer ds.deinit();
    ds.setLogger(.disabled());
    var client = LspClient.init(alloc, io);
    defer client.deinit();
    const pipe = try testPipe();
    defer pipe.read_end.close(io);
    client.zls_stdin = pipe.write_end;

    const uri_a = try ds.ensureOpen(&client, "a.zig", alloc);
    defer alloc.free(uri_a);
    const uri_b = try ds.ensureOpen(&client, "b.zig", alloc);
    defer alloc.free(uri_b);

    // b.zig is replaced by a FIFO while ZLS is down: the replay must not
    // block on it, and the new ZLS does not have it open.
    try tmp.dir.deleteFile(io, "root/b.zig");
    try makeFifo(tmp.dir, "root/b.zig");
    const started_ns = std.Io.Clock.now(.awake, io).nanoseconds;
    const summary = ds.reopenAll(&client);
    try std.testing.expect(elapsedMs(io, started_ns) < 10_000);
    try std.testing.expectEqual(@as(usize, 2), summary.attempted);
    try std.testing.expectEqual(@as(usize, 1), summary.succeeded);
    try std.testing.expectEqual(@as(usize, 1), summary.failed);
    try std.testing.expect(ds.versionForUri(uri_b) == null);

    // a.zig becomes a FIFO after it was opened: the next sync closes it.
    try tmp.dir.deleteFile(io, "root/a.zig");
    try makeFifo(tmp.dir, "root/a.zig");
    try std.testing.expectError(error.NotRegularFile, ds.ensureOpen(&client, "a.zig", alloc));
    try std.testing.expect(ds.versionForUri(uri_a) == null);
}
