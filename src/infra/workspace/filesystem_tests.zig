//! Tests for filesystem.Store: verifies that reads, writes, deletes, and
//! directory scans stay inside the workspace sandbox and that symlink escapes
//! are rejected at the port boundary.
const std = @import("std");
const filesystem = @import("filesystem.zig");
const workspace_mod = @import("workspace.zig");
const cancellation = @import("cancellation");

const Store = filesystem.Store;

/// Scans a directory using an explicit test allocator.
fn scanDirectoryWithAllocator(allocator: std.mem.Allocator) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;

    try tmp.dir.createDirPath(io, "root/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/src/a.zig", .data = "a" });
    try tmp.dir.writeFile(io, .{ .sub_path = "root/src/b.zig", .data = "b" });
    const base = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "root" });
    defer std.testing.allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, std.testing.allocator);
    defer std.testing.allocator.free(root);

    var workspace = try workspace_mod.Workspace.init(std.testing.allocator, io, root, null);
    defer workspace.deinit();
    var store = Store.init(&workspace, io, .{});
    const scan = try store.port().scanDirectory(allocator, .{ .path = "src", .suffix = ".zig", .for_output = false });
    defer scan.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), scan.entries.len);
}

test "filesystem workspace store resolves reads writes and deletes inside root" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try tmp.dir.createDirPath(io, "root/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/src/main.zig", .data = "pub const ok = true;\n" });
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "root" });
    defer allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
    defer allocator.free(root);

    var workspace = try workspace_mod.Workspace.init(allocator, io, root, null);
    defer workspace.deinit();
    var store = Store.init(&workspace, io, .{});

    const resolved = try store.port().resolve(allocator, .{ .path = "src/main.zig" });
    defer resolved.deinit(allocator);
    try std.testing.expect(workspace_mod.isInside(workspace.root, resolved.path));

    const read_result = try store.port().read(allocator, .{ .path = "src/main.zig", .max_bytes = 1024 });
    defer read_result.deinit(allocator);
    try std.testing.expectEqualStrings("pub const ok = true;\n", read_result.bytes);

    const write_result = try store.port().write(.{ .path = "zig-out/report.txt", .bytes = "ok\n" });
    try std.testing.expectEqual(@as(usize, 3), write_result.bytes_written);

    const delete_result = try store.port().delete(.{ .path = "zig-out/report.txt", .missing_ok = false });
    try std.testing.expect(delete_result.deleted);
    const missing_delete = try store.port().delete(.{ .path = "zig-out/report.txt", .missing_ok = true });
    try std.testing.expect(!missing_delete.deleted);
    try std.testing.expectError(error.Unavailable, store.port().delete(.{ .path = "src", .missing_ok = false }));

    try tmp.dir.writeFile(io, .{ .sub_path = "root/src/skip.txt", .data = "skip" });
    const scan = try store.port().scanDirectory(allocator, .{ .path = "src", .suffix = ".zig", .for_output = false });
    defer scan.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), scan.entries.len);
    try std.testing.expectEqualStrings("main.zig", scan.entries[0].path);
}

test "filesystem workspace store preserves output parent symlink sandboxing" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "root");
    try tmp.dir.createDirPath(io, "outside");
    const base_rel = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..] });
    defer allocator.free(base_rel);
    const base = try std.Io.Dir.cwd().realPathFileAlloc(io, base_rel, allocator);
    defer allocator.free(base);
    const root = try std.fs.path.join(allocator, &.{ base[0..], "root" });
    defer allocator.free(root);
    const outside = try std.fs.path.join(allocator, &.{ base[0..], "outside" });
    defer allocator.free(outside);
    const link_dir = try std.fs.path.join(allocator, &.{ root, "outlink" });
    defer allocator.free(link_dir);
    try std.Io.Dir.symLinkAbsolute(io, outside, link_dir, .{ .is_directory = true });

    var workspace = try workspace_mod.Workspace.init(allocator, io, root, null);
    defer workspace.deinit();
    var store = Store.init(&workspace, io, .{ .read_resolution = .output });

    try std.testing.expectError(error.PathOutsideWorkspace, store.port().resolve(allocator, .{
        .path = "outlink/new/generated.zig",
        .for_output = true,
    }));
    try std.testing.expectError(error.PathOutsideWorkspace, store.port().read(allocator, .{
        .path = "outlink/new/generated.zig",
        .max_bytes = 1024,
    }));
    const exists = try store.port().exists(allocator, .{
        .path = "outlink/new/generated.zig",
        .for_output = true,
    });
    try std.testing.expect(!exists.exists);
}

test "filesystem workspace store scan cleans paths on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, scanDirectoryWithAllocator, .{});
}

test "filesystem workspace store refuses artifact writes to source but allows source mutations" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try tmp.dir.createDirPath(io, "root/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/src/main.zig", .data = "pub const ok = true;\n" });
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "root" });
    defer allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
    defer allocator.free(root);

    var workspace = try workspace_mod.Workspace.init(allocator, io, root, null);
    defer workspace.deinit();
    var store = Store.init(&workspace, io, .{});

    // The default intent is .artifact: a write aimed at source is refused.
    try std.testing.expectError(error.ProtectedSourcePath, store.port().write(.{ .path = "src/main.zig", .bytes = "<svg/>" }));
    try std.testing.expectError(error.ProtectedSourcePath, store.port().write(.{ .path = "build.zig.zon", .bytes = "{}" }));
    const unchanged = try store.port().read(allocator, .{ .path = "src/main.zig", .max_bytes = 1024 });
    defer unchanged.deinit(allocator);
    try std.testing.expectEqualStrings("pub const ok = true;\n", unchanged.bytes);

    // An apply-gated source mutation declares its intent and is written.
    _ = try store.port().write(.{ .path = "src/main.zig", .bytes = "pub const ok = false;\n", .intent = .source_mutation });
    const changed = try store.port().read(allocator, .{ .path = "src/main.zig", .max_bytes = 1024 });
    defer changed.deinit(allocator);
    try std.testing.expectEqualStrings("pub const ok = false;\n", changed.bytes);
}

test "filesystem workspace store existence and scans use contained directory opens" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try tmp.dir.createDirPath(io, "root/src/nested");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/src/main.zig", .data = "pub fn main() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "root/src/nested/util.zig", .data = "pub const x = 1;\n" });
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "root" });
    defer allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
    defer allocator.free(root);

    var workspace = try workspace_mod.Workspace.init(allocator, io, root, null);
    defer workspace.deinit();
    var store = Store.init(&workspace, io, .{});

    // The root itself has no contained parent and still opens.
    const root_exists = try store.port().exists(allocator, .{ .path = "." });
    try std.testing.expect(root_exists.exists);
    try std.testing.expectEqual(ports_kind.directory, root_exists.kind.?);
    const dir_exists = try store.port().exists(allocator, .{ .path = "src" });
    try std.testing.expectEqual(ports_kind.directory, dir_exists.kind.?);
    try std.testing.expectEqual(@as(?usize, 2), dir_exists.entry_count);
    const file_exists = try store.port().exists(allocator, .{ .path = "src/main.zig" });
    try std.testing.expectEqual(ports_kind.file, file_exists.kind.?);
    const missing = try store.port().exists(allocator, .{ .path = "src/missing.zig" });
    try std.testing.expect(!missing.exists);

    const root_scan = try store.port().scanDirectory(allocator, .{ .path = ".", .suffix = ".zig" });
    defer root_scan.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), root_scan.entries.len);

    // Zero-byte reads are openability checks through the same contained open.
    const probe = try store.port().read(allocator, .{ .path = "src/main.zig", .max_bytes = 0 });
    defer probe.deinit(allocator);
    try std.testing.expectEqualStrings("", probe.bytes);
    try std.testing.expectError(error.StreamTooLong, store.port().read(allocator, .{ .path = "src/main.zig", .max_bytes = 4 }));
}

const ports_kind = @import("../../app/ports.zig").WorkspaceEntryKind;

test "filesystem workspace store counts direct children without walking the tree" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try tmp.dir.createDirPath(io, "root/tree/sub/nested/deeper");
    try tmp.dir.createDirPath(io, "root/empty");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/tree/a.txt", .data = "a" });
    try tmp.dir.writeFile(io, .{ .sub_path = "root/tree/b.txt", .data = "b" });
    for ([_][]const u8{ "root/tree/sub/1.txt", "root/tree/sub/2.txt", "root/tree/sub/nested/3.txt", "root/tree/sub/nested/deeper/4.txt" }) |path| {
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "x" });
    }
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "root" });
    defer allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
    defer allocator.free(root);

    var workspace = try workspace_mod.Workspace.init(allocator, io, root, null);
    defer workspace.deinit();
    var store = Store.init(&workspace, io, .{});

    // `tree` has three entries of its own; the four files below `sub` are not
    // its children. The count needs no memory: a recursive walk allocates a
    // stack of directories and, given this allocator, reported no count.
    const tree = try store.port().exists(std.testing.failing_allocator, .{ .path = "tree" });
    try std.testing.expectEqual(ports_kind.directory, tree.kind.?);
    try std.testing.expectEqual(@as(?usize, 3), tree.entry_count);
    const empty = try store.port().exists(std.testing.failing_allocator, .{ .path = "empty" });
    try std.testing.expectEqual(@as(?usize, 0), empty.entry_count);
}

test "filesystem workspace store reports replaced writes and creates directories from the root" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try tmp.dir.createDirPath(io, "root/src");
    try tmp.dir.createDirPath(io, "outside");
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "root" });
    defer allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
    defer allocator.free(root);

    var workspace = try workspace_mod.Workspace.init(allocator, io, root, null);
    defer workspace.deinit();
    var store = Store.init(&workspace, io, .{});

    const first = try store.port().write(.{ .path = "out/report.json", .bytes = "{}" });
    try std.testing.expect(!first.replaced_existing);
    const second = try store.port().write(.{ .path = "out/report.json", .bytes = "{\"n\":1}" });
    try std.testing.expect(second.replaced_existing);
    try std.testing.expectEqual(@as(usize, 7), second.bytes_written);
    const source_first = try store.port().write(.{ .path = "src/new.zig", .bytes = "const a = 1;\n", .intent = .source_mutation });
    try std.testing.expect(!source_first.replaced_existing);
    const source_second = try store.port().write(.{ .path = "src/new.zig", .bytes = "const a = 2;\n", .intent = .source_mutation });
    try std.testing.expect(source_second.replaced_existing);

    _ = try store.port().ensureDir(.{ .path = "made/by/store" });
    _ = try store.port().ensureDir(.{ .path = "made/by/store" });
    const made = try store.port().exists(allocator, .{ .path = "made/by/store" });
    try std.testing.expectEqual(ports_kind.directory, made.kind.?);
    try std.testing.expectEqual(@as(?usize, 0), made.entry_count);

    // A zero-byte read is an existence check, and a directory exists.
    const directory_probe = try store.port().read(allocator, .{ .path = "src", .max_bytes = 0 });
    defer directory_probe.deinit(allocator);
    try std.testing.expectEqualStrings("", directory_probe.bytes);
    try std.testing.expectError(error.FileNotFound, store.port().read(allocator, .{ .path = "src/missing.zig", .max_bytes = 0 }));

    if (@import("builtin").os.tag == .windows) return;
    // A dangling link is neither an output nor a directory to create through.
    try tmp.dir.symLink(io, "../outside/created", "root/dangling", .{});
    try std.testing.expectError(error.PathOutsideWorkspace, store.port().resolve(allocator, .{ .path = "dangling", .for_output = true }));
    try std.testing.expectError(error.PathOutsideWorkspace, store.port().resolve(allocator, .{ .path = "dangling" }));
    try std.testing.expectError(error.PathOutsideWorkspace, store.port().write(.{ .path = "dangling", .bytes = "x" }));
    try std.testing.expectError(error.PathOutsideWorkspace, store.port().ensureDir(.{ .path = "dangling/sub" }));
    try std.testing.expect(!(try store.port().exists(allocator, .{ .path = "dangling", .for_output = true })).exists);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "outside/created", .{}));
}

test "filesystem workspace store answers for a FIFO without opening it for reading" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try tmp.dir.createDirPath(io, "root/src");
    const linux = std.os.linux;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknodat(tmp.dir.handle, "root/src/pipe.zig", linux.S.IFIFO | 0o644, 0)));
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "root" });
    defer allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
    defer allocator.free(root);

    var workspace = try workspace_mod.Workspace.init(allocator, io, root, null);
    defer workspace.deinit();
    var store = Store.init(&workspace, io, .{});

    // Each of these used to block forever on the FIFO's missing writer.
    try std.testing.expectError(error.Unavailable, store.port().read(allocator, .{ .path = "src/pipe.zig" }));
    try std.testing.expectError(error.Unavailable, store.port().read(allocator, .{ .path = "src/pipe.zig", .max_bytes = 0 }));
    const pipe = try store.port().exists(allocator, .{ .path = "src/pipe.zig" });
    try std.testing.expect(pipe.exists);
    try std.testing.expect(pipe.kind == null);
    // The scan lists regular files only.
    const scan = try store.port().scanDirectory(allocator, .{ .path = "src", .suffix = ".zig" });
    defer scan.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), scan.entries.len);
}

test "filesystem workspace store deletes a symlink itself, never the file it points at" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const source = "pub fn main() void {}\n";
    try tmp.dir.createDirPath(io, "root/src");
    try tmp.dir.createDirPath(io, "root/zig-out");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/src/main.zig", .data = source });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/secret.txt", .data = "secret\n" });
    // Links a tool may be asked to clean up: to source, to a directory, out
    // of the workspace, and to nothing.
    try tmp.dir.symLink(io, "../src/main.zig", "root/zig-out/report.txt", .{});
    try tmp.dir.symLink(io, "../src", "root/zig-out/srcdir", .{ .is_directory = true });
    try tmp.dir.symLink(io, "../../outside/secret.txt", "root/zig-out/escape.txt", .{});
    try tmp.dir.symLink(io, "missing.txt", "root/zig-out/dangling.txt", .{});
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "root" });
    defer allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
    defer allocator.free(root);

    var workspace = try workspace_mod.Workspace.init(allocator, io, root, null);
    defer workspace.deinit();
    var store = Store.init(&workspace, io, .{});

    for ([_][]const u8{ "zig-out/report.txt", "zig-out/srcdir", "zig-out/escape.txt", "zig-out/dangling.txt" }) |path| {
        const result = try store.port().delete(.{ .path = path, .missing_ok = false });
        try std.testing.expect(result.deleted);
        const link = try std.fs.path.join(allocator, &.{ "root", path });
        defer allocator.free(link);
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, link, .{ .follow_symlinks = false }));
    }
    // Every target is where it was. Deleting `zig-out/report.txt` used to
    // follow the link and remove src/main.zig.
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(source, try tmp.dir.readFile(io, "root/src/main.zig", &buf));
    try std.testing.expectEqualStrings("secret\n", try tmp.dir.readFile(io, "outside/secret.txt", &buf));
    try std.testing.expectEqual(std.Io.File.Kind.directory, (try tmp.dir.statFile(io, "root/src", .{})).kind);

    // A path that leaves the workspace, or names the root, deletes nothing.
    try std.testing.expectError(error.PathOutsideWorkspace, store.port().delete(.{ .path = "../outside/secret.txt", .missing_ok = false }));
    try std.testing.expectError(error.PathOutsideWorkspace, store.port().delete(.{ .path = ".", .missing_ok = false }));
    try std.testing.expectEqualStrings("secret\n", try tmp.dir.readFile(io, "outside/secret.txt", &buf));
}

test "filesystem workspace store reports an over-long path as PathTooLong" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try tmp.dir.createDirPath(io, "root");
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "root" });
    defer allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
    defer allocator.free(root);

    var workspace = try workspace_mod.Workspace.init(allocator, io, root, null);
    defer workspace.deinit();
    var store = Store.init(&workspace, io, .{});

    // Inside the workspace, so not PathOutsideWorkspace: too long to use.
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(allocator);
    for (0..workspace_mod.max_path_bytes / 2) |_| try long.appendSlice(allocator, "a/");
    try std.testing.expectError(error.PathTooLong, store.port().resolve(allocator, .{ .path = long.items }));
    try std.testing.expectError(error.PathTooLong, store.port().read(allocator, .{ .path = long.items, .max_bytes = 16 }));
    try std.testing.expectError(error.PathTooLong, store.port().write(.{ .path = long.items, .bytes = "x" }));
    try std.testing.expectError(error.PathTooLong, store.port().delete(.{ .path = long.items, .missing_ok = true }));
    // A single name longer than the file system holds is too long as well.
    var wide: std.ArrayList(u8) = .empty;
    defer wide.deinit(allocator);
    try wide.appendNTimes(allocator, 'b', 300);
    try std.testing.expectError(error.PathTooLong, store.port().read(allocator, .{ .path = wide.items, .max_bytes = 16 }));
}

/// Number of descriptors this process has open, counted in /proc/self/fd.
fn openDescriptorCount(io: std.Io) !usize {
    var dir = try std.Io.Dir.openDirAbsolute(io, "/proc/self/fd", .{ .iterate = true });
    defer dir.close(io);
    var count: usize = 0;
    var entries = dir.iterate();
    while (try entries.next(io)) |_| count += 1;
    return count;
}

test "filesystem workspace store scans cut short by max_files close every directory they opened" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // One chain of directories, so the walk is four levels down when it
    // reaches the files, and stops there.
    try tmp.dir.createDirPath(io, "root/scan/a/b/c/d");
    for ([_][]const u8{ "root/scan/a/b/c/d/1.zig", "root/scan/a/b/c/d/2.zig", "root/scan/a/b/c/d/3.zig" }) |path| {
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "x" });
    }
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "root" });
    defer allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
    defer allocator.free(root);

    var workspace = try workspace_mod.Workspace.init(allocator, io, root, null);
    defer workspace.deinit();
    var store = Store.init(&workspace, io, .{});

    const request: @import("../../app/ports.zig").WorkspaceDirectoryScanRequest = .{ .path = "scan", .suffix = ".zig", .max_files = 1 };
    const warm_up = try store.port().scanDirectory(allocator, request);
    warm_up.deinit(allocator);
    const before = try openDescriptorCount(io);
    for (0..16) |_| {
        const scan = try store.port().scanDirectory(allocator, request);
        defer scan.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 1), scan.entries.len);
    }
    // Each scan used to leave a, b, c and d open: 64 descriptors here.
    try std.testing.expectEqual(before, try openDescriptorCount(io));
}

test "filesystem workspace store keeps file modes and creates owner-only copies" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try tmp.dir.createDirPath(io, "root/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/src/private.zig", .data = "const a = 1;\n" });
    try tmp.dir.setFilePermissions(io, "root/src/private.zig", .fromMode(0o600), .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "root/src/tool.zig", .data = "const b = 1;\n" });
    try tmp.dir.setFilePermissions(io, "root/src/tool.zig", .fromMode(0o755), .{});
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "root" });
    defer allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
    defer allocator.free(root);

    var workspace = try workspace_mod.Workspace.init(allocator, io, root, null);
    defer workspace.deinit();
    var store = Store.init(&workspace, io, .{});

    // A replaced source file keeps its mode instead of becoming 0644.
    _ = try store.port().write(.{ .path = "src/private.zig", .bytes = "const a = 2;\n", .intent = .source_mutation });
    _ = try store.port().write(.{ .path = "src/tool.zig", .bytes = "const b = 2;\n", .intent = .source_mutation });
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), (try tmp.dir.statFile(io, "root/src/private.zig", .{})).permissions.toMode() & 0o777);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o755), (try tmp.dir.statFile(io, "root/src/tool.zig", .{})).permissions.toMode() & 0o777);

    // A copy of source created owner-only is mode 0600 whatever the umask.
    _ = try store.port().write(.{ .path = ".zigars-cache/copy/private.zig.preimage", .bytes = "const a = 1;\n", .owner_only = true });
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), (try tmp.dir.statFile(io, "root/.zigars-cache/copy/private.zig.preimage", .{})).permissions.toMode() & 0o777);
}

test "filesystem workspace store honours cancellation except in committed writes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try tmp.dir.createDirPath(io, "root/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/src/a.zig", .data = "const a = 1;\n" });
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "root" });
    defer allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
    defer allocator.free(root);

    var workspace = try workspace_mod.Workspace.init(allocator, io, root, null);
    defer workspace.deinit();
    var state: cancellation.State = .{};
    var store = Store.init(&workspace, io, .{ .cancellation_token = state.token() });
    const port = store.port();
    try port.checkCancelled();

    state.request("client cancelled");
    try std.testing.expectError(error.Cancelled, port.checkCancelled());
    try std.testing.expectError(error.Cancelled, port.write(.{ .path = "src/a.zig", .bytes = "const a = 2;\n", .intent = .source_mutation }));
    try std.testing.expectError(error.Cancelled, port.delete(.{ .path = "src/a.zig" }));
    // A source-write critical section that has begun, and its rollback,
    // still reach the disk.
    _ = try port.writeCommitted(.{ .path = "src/a.zig", .bytes = "const a = 2;\n", .intent = .source_mutation });
    const written = try tmp.dir.readFileAlloc(io, "root/src/a.zig", allocator, .limited(64));
    defer allocator.free(written);
    try std.testing.expectEqualStrings("const a = 2;\n", written);
    const deleted = try port.deleteCommitted(.{ .path = "src/a.zig" });
    try std.testing.expect(deleted.deleted);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "root/src/a.zig", .{}));
}

test "filesystem workspace store entry-only reads refuse a symlink and writes replace it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const owned = "{\"user\":\"data\"}\n";
    try tmp.dir.createDirPath(io, "root/.zigars-cache/artifacts");
    try tmp.dir.createDirPath(io, "root/data");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/data/user.jsonl", .data = owned });
    // A registry name planted as a link to an in-workspace file that is not
    // protected source: a plain read or artifact write would follow it.
    try tmp.dir.symLink(io, "../../data/user.jsonl", "root/.zigars-cache/artifacts/registry.jsonl", .{});
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "root" });
    defer allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
    defer allocator.free(root);

    var workspace = try workspace_mod.Workspace.init(allocator, io, root, null);
    defer workspace.deinit();
    var store = Store.init(&workspace, io, .{});
    const registry = ".zigars-cache/artifacts/registry.jsonl";

    try std.testing.expectError(error.Unavailable, store.port().read(allocator, .{ .path = registry, .for_output = true, .entry_only = true }));
    const written = try store.port().write(.{ .path = registry, .bytes = "", .entry_only = true });
    try std.testing.expect(written.replaced_existing);

    // The link was replaced by an empty file; the file it named is untouched.
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(owned, try tmp.dir.readFile(io, "root/data/user.jsonl", &buf));
    const stat = try tmp.dir.statFile(io, "root/" ++ registry, .{ .follow_symlinks = false });
    try std.testing.expectEqual(std.Io.File.Kind.file, stat.kind);
    try std.testing.expectEqual(@as(u64, 0), stat.size);
    const reread = try store.port().read(allocator, .{ .path = registry, .for_output = true, .entry_only = true });
    defer reread.deinit(allocator);
    try std.testing.expectEqualStrings("", reread.bytes);

    // The entry's own path still answers to the artifact policy.
    try tmp.dir.createDirPath(io, "root/src");
    try std.testing.expectError(error.ProtectedSourcePath, store.port().write(.{ .path = "src/new.zig", .bytes = "x", .entry_only = true }));
}
