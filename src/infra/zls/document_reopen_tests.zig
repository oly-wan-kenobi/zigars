//! Tests for replaying tracked documents into a restarted ZLS: the replay
//! records the text it sent, so a file that changes back afterwards is
//! re-sent; a document the new ZLS never opened stops being tracked; and a
//! replay cut short by a stopped client keeps every document for the next one.
const std = @import("std");
const documents = @import("documents.zig");
const LspClient = @import("client.zig").LspClient;
const testPipe = @import("client_test_support.zig").testPipe;
const uri_util = @import("uri.zig");

const DocumentState = documents.DocumentState;

/// Creates a temporary workspace root for tests.
fn tmpRoot(allocator: std.mem.Allocator, io: std.Io, tmp_sub_path: []const u8) ![]u8 {
    const rel_base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp_sub_path });
    defer allocator.free(rel_base);
    const base_z = try std.Io.Dir.cwd().realPathFileAlloc(io, rel_base, allocator);
    defer allocator.free(base_z);
    return try std.fs.path.join(allocator, &.{ base_z[0..], "root" });
}

test "DocumentState reopen records the replayed text so a later revert is re-sent" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/main.zig", .data = "const first = 1;\n" });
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

    const uri = try ds.ensureOpen(&client, "main.zig", alloc);
    defer alloc.free(uri);
    try std.testing.expectEqual(@as(i64, 1), ds.versionForUri(uri).?);

    // The file changes while ZLS is down; the restarted ZLS is sent the new text.
    try tmp.dir.writeFile(io, .{ .sub_path = "root/main.zig", .data = "const second = 2;\n" });
    const summary = ds.reopenAll(&client);
    try std.testing.expectEqual(@as(usize, 1), summary.succeeded);
    try std.testing.expectEqual(@as(i64, 1), ds.versionForUri(uri).?);
    // Unchanged since the replay: nothing to send.
    alloc.free(try ds.ensureOpen(&client, "main.zig", alloc));
    try std.testing.expectEqual(@as(i64, 1), ds.versionForUri(uri).?);

    // Back to the first text, which ZLS no longer has: it must be re-sent.
    // Before the fix the replay kept the first text's hash, so this looked
    // unchanged and ZLS kept answering for the second text.
    try tmp.dir.writeFile(io, .{ .sub_path = "root/main.zig", .data = "const first = 1;\n" });
    alloc.free(try ds.ensureOpen(&client, "main.zig", alloc));
    try std.testing.expectEqual(@as(i64, 2), ds.versionForUri(uri).?);
}

test "DocumentState reopen stops tracking documents the new ZLS never opened" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/kept.zig", .data = "const kept = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "root/gone.zig", .data = "const gone = 1;\n" });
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

    const kept = try ds.ensureOpen(&client, "kept.zig", alloc);
    defer alloc.free(kept);
    const gone = try ds.ensureOpen(&client, "gone.zig", alloc);
    defer alloc.free(gone);
    try ds.open_docs.put(alloc, try alloc.dupe(u8, "not-a-valid-uri"), .{ .version = 1, .content_hash = 0, .dirty = false });

    try tmp.dir.deleteFile(io, "root/gone.zig");
    const summary = ds.reopenAll(&client);
    try std.testing.expectEqual(@as(usize, 3), summary.attempted);
    try std.testing.expectEqual(@as(usize, 1), summary.succeeded);
    try std.testing.expectEqual(@as(usize, 2), summary.failed);
    // Only the replayed document is still tracked: the next sync of the
    // others starts with a fresh didOpen.
    try std.testing.expectEqual(@as(usize, 1), ds.summary().open_documents);
    try std.testing.expect(ds.versionForUri(kept) != null);
    try std.testing.expect(ds.versionForUri(gone) == null);
    try std.testing.expect(ds.versionForUri("not-a-valid-uri") == null);

    // The file comes back: it is opened again, not changed in a ZLS that lacks it.
    try tmp.dir.writeFile(io, .{ .sub_path = "root/gone.zig", .data = "const back = 1;\n" });
    alloc.free(try ds.ensureOpen(&client, "gone.zig", alloc));
    try std.testing.expectEqual(@as(i64, 1), ds.versionForUri(gone).?);
}

test "DocumentState reopen keeps every document when the client has stopped" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root");
    const root = try tmpRoot(alloc, io, tmp.sub_path[0..]);
    defer alloc.free(root);
    const abs = try std.fs.path.join(alloc, &.{ root, "unsaved.zig" });
    defer alloc.free(abs);
    const uri = try uri_util.pathToUri(alloc, abs);
    defer alloc.free(uri);

    var ds = DocumentState.initWithIo(alloc, root, io);
    defer ds.deinit();
    ds.setLogger(.disabled());
    {
        var client = LspClient.init(alloc, io);
        defer client.deinit();
        const pipe = try testPipe();
        defer pipe.read_end.close(io);
        client.zls_stdin = pipe.write_end;
        alloc.free(try ds.syncText(&client, abs, "const unsaved = true;\n", alloc));
    }
    const retained_before = ds.retained_content_bytes;
    try std.testing.expect(retained_before > 0);

    // No pipes: the send fails because the client is not running, which is
    // not the document's fault. Its unsaved text waits for the next session.
    var stopped = LspClient.init(alloc, io);
    defer stopped.deinit();
    const summary = ds.reopenAll(&stopped);
    try std.testing.expectEqual(@as(usize, 1), summary.failed);
    try std.testing.expectEqual(@as(i64, 1), ds.versionForUri(uri).?);
    try std.testing.expectEqual(retained_before, ds.retained_content_bytes);
}
