//! Tests for the bearer-token file effects: owner-only creation, replacement
//! of a stale file or a planted symlink, bounded reads, and removal.
const std = @import("std");
const builtin = @import("builtin");
const token_file = @import("token_file.zig");

const Io = std.Io;

/// Absolute path of a fresh temporary directory; caller frees.
fn tmpRoot(allocator: std.mem.Allocator, io: Io, tmp: *std.testing.TmpDir) ![:0]u8 {
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..] });
    defer allocator.free(base);
    return Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
}

test "publish creates the cache directory and an owner-only token file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const root = try tmpRoot(allocator, io, &tmp);
    defer allocator.free(root);
    const cache = try std.fs.path.join(allocator, &.{ root, "nested", ".zigars-cache" });
    defer allocator.free(cache);

    try token_file.publish(io, cache, "http-8080.token", "abc123");
    const path = try std.fs.path.join(allocator, &.{ cache, "http-8080.token" });
    defer allocator.free(path);
    const contents = try token_file.read(io, allocator, path, 64);
    defer allocator.free(contents);
    try std.testing.expectEqualStrings("abc123\n", contents);
    try std.testing.expect(!token_file.accessibleToOthers(io, path));
    if (comptime @hasDecl(Io.File.Permissions, "toMode")) {
        const stat = try Io.Dir.cwd().statFile(io, path, .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0), stat.permissions.toMode() & 0o077);
    }

    try token_file.remove(io, path);
    try token_file.remove(io, path);
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, path, .{}));
}

test "publish replaces a stale file and never follows a planted symlink" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const root = try tmpRoot(allocator, io, &tmp);
    defer allocator.free(root);

    // A world-readable stale file is replaced by a fresh owner-only one.
    try tmp.dir.writeFile(io, .{ .sub_path = "http-1.token", .data = "stale" });
    try token_file.publish(io, root, "http-1.token", "fresh");
    const stale_path = try std.fs.path.join(allocator, &.{ root, "http-1.token" });
    defer allocator.free(stale_path);
    const fresh = try token_file.read(io, allocator, stale_path, 64);
    defer allocator.free(fresh);
    try std.testing.expectEqualStrings("fresh\n", fresh);
    try std.testing.expect(!token_file.accessibleToOthers(io, stale_path));

    if (builtin.os.tag == .windows) return;
    // A symlink at the name pointing elsewhere is removed, and its target untouched.
    try tmp.dir.writeFile(io, .{ .sub_path = "victim.txt", .data = "keep" });
    try tmp.dir.symLink(io, "victim.txt", "http-2.token", .{});
    try token_file.publish(io, root, "http-2.token", "token");
    const victim = try tmp.dir.readFileAlloc(io, "victim.txt", allocator, .limited(64));
    defer allocator.free(victim);
    try std.testing.expectEqualStrings("keep", victim);
    const link_path = try std.fs.path.join(allocator, &.{ root, "http-2.token" });
    defer allocator.free(link_path);
    const published = try token_file.read(io, allocator, link_path, 64);
    defer allocator.free(published);
    try std.testing.expectEqualStrings("token\n", published);
}

test "read is bounded and flags files other users can read" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const root = try tmpRoot(allocator, io, &tmp);
    defer allocator.free(root);

    try tmp.dir.writeFile(io, .{ .sub_path = "big.token", .data = &@as([32]u8, @splat('x')), .flags = .{ .permissions = if (@hasDecl(Io.File.Permissions, "fromMode")) .fromMode(0o644) else .default_file } });
    const path = try std.fs.path.join(allocator, &.{ root, "big.token" });
    defer allocator.free(path);
    try std.testing.expectError(error.StreamTooLong, token_file.read(io, allocator, path, 31));
    const exact = try token_file.read(io, allocator, path, 32);
    defer allocator.free(exact);
    try std.testing.expectEqual(@as(usize, 32), exact.len);
    if (comptime @hasDecl(Io.File.Permissions, "toMode")) {
        try std.testing.expect(token_file.accessibleToOthers(io, path));
    }
    const missing = try std.fs.path.join(allocator, &.{ root, "missing.token" });
    defer allocator.free(missing);
    try std.testing.expectError(error.FileNotFound, token_file.read(io, allocator, missing, 32));
    try std.testing.expect(!token_file.accessibleToOthers(io, missing));
}
