//! Tests for how DocumentState keeps ZLS in step with the workspace: a clean
//! document is re-sent when its file changes on disk, unsaved text is left
//! alone, a deleted file is closed, the least recently used clean document is
//! evicted at the open-document limit, and close tells ZLS.
const std = @import("std");
const documents = @import("documents.zig");
const LspClient = @import("client.zig").LspClient;
const LspTransport = @import("transport.zig").LspTransport;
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

/// One notification ZLS was sent: its method, document URI, and, when
/// present, the document version and full text.
const SentNote = struct {
    method: []const u8,
    uri: []const u8,
    version: ?i64 = null,
    text: ?[]const u8 = null,
};

/// Decodes every notification written to `read_end`, whose write end must
/// already be closed. Strings live in `arena`.
fn readSentNotes(arena: std.mem.Allocator, io: std.Io, read_end: std.Io.File) ![]SentNote {
    var notes: std.ArrayList(SentNote) = .empty;
    var reader = LspTransport.Reader.init(read_end, io);
    while (try reader.readMessage(arena)) |msg| {
        const obj = (try std.json.parseFromSliceLeaky(std.json.Value, arena, msg, .{})).object;
        const params = obj.get("params").?.object;
        const doc = params.get("textDocument").?.object;
        var note: SentNote = .{ .method = obj.get("method").?.string, .uri = doc.get("uri").?.string };
        if (doc.get("version")) |version| note.version = version.integer;
        if (doc.get("text")) |text| note.text = text.string;
        if (params.get("contentChanges")) |changes| note.text = changes.array.items[0].object.get("text").?.string;
        try notes.append(arena, note);
    }
    return notes.items;
}

test "DocumentState ensureOpen re-syncs a clean document whose file changed on disk" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/main.zig", .data = "const before = 1;\n" });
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
    // An unchanged file is not sent again.
    alloc.free(try ds.ensureOpen(&client, "main.zig", alloc));
    try std.testing.expectEqual(@as(i64, 1), ds.versionForUri(uri).?);

    try tmp.dir.writeFile(io, .{ .sub_path = "root/main.zig", .data = "const after = 2;\n" });
    alloc.free(try ds.ensureOpen(&client, "main.zig", alloc));
    try std.testing.expectEqual(@as(i64, 2), ds.versionForUri(uri).?);
    alloc.free(try ds.ensureOpen(&client, "main.zig", alloc));
    try std.testing.expectEqual(@as(i64, 2), ds.versionForUri(uri).?);
    try std.testing.expect(!ds.statusForUri(uri).?.dirty);
    pipe.write_end.close(io);
    client.zls_stdin = null;

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const notes = try readSentNotes(arena.allocator(), io, pipe.read_end);
    try std.testing.expectEqual(@as(usize, 2), notes.len);
    try std.testing.expectEqualStrings("textDocument/didOpen", notes[0].method);
    try std.testing.expectEqual(@as(?i64, 1), notes[0].version);
    try std.testing.expectEqualStrings("const before = 1;\n", notes[0].text.?);
    try std.testing.expectEqualStrings("textDocument/didChange", notes[1].method);
    try std.testing.expectEqualStrings(uri, notes[1].uri);
    try std.testing.expectEqual(@as(?i64, 2), notes[1].version);
    try std.testing.expectEqualStrings("const after = 2;\n", notes[1].text.?);
}

test "DocumentState ensureOpen keeps unsaved text when the file changes on disk" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/main.zig", .data = "const disk = 1;\n" });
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

    const uri = try ds.syncText(&client, "main.zig", "const unsaved = 1;\n", alloc);
    defer alloc.free(uri);
    try tmp.dir.writeFile(io, .{ .sub_path = "root/main.zig", .data = "const disk = 2;\n" });
    const same_uri = try ds.ensureOpen(&client, "main.zig", alloc);
    defer alloc.free(same_uri);
    try std.testing.expectEqualStrings(uri, same_uri);
    const status = ds.statusForUri(uri).?;
    try std.testing.expect(status.dirty);
    try std.testing.expectEqual(@as(i64, 1), status.version);
    pipe.write_end.close(io);
    client.zls_stdin = null;

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const notes = try readSentNotes(arena.allocator(), io, pipe.read_end);
    try std.testing.expectEqual(@as(usize, 1), notes.len);
    try std.testing.expectEqualStrings("textDocument/didOpen", notes[0].method);
    try std.testing.expectEqualStrings("const unsaved = 1;\n", notes[0].text.?);
}

test "DocumentState ensureOpen closes a clean document whose file was deleted" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/main.zig", .data = "const disk = 1;\n" });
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
    try tmp.dir.deleteFile(io, "root/main.zig");
    try std.testing.expectError(error.FileNotFound, ds.ensureOpen(&client, "main.zig", alloc));
    try std.testing.expect(ds.versionForUri(uri) == null);
    try std.testing.expectEqual(@as(usize, 0), ds.summary().open_documents);
    pipe.write_end.close(io);
    client.zls_stdin = null;

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const notes = try readSentNotes(arena.allocator(), io, pipe.read_end);
    try std.testing.expectEqual(@as(usize, 2), notes.len);
    try std.testing.expectEqualStrings("textDocument/didOpen", notes[0].method);
    try std.testing.expectEqualStrings("textDocument/didClose", notes[1].method);
    try std.testing.expectEqualStrings(uri, notes[1].uri);
}

test "DocumentState evicts the least recently used clean document at the open limit" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/a.zig", .data = "const a = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "root/b.zig", .data = "const b = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "root/c.zig", .data = "const c = 1;\n" });
    const root = try tmpRoot(alloc, io, tmp.sub_path[0..]);
    defer alloc.free(root);

    var ds = DocumentState.initWithIo(alloc, root, io);
    defer ds.deinit();
    ds.setLogger(.disabled());
    ds.max_open_documents = 2;
    var client = LspClient.init(alloc, io);
    defer client.deinit();
    const pipe = try testPipe();
    defer pipe.read_end.close(io);
    client.zls_stdin = pipe.write_end;

    const a_uri = try ds.ensureOpen(&client, "a.zig", alloc);
    defer alloc.free(a_uri);
    const b_uri = try ds.ensureOpen(&client, "b.zig", alloc);
    defer alloc.free(b_uri);
    // Using a.zig again makes b.zig the least recently used document.
    alloc.free(try ds.ensureOpen(&client, "a.zig", alloc));
    const c_uri = try ds.ensureOpen(&client, "c.zig", alloc);
    defer alloc.free(c_uri);

    try std.testing.expect(ds.versionForUri(a_uri) != null);
    try std.testing.expect(ds.versionForUri(b_uri) == null);
    try std.testing.expect(ds.versionForUri(c_uri) != null);
    const summary = ds.summary();
    try std.testing.expectEqual(@as(usize, 2), summary.open_documents);
    try std.testing.expectEqual(@as(usize, 1), summary.evicted_documents);
    pipe.write_end.close(io);
    client.zls_stdin = null;

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const notes = try readSentNotes(arena.allocator(), io, pipe.read_end);
    try std.testing.expectEqual(@as(usize, 4), notes.len);
    try std.testing.expectEqualStrings("textDocument/didOpen", notes[0].method);
    try std.testing.expectEqualStrings(a_uri, notes[0].uri);
    try std.testing.expectEqualStrings("textDocument/didOpen", notes[1].method);
    try std.testing.expectEqualStrings(b_uri, notes[1].uri);
    try std.testing.expectEqualStrings("textDocument/didClose", notes[2].method);
    try std.testing.expectEqualStrings(b_uri, notes[2].uri);
    try std.testing.expectEqualStrings("textDocument/didOpen", notes[3].method);
    try std.testing.expectEqualStrings(c_uri, notes[3].uri);
}

test "DocumentState reports the open limit only while every document holds unsaved text" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/b.zig", .data = "const b = 1;\n" });
    const root = try tmpRoot(alloc, io, tmp.sub_path[0..]);
    defer alloc.free(root);

    var ds = DocumentState.initWithIo(alloc, root, io);
    defer ds.deinit();
    ds.setLogger(.disabled());
    ds.max_open_documents = 1;
    var client = LspClient.init(alloc, io);
    defer client.deinit();
    const pipe = try testPipe();
    defer pipe.read_end.close(io);
    client.zls_stdin = pipe.write_end;

    const a_uri = try ds.syncText(&client, "a.zig", "const unsaved = 1;\n", alloc);
    defer alloc.free(a_uri);
    // Unsaved text is never evicted, so the limit is reported.
    try std.testing.expectError(error.OpenDocumentLimitExceeded, ds.ensureOpen(&client, "b.zig", alloc));
    try std.testing.expectError(error.OpenDocumentLimitExceeded, ds.syncText(&client, "c.zig", "const c = 1;\n", alloc));
    try std.testing.expectEqual(@as(usize, 0), ds.summary().evicted_documents);

    // Closing the document frees the slot and tells ZLS.
    try std.testing.expect(ds.close(&client, a_uri));
    try std.testing.expect(!ds.close(&client, a_uri));
    try std.testing.expectEqual(@as(usize, 0), ds.retained_content_bytes);
    const b_uri = try ds.ensureOpen(&client, "b.zig", alloc);
    defer alloc.free(b_uri);
    pipe.write_end.close(io);
    client.zls_stdin = null;

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const notes = try readSentNotes(arena.allocator(), io, pipe.read_end);
    try std.testing.expectEqual(@as(usize, 3), notes.len);
    try std.testing.expectEqualStrings("textDocument/didOpen", notes[0].method);
    try std.testing.expectEqualStrings(a_uri, notes[0].uri);
    try std.testing.expectEqualStrings("textDocument/didClose", notes[1].method);
    try std.testing.expectEqualStrings(a_uri, notes[1].uri);
    try std.testing.expectEqualStrings("textDocument/didOpen", notes[2].method);
    try std.testing.expectEqualStrings(b_uri, notes[2].uri);
}

test "DocumentState close without a client only drops the document locally" {
    const alloc = std.testing.allocator;
    var ds = DocumentState.init(alloc, "/tmp");
    defer ds.deinit();

    const uri = try alloc.dupe(u8, "file:///tmp/main.zig");
    try ds.open_docs.put(alloc, uri, .{ .version = 4, .content_hash = 1, .dirty = false });
    try std.testing.expect(ds.close(null, "file:///tmp/main.zig"));
    try std.testing.expect(!ds.close(null, "file:///tmp/main.zig"));
    try std.testing.expectEqual(@as(u32, 0), ds.open_docs.count());
}
