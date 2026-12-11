//! Tests the artifact registry: upsert-replaces by path, JSONL round-trip, and
//! corrupt/negative-size line skipping. Prune-stale semantics live in the app
//! artifact usecase, which reads through the sandboxed workspace store.
const std = @import("std");
const artifacts = @import("registry.zig");
const workspace_mod = @import("../workspace/workspace.zig");

const Registry = artifacts.Registry;
const Provenance = artifacts.Provenance;
const identityFromBytes = artifacts.identityFromBytes;
const upsert = artifacts.upsert;
const registryValue = artifacts.registryValue;
const writeRegistry = artifacts.writeRegistry;
const loadRegistry = artifacts.loadRegistry;

/// Opens a workspace on a fresh `root` directory inside `tmp`.
fn tmpWorkspace(allocator: std.mem.Allocator, io: std.Io, tmp: *std.testing.TmpDir) !workspace_mod.Workspace {
    try tmp.dir.createDirPath(io, "root");
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "root" });
    defer allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
    defer allocator.free(root);
    return workspace_mod.Workspace.init(allocator, io, root, null);
}

test "artifact registry upserts and loads jsonl entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var workspace = try tmpWorkspace(allocator, io, &tmp);
    defer workspace.deinit();

    var registry: Registry = .{};
    defer registry.deinit(allocator);
    const data = "profile data\n";
    const identity = try identityFromBytes(allocator, "zig-out/profile.svg", "/workspace/zig-out/profile.svg", data);
    defer allocator.free(identity.sha256);
    try upsert(&registry, allocator, .{
        .identity = identity,
        .provenance = .{
            .producer = "zig_flamegraph",
            .artifact_kind = "profile_svg",
            .command_argv = &.{ "zflame", "recursive", "profile.folded" },
            .backend_name = "zflame",
            .backend_version = "unknown",
            .target = "native",
            .toolchain = .{ .zig_path = "zig" },
        },
        .indexed_at_unix_ms = 1234,
    });
    try upsert(&registry, allocator, .{
        .identity = identity,
        .provenance = .{
            .producer = "zig_flamegraph",
            .artifact_kind = "profile_svg",
            .command_argv = &.{ "zflame", "recursive", "profile.folded" },
            .backend_name = "zflame",
            .backend_version = "unknown",
            .target = "native",
            .notes = "updated",
            .toolchain = .{ .zig_path = "zig" },
        },
        .indexed_at_unix_ms = 5678,
    });
    try std.testing.expectEqual(@as(usize, 1), registry.entries.items.len);
    try std.testing.expectEqualStrings("updated", registry.entries.items[0].notes);
    const registry_json = try registryValue(allocator, registry);
    try std.testing.expectEqual(@as(usize, 1), registry_json.array.items.len);
    try writeRegistry(allocator, io, &workspace, registry);

    var loaded = try loadRegistry(allocator, io, &workspace);
    defer loaded.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), loaded.entries.items.len);
    try std.testing.expectEqualStrings("zig-out/profile.svg", loaded.entries.items[0].path);
    try std.testing.expectEqualStrings(identity.sha256, loaded.entries.items[0].sha256);
    try std.testing.expectEqualStrings("zflame", loaded.entries.items[0].backend_name);
}

test "artifact registry load skips malformed and negative-size lines but keeps good entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Produce one canonical good JSONL line via the public writer so the fixture cannot drift.
    var good_registry: Registry = .{};
    defer good_registry.deinit(allocator);
    const data = "profile data\n";
    const identity = try identityFromBytes(allocator, "zig-out/profile.svg", "/workspace/zig-out/profile.svg", data);
    defer allocator.free(identity.sha256);
    try upsert(&good_registry, allocator, .{
        .identity = identity,
        .provenance = .{
            .producer = "zig_flamegraph",
            .artifact_kind = "profile_svg",
            .toolchain = .{ .zig_path = "zig" },
        },
        .indexed_at_unix_ms = 1234,
    });
    var workspace = try tmpWorkspace(allocator, io, &tmp);
    defer workspace.deinit();
    try writeRegistry(allocator, io, &workspace, good_registry);
    const good_line_raw = try tmp.dir.readFileAlloc(io, "root/" ++ artifacts.default_registry_path, allocator, .limited(64 * 1024));
    defer allocator.free(good_line_raw);
    const good_line = std.mem.trim(u8, good_line_raw, " \t\r\n");

    // A negative byte count is corrupt/tampered; the @intCast must not trap and the line is dropped.
    const negative_bytes_line = try std.mem.replaceOwned(u8, allocator, good_line, "\"bytes\":13", "\"bytes\":-1");
    defer allocator.free(negative_bytes_line);
    try std.testing.expect(!std.mem.eql(u8, negative_bytes_line, good_line));

    // Compose a registry: one good line, one syntactically broken line, one negative-size line.
    const composed = try std.fmt.allocPrint(allocator, "{s}\n{{ this is not json\n{s}\n", .{ good_line, negative_bytes_line });
    defer allocator.free(composed);
    try tmp.dir.writeFile(io, .{ .sub_path = "root/" ++ artifacts.default_registry_path, .data = composed });

    var loaded = try loadRegistry(allocator, io, &workspace);
    defer loaded.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), loaded.entries.items.len);
    try std.testing.expectEqualStrings("zig-out/profile.svg", loaded.entries.items[0].path);
    try std.testing.expectEqual(@as(usize, data.len), loaded.entries.items[0].bytes);
}
