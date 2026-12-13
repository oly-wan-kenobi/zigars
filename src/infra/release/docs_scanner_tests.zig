//! Pins the Scanner port contract: readAbsolute returns file bytes,
//! scanAbsoluteZigPaths filters to .zig only, scanWorkspacePaths includes .md,
//! and max_files truncation sets the truncated flag without returning an error.
const std = @import("std");
const docs_scanner = @import("docs_scanner.zig");
const workspace_mod = @import("../workspace/workspace.zig");

const Scanner = docs_scanner.Scanner;

test "docs scanner reads absolute files and scans zig and docs paths" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "root/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/src/main.zig", .data = "pub fn main() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "root/README.md", .data = "# docs\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "root/notes.txt", .data = "skip\n" });

    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "root" });
    defer allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
    defer allocator.free(root);
    const main_path = try std.fs.path.join(allocator, &.{ root, "src", "main.zig" });
    defer allocator.free(main_path);

    var workspace = try workspace_mod.Workspace.init(allocator, io, root, null);
    defer workspace.deinit();
    var scanner = Scanner.init(&workspace, io);
    const port = scanner.port();

    const read = try port.readAbsolute(allocator, .{ .path = main_path, .max_bytes = 1024 });
    defer read.deinit(allocator);
    try std.testing.expectEqualStrings("pub fn main() void {}\n", read.bytes);

    const zig_paths = try port.scanAbsoluteZigPaths(allocator, .{ .root = root });
    defer zig_paths.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), zig_paths.paths.len);
    try std.testing.expectEqualStrings("src/main.zig", zig_paths.paths[0].path);

    const docs_paths = try port.scanWorkspacePaths(allocator, .{});
    defer docs_paths.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), docs_paths.paths.len);

    const truncated = try port.scanAbsoluteZigPaths(allocator, .{ .root = root, .max_files = 0 });
    defer truncated.deinit(allocator);
    try std.testing.expect(truncated.truncated);
    try std.testing.expectEqual(@as(usize, 0), truncated.paths.len);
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

test "docs scanner scans cut short by max_files close every directory they opened" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // One chain of directories, so the walk is four levels down when it
    // reaches the files, and stops there.
    try tmp.dir.createDirPath(io, "root/a/b/c/d");
    for ([_][]const u8{ "root/a/b/c/d/1.zig", "root/a/b/c/d/2.md", "root/a/b/c/d/3.zig" }) |path| {
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "x" });
    }
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "root" });
    defer allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
    defer allocator.free(root);

    var workspace = try workspace_mod.Workspace.init(allocator, io, root, null);
    defer workspace.deinit();
    var scanner = Scanner.init(&workspace, io);
    const port = scanner.port();

    const warm_up = try port.scanWorkspacePaths(allocator, .{ .max_files = 1 });
    warm_up.deinit(allocator);
    const before = try openDescriptorCount(io);
    for (0..8) |_| {
        const docs = try port.scanWorkspacePaths(allocator, .{ .max_files = 1 });
        defer docs.deinit(allocator);
        try std.testing.expect(docs.truncated);
        try std.testing.expectEqual(@as(usize, 1), docs.paths.len);
        const zig = try port.scanAbsoluteZigPaths(allocator, .{ .root = root, .max_files = 1 });
        defer zig.deinit(allocator);
        try std.testing.expect(zig.truncated);
    }
    // Each scan used to leave a, b, c and d open: 64 descriptors here.
    try std.testing.expectEqual(before, try openDescriptorCount(io));
}
