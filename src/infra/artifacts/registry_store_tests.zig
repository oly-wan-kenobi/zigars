//! Tests the ArtifactStore port: write-then-read round-trip, provenance
//! recording, path-traversal rejection, read scoping to the artifact prefix,
//! and allocation-failure resilience for put and recordWorkspace operations.
const std = @import("std");
const builtin = @import("builtin");
const registry_store = @import("registry_store.zig");
const artifacts = @import("registry.zig");
const workspace_mod = @import("../workspace/workspace.zig");

const Store = registry_store.Store;

/// Replays an artifact store operation until the failing allocator stops injecting errors.
fn exerciseAllocationFailures(comptime operation: fn (std.mem.Allocator) anyerror!void) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var saw_out_of_memory = false;
    for (0..64) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        operation(failing.allocator()) catch |err| {
            std.debug.assert(err == error.OutOfMemory or err == error.Unavailable);
            if (err == error.OutOfMemory) saw_out_of_memory = true;
            continue;
        };
    }
    try std.testing.expect(saw_out_of_memory);
}

/// Writes an artifact using the supplied test allocator.
fn putArtifactWithAllocator(operation_allocator: std.mem.Allocator) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const setup_allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "root");
    const base = try std.fs.path.join(setup_allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "root" });
    defer setup_allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, setup_allocator);
    defer setup_allocator.free(root);

    var workspace = try workspace_mod.Workspace.init(setup_allocator, io, root, null);
    defer workspace.deinit();
    var store = Store.init(&workspace, io, .{ .zig_path = "zig" });

    const ref = store.port().put(operation_allocator, .{
        .namespace = "reports",
        .name = "summary.json",
        .kind = "json_report",
        .bytes = "{\"ok\":true}\n",
        .provenance = "allocation-test",
    }) catch |err| {
        // A put that failed before the registry recorded the payload leaves
        // no payload; one that failed after leaves both, so the registry
        // never names a missing file.
        const payload_exists = if (tmp.dir.statFile(io, "root/.zigars-cache/artifacts/reports/summary.json", .{})) |_| true else |_| false;
        var registry = try artifacts.loadRegistry(setup_allocator, io, &workspace);
        defer registry.deinit(setup_allocator);
        try std.testing.expectEqual(payload_exists, registry.entries.items.len == 1);
        return err;
    };
    defer ref.deinit(operation_allocator);
}

/// Records a workspace artifact using the supplied test allocator.
fn recordWorkspaceWithAllocator(operation_allocator: std.mem.Allocator) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const setup_allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "root/zig-out");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/zig-out/report.txt", .data = "existing artifact\n" });
    const base = try std.fs.path.join(setup_allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "root" });
    defer setup_allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, setup_allocator);
    defer setup_allocator.free(root);

    var workspace = try workspace_mod.Workspace.init(setup_allocator, io, root, null);
    defer workspace.deinit();
    var store = Store.init(&workspace, io, .{ .zig_path = "zig" });

    const ref = try store.port().recordWorkspace(operation_allocator, .{
        .path = "zig-out/report.txt",
        .producer = "allocation-test",
        .artifact_kind = "text",
        .toolchain = .{ .zig_path = "zig" },
    });
    defer ref.deinit(operation_allocator);
}

test "artifact registry store writes reads and records provenance" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "root");
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "root" });
    defer allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
    defer allocator.free(root);

    var workspace = try workspace_mod.Workspace.init(allocator, io, root, null);
    defer workspace.deinit();
    var store = Store.init(&workspace, io, .{ .zig_path = "zig", .zls_path = "zls", .zflame_path = "zflame", .diff_folded_path = "diff-folded" });

    const ref = try store.port().put(allocator, .{
        .namespace = "reports",
        .name = "summary.json",
        .kind = "json_report",
        .bytes = "{\"ok\":true}\n",
        .provenance = "artifact_test",
    });
    defer ref.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 12), ref.bytes_written);
    try std.testing.expectEqualStrings(".zigars-cache/artifacts/reports/summary.json", ref.id);

    const read_result = try store.port().read(allocator, .{ .id = ref.id });
    defer read_result.deinit(allocator);
    try std.testing.expectEqualStrings("{\"ok\":true}\n", read_result.bytes);

    var registry = try artifacts.loadRegistry(allocator, io, &workspace);
    defer registry.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), registry.entries.items.len);
    try std.testing.expectEqualStrings(ref.id, registry.entries.items[0].path);
    try std.testing.expectEqualStrings("artifact_test", registry.entries.items[0].producer);
    try std.testing.expectEqualStrings("json_report", registry.entries.items[0].artifact_kind);
    try std.testing.expectEqualStrings(ref.checksum.?, registry.entries.items[0].sha256);
}

test "artifact registry store rejects path traversal names" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "root");
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "root" });
    defer allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
    defer allocator.free(root);

    var workspace = try workspace_mod.Workspace.init(allocator, io, root, null);
    defer workspace.deinit();
    var store = Store.init(&workspace, io, .{ .zig_path = "zig" });

    try std.testing.expectError(error.InvalidRequest, store.port().put(allocator, .{
        .namespace = "reports",
        .name = "../escape.json",
        .kind = "json_report",
        .bytes = "{}",
    }));
}

test "artifact registry store read is scoped to artifact ids" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "root/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/src/main.zig", .data = "pub const not_artifact = true;\n" });
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "root" });
    defer allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
    defer allocator.free(root);

    var workspace = try workspace_mod.Workspace.init(allocator, io, root, null);
    defer workspace.deinit();
    var store = Store.init(&workspace, io, .{ .zig_path = "zig" });

    const ref = try store.port().put(allocator, .{
        .namespace = "reports",
        .name = "scoped.txt",
        .kind = "text",
        .bytes = "artifact bytes",
        .provenance = "artifact_read_scope_test",
    });
    defer ref.deinit(allocator);
    const read_result = try store.port().read(allocator, .{ .id = ref.id });
    defer read_result.deinit(allocator);
    try std.testing.expectEqualStrings("artifact bytes", read_result.bytes);

    try std.testing.expectError(error.InvalidRequest, store.port().read(allocator, .{ .id = "src/main.zig" }));
    try std.testing.expectError(error.InvalidRequest, store.port().read(allocator, .{ .id = ".zigars-cache/artifacts/reports/../escape.txt" }));
    try std.testing.expectError(error.InvalidRequest, store.port().read(allocator, .{ .id = "/tmp/escape.txt" }));
}

test "artifact registry store maps upsert allocation failures" {
    try exerciseAllocationFailures(putArtifactWithAllocator);
    try exerciseAllocationFailures(recordWorkspaceWithAllocator);
}

test "artifact registry store refuses to record provided bytes over source" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "root/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/src/main.zig", .data = "pub fn main() void {}\n" });
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "root" });
    defer allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
    defer allocator.free(root);

    var workspace = try workspace_mod.Workspace.init(allocator, io, root, null);
    defer workspace.deinit();
    var store = Store.init(&workspace, io, .{ .zig_path = "zig" });

    try std.testing.expectError(error.ProtectedSourcePath, store.port().recordWorkspace(allocator, .{
        .path = "src/main.zig",
        .bytes = "<svg/>",
        .producer = "artifact_test",
        .artifact_kind = "svg",
        .toolchain = .{ .zig_path = "zig" },
    }));
    var buf: [64]u8 = undefined;
    const unchanged = try tmp.dir.readFile(io, "root/src/main.zig", &buf);
    try std.testing.expectEqualStrings("pub fn main() void {}\n", unchanged);
}

test "artifact registry store never writes the registry through a planted symlink" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const source = "pub fn main() void {}\n";
    const git_config = "[core]\n\trepositoryformatversion = 0\n";
    try tmp.dir.createDirPath(io, "root/src");
    try tmp.dir.createDirPath(io, "root/.git");
    try tmp.dir.createDirPath(io, "root/.zigars-cache/artifacts");
    try tmp.dir.createDirPath(io, "root/zig-out");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/src/main.zig", .data = source });
    try tmp.dir.writeFile(io, .{ .sub_path = "root/.git/config", .data = git_config });
    try tmp.dir.writeFile(io, .{ .sub_path = "root/zig-out/report.txt", .data = "report\n" });
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "root" });
    defer allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
    defer allocator.free(root);

    var workspace = try workspace_mod.Workspace.init(allocator, io, root, null);
    defer workspace.deinit();
    var store = Store.init(&workspace, io, .{ .zig_path = "zig" });

    // A repository can commit the registry as a link to its own source or to
    // `.git/config`. Every artifact recorder then rewrote the link's target
    // with registry JSONL. Now the load refuses the link (no-follow open) and
    // nothing is written.
    const registry_rel = "root/" ++ artifacts.default_registry_path;
    for ([_][]const u8{ "../../src/main.zig", "../../.git/config", "../../src/missing.zig" }) |target| {
        tmp.dir.deleteFile(io, registry_rel) catch {};
        try tmp.dir.symLink(io, target, registry_rel, .{});
        try std.testing.expectError(error.Unavailable, store.port().put(allocator, .{
            .namespace = "reports",
            .name = "summary.json",
            .kind = "json_report",
            .bytes = "{}\n",
        }));
        try std.testing.expectError(error.Unavailable, store.port().recordWorkspace(allocator, .{
            .path = "zig-out/report.txt",
            .producer = "artifact_test",
            .artifact_kind = "text",
            .toolchain = .{ .zig_path = "zig" },
        }));
        var buf: [128]u8 = undefined;
        try std.testing.expectEqualStrings(source, try tmp.dir.readFile(io, "root/src/main.zig", &buf));
        try std.testing.expectEqualStrings(git_config, try tmp.dir.readFile(io, "root/.git/config", &buf));
        // The refused put left no payload behind.
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "root/.zigars-cache/artifacts/reports/summary.json", .{}));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "root/src/missing.zig", .{}));
        // The link itself is still the registry entry: nothing replaced it.
        var link_buf: [64]u8 = undefined;
        try std.testing.expectEqualStrings(target, link_buf[0..try tmp.dir.readLink(io, registry_rel, &link_buf)]);
    }

    // A registry directory that leads into `.git/` is protected as a whole.
    try tmp.dir.deleteTree(io, "root/.zigars-cache/artifacts");
    try tmp.dir.symLink(io, "../.git", "root/.zigars-cache/artifacts", .{ .is_directory = true });
    try std.testing.expectError(error.ProtectedSourcePath, store.port().recordWorkspace(allocator, .{
        .path = "zig-out/report.txt",
        .producer = "artifact_test",
        .artifact_kind = "text",
        .toolchain = .{ .zig_path = "zig" },
    }));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "root/.git/registry.jsonl", .{}));

    // A plain registry works as before.
    try tmp.dir.deleteFile(io, "root/.zigars-cache/artifacts");
    const ref = try store.port().recordWorkspace(allocator, .{
        .path = "zig-out/report.txt",
        .producer = "artifact_test",
        .artifact_kind = "text",
        .toolchain = .{ .zig_path = "zig" },
    });
    defer ref.deinit(allocator);
    var registry = try artifacts.loadRegistry(allocator, io, &workspace);
    defer registry.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), registry.entries.items.len);
}

test "artifact registry store fails at once on a FIFO at the registry path" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "root/.zigars-cache/artifacts");
    try tmp.dir.createDirPath(io, "root/zig-out");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/zig-out/report.txt", .data = "report\n" });
    // A FIFO with no writer: a blocking open of it never returns, and the
    // dispatcher thread that made it stopped answering every later request.
    const linux = std.os.linux;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknodat(tmp.dir.handle, "root/" ++ artifacts.default_registry_path, linux.S.IFIFO | 0o644, 0)));
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "root" });
    defer allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
    defer allocator.free(root);

    var workspace = try workspace_mod.Workspace.init(allocator, io, root, null);
    defer workspace.deinit();
    var store = Store.init(&workspace, io, .{ .zig_path = "zig" });

    try std.testing.expectError(error.Unavailable, store.port().recordWorkspace(allocator, .{
        .path = "zig-out/report.txt",
        .producer = "artifact_test",
        .artifact_kind = "text",
        .toolchain = .{ .zig_path = "zig" },
    }));
    try std.testing.expectError(error.NotRegularFile, artifacts.loadRegistry(allocator, io, &workspace));
    try std.testing.expectError(error.NotRegularFile, artifacts.preimageIdentity(allocator, io, &workspace));
}
