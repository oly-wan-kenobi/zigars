//! Tests for Scanner: pins that .zig-cache paths are excluded, that partial
//! results are cleaned up on allocation failure, and that the result count
//! matches only non-skipped .zig source files.
const std = @import("std");
const builtin = @import("builtin");
const ports = @import("../../app/ports.zig");
const scanner_mod = @import("scanner.zig");
const workspace_mod = @import("workspace.zig");

const Scanner = scanner_mod.Scanner;

test "workspace scanner enumerates zig files and skips cache paths" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try tmp.dir.createDirPath(io, "root/src");
    try tmp.dir.createDirPath(io, "root/.zig-cache");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/src/main.zig", .data = "pub fn main() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "root/src/lib.zig", .data = "pub const x = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "root/.zig-cache/generated.zig", .data = "pub const ignored = true;\n" });

    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "root" });
    defer allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
    defer allocator.free(root);

    var workspace = try workspace_mod.Workspace.init(allocator, io, root, null);
    defer workspace.deinit();
    var scanner = Scanner.init(&workspace, io);

    const result = try scanner.port().scanZigFiles(allocator, .{});
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), result.files.len);
}

test "workspace scanner cleans partial results on allocation failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try tmp.dir.createDirPath(io, "root/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/src/main.zig", .data = "pub fn main() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "root/src/lib.zig", .data = "pub const x = 1;\n" });

    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "root" });
    defer allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
    defer allocator.free(root);

    var workspace = try workspace_mod.Workspace.init(allocator, io, root, null);
    defer workspace.deinit();
    var scanner = Scanner.init(&workspace, io);

    var saw_oom = false;
    for (0..32) |fail_index| {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index });
        const result = scanner.port().scanZigFiles(failing.allocator(), .{}) catch |err| {
            if (err == error.OutOfMemory) saw_oom = true;
            continue;
        };
        result.deinit(failing.allocator());
    }
    try std.testing.expect(saw_oom);
}

test "workspace scanner caps sorted paths and reports what the cap left out" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // Created out of order so readdir order cannot happen to be sorted order.
    for ([_][]const u8{ "root/src/f5.zig", "root/src/f1.zig", "root/src/f4.zig", "root/b.zig", "root/src/f2.zig", "root/a.zig", "root/src/f3.zig" }) |path| {
        if (std.fs.path.dirname(path)) |dir| try tmp.dir.createDirPath(io, dir);
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "pub const x = 1;\n" });
    }

    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "root" });
    defer allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
    defer allocator.free(root);

    var workspace = try workspace_mod.Workspace.init(allocator, io, root, null);
    defer workspace.deinit();
    var scanner = Scanner.init(&workspace, io);

    const capped = try scanner.port().scanZigFiles(allocator, .{ .max_files = 3 });
    defer capped.deinit(allocator);
    try std.testing.expect(capped.truncated);
    try std.testing.expectEqual(@as(?usize, 7), capped.matched_file_count);
    try std.testing.expectEqual(@as(usize, 3), capped.files.len);
    try std.testing.expectEqualStrings("a.zig", capped.files[0].path);
    try std.testing.expectEqualStrings("b.zig", capped.files[1].path);
    try std.testing.expectEqualStrings("src" ++ std.fs.path.sep_str ++ "f1.zig", capped.files[2].path);

    const whole = try scanner.port().scanZigFiles(allocator, .{ .max_files = 7 });
    defer whole.deinit(allocator);
    try std.testing.expect(!whole.truncated);
    try std.testing.expectEqual(@as(usize, 7), whole.files.len);
    try std.testing.expectEqualStrings("src" ++ std.fs.path.sep_str ++ "f5.zig", whole.files[6].path);
}

test "workspace scanner skips generated and metadata directories by whole name" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const kept = [_][]const u8{ "zig-outline.zig", "zig-output/real.zig", "src/.github.zig", "node_modules_notes/x.zig" };
    const skipped = [_][]const u8{ ".git/hooks/x.zig", "node_modules/pkg/x.zig", "zig-out/bin/x.zig", "zig-pkg/dep/x.zig", ".zig-cache/o/x.zig", ".zigars-cache/x.zig", "src/zig-out/x.zig" };
    for (kept ++ skipped) |path| {
        const full = try std.fs.path.join(allocator, &.{ "root", path });
        defer allocator.free(full);
        if (std.fs.path.dirname(full)) |dir| try tmp.dir.createDirPath(io, dir);
        try tmp.dir.writeFile(io, .{ .sub_path = full, .data = "pub const x = 1;\n" });
    }

    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "root" });
    defer allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
    defer allocator.free(root);

    var workspace = try workspace_mod.Workspace.init(allocator, io, root, null);
    defer workspace.deinit();
    var scanner = Scanner.init(&workspace, io);

    const result = try scanner.port().scanZigFiles(allocator, .{});
    defer result.deinit(allocator);
    try std.testing.expect(!result.truncated);
    try std.testing.expectEqual(kept.len, result.files.len);
    for (result.files) |file| {
        var found = false;
        for (kept) |path| {
            const native = try allocator.dupe(u8, path);
            defer allocator.free(native);
            std.mem.replaceScalar(u8, native, '/', std.fs.path.sep);
            if (std.mem.eql(u8, native, file.path)) found = true;
        }
        try std.testing.expect(found);
    }
}

test "workspace scanner skips unreadable directories and reports them" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // One more locked directory than the scanner keeps paths for.
    const locked_count = ports.WorkspaceScanResult.max_unreadable_dir_samples + 1;
    for ([_][]const u8{ "root/a.zig", "root/z/needle.zig" }) |path| {
        if (std.fs.path.dirname(path)) |dir| try tmp.dir.createDirPath(io, dir);
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "pub const x = 1;\n" });
    }
    var locked_names: [locked_count][16]u8 = undefined;
    var locked_paths: [locked_count][]const u8 = undefined;
    for (&locked_names, &locked_paths, 0..) |*buf, *path, index| {
        path.* = try std.fmt.bufPrint(buf, "root/locked{d:0>2}", .{index});
        try tmp.dir.createDirPath(io, path.*);
        const hidden = try std.fs.path.join(allocator, &.{ path.*, "hidden.zig" });
        defer allocator.free(hidden);
        try tmp.dir.writeFile(io, .{ .sub_path = hidden, .data = "pub const hidden = 1;\n" });
    }
    var locked_upto: usize = 0;
    defer for (locked_paths[0..locked_upto]) |path| {
        tmp.dir.setFilePermissions(io, path, @fromBackingInt(@intCast(0o755)), .{}) catch {};
    };
    for (locked_paths) |path| {
        try tmp.dir.setFilePermissions(io, path, @fromBackingInt(@intCast(0)), .{});
        locked_upto += 1;
    }
    // A process that may read any directory (root, or one holding
    // CAP_DAC_READ_SEARCH) still opens a mode-000 directory, so there is
    // nothing unreadable to skip.
    if (tmp.dir.openDir(io, locked_paths[0], .{ .iterate = true })) |opened| {
        opened.close(io);
        return error.SkipZigTest;
    } else |_| {}

    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "root" });
    defer allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
    defer allocator.free(root);

    var workspace = try workspace_mod.Workspace.init(allocator, io, root, null);
    defer workspace.deinit();
    var scanner = Scanner.init(&workspace, io);

    const result = try scanner.port().scanZigFiles(allocator, .{});
    defer result.deinit(allocator);
    try std.testing.expect(!result.truncated);
    try std.testing.expectEqual(@as(usize, 2), result.files.len);
    try std.testing.expectEqualStrings("a.zig", result.files[0].path);
    try std.testing.expectEqualStrings("z" ++ std.fs.path.sep_str ++ "needle.zig", result.files[1].path);
    try std.testing.expectEqual(@as(?usize, 2), result.matched_file_count);
    try std.testing.expectEqual(@as(usize, locked_count), result.unreadable_dir_count);
    try std.testing.expectEqual(ports.WorkspaceScanResult.max_unreadable_dir_samples, result.unreadable_dirs.len);
    for (result.unreadable_dirs) |dir| try std.testing.expect(std.mem.startsWith(u8, dir, "locked"));

    // Every allocation failure is reported as out of memory, never as a
    // skipped directory, and leaves nothing behind.
    for (0..64) |fail_index| {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index });
        const partial = scanner.port().scanZigFiles(failing.allocator(), .{}) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        partial.deinit(failing.allocator());
    }
}
