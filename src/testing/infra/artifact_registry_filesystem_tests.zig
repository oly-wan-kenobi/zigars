//! Pins the app-layer artifact registry against the real filesystem store:
//! loading, the prune preimage and the prune rewrite act on the registry
//! entry itself, so a symlink planted at the registry name is never read
//! through or written through.
const std = @import("std");
const builtin = @import("builtin");

const app_context = @import("../../app/context.zig");
const artifact_registry = @import("../../app/usecases/artifacts/registry.zig");
const filesystem = @import("../../infra/workspace/filesystem.zig");
const workspace_mod = @import("../../infra/workspace/workspace.zig");

test "artifact registry prune never reads or rewrites the file a planted registry symlink names" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // A user file that parses as a registry with one stale entry, so a prune
    // that followed the link would empty it.
    const user_jsonl =
        \\{"path":"gone.bin","abs_path":"/repo/gone.bin","bytes":3,"sha256":"00","indexed_at_unix_ms":1,"provenance":{"producer":"user","artifact_kind":"bin","toolchain":{}}}
        \\
    ;
    try tmp.dir.createDirPath(io, "root/.zigars-cache/artifacts");
    try tmp.dir.createDirPath(io, "root/data");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/data/user.jsonl", .data = user_jsonl });
    try tmp.dir.symLink(io, "../../data/user.jsonl", "root/" ++ artifact_registry.default_registry_path, .{});
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "root" });
    defer allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
    defer allocator.free(root);

    var workspace = try workspace_mod.Workspace.init(allocator, io, root, null);
    defer workspace.deinit();
    var store = filesystem.Store.init(&workspace, io, .{});
    const context = app_context.ArtifactContext{
        .workspace = .{ .root = root },
        .workspace_store = store.port(),
    };

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    // The link is refused rather than read as the registry.
    try std.testing.expectError(error.Unavailable, artifact_registry.readRegistrySnapshot(scratch, context));
    try std.testing.expectError(error.Unavailable, artifact_registry.preimageIdentity(scratch, context));

    // A rewrite replaces the link and leaves the user's file as it was.
    try artifact_registry.persistRegistrySnapshot(scratch, context, &.{});
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(user_jsonl, try tmp.dir.readFile(io, "root/data/user.jsonl", &buf));
    const stat = try tmp.dir.statFile(io, "root/" ++ artifact_registry.default_registry_path, .{ .follow_symlinks = false });
    try std.testing.expectEqual(std.Io.File.Kind.file, stat.kind);
    const loaded = try artifact_registry.readRegistrySnapshot(scratch, context);
    try std.testing.expectEqual(@as(usize, 0), loaded.entries.len);
}
