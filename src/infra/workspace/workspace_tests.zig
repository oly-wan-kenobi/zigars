//! Tests for Workspace: pins canonicalization, symlink sandbox enforcement
//! (inside vs. outside root), output parent traversal, cache root rejection,
//! and TOCTOU-aware read/write containment against swapped symlinks.
const std = @import("std");
const builtin = @import("builtin");
const workspace_mod = @import("workspace.zig");

const Workspace = workspace_mod.Workspace;
const WorkspaceError = workspace_mod.WorkspaceError;
const isInside = workspace_mod.isInside;
const BroadWorkspace = @import("../../domain/workspace_scope.zig").BroadWorkspace;

test "workspace init canonicalizes relative root" {
    var ws = try Workspace.init(std.testing.allocator, std.testing.io, ".", null);
    defer ws.deinit();
    try std.testing.expect(std.fs.path.isAbsolute(ws.root));
}

test "workspace init accepts explicit cache output inside root" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "root");
    const rel_base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..] });
    defer allocator.free(rel_base);
    const base_z = try std.Io.Dir.cwd().realPathFileAlloc(io, rel_base, allocator);
    defer allocator.free(base_z);
    const root = try std.fs.path.join(allocator, &.{ base_z[0..], "root" });
    defer allocator.free(root);
    const expected_cache = try std.fs.path.join(allocator, &.{ root, "cache" });
    defer allocator.free(expected_cache);

    var ws = try Workspace.init(allocator, io, root, "cache");
    defer ws.deinit();
    try std.testing.expectEqualStrings(expected_cache, ws.cache_root);
}

test "workspace resolves absolute output paths only when inside root" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "root/out");
    const rel_base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..] });
    defer allocator.free(rel_base);
    const base_z = try std.Io.Dir.cwd().realPathFileAlloc(io, rel_base, allocator);
    defer allocator.free(base_z);
    const root = try std.fs.path.join(allocator, &.{ base_z[0..], "root" });
    defer allocator.free(root);
    const inside = try std.fs.path.join(allocator, &.{ root, "out", "generated.zig" });
    defer allocator.free(inside);
    const outside = try std.fs.path.join(allocator, &.{ base_z[0..], "outside.zig" });
    defer allocator.free(outside);

    var ws = try Workspace.init(allocator, io, root, null);
    defer ws.deinit();
    const resolved = try ws.resolveOutput(inside);
    defer allocator.free(resolved);
    try std.testing.expectEqualStrings(inside, resolved);
    try std.testing.expectError(WorkspaceError.PathOutsideWorkspace, ws.resolveOutput(outside));
}

test "workspace relative only trims root at path boundary" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const ws = Workspace{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .root = "/tmp/project",
        .cache_root = "/tmp/project/.zigars-cache",
    };

    try std.testing.expectEqualStrings(".", ws.relative("/tmp/project"));
    try std.testing.expectEqualStrings("src/main.zig", ws.relative("/tmp/project/src/main.zig"));
    try std.testing.expectEqualStrings("/tmp/projectile/src/main.zig", ws.relative("/tmp/projectile/src/main.zig"));
}

test "workspace allows symlinked input inside root" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "root/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/src/main.zig", .data = "pub const internal = true;\n" });

    const rel_base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..] });
    defer allocator.free(rel_base);
    const base_z = try std.Io.Dir.cwd().realPathFileAlloc(io, rel_base, allocator);
    defer allocator.free(base_z);
    const base = base_z[0..];
    const root = try std.fs.path.join(allocator, &.{ base, "root" });
    defer allocator.free(root);
    const target_file = try std.fs.path.join(allocator, &.{ root, "src", "main.zig" });
    defer allocator.free(target_file);
    const link_file = try std.fs.path.join(allocator, &.{ root, "link.zig" });
    defer allocator.free(link_file);

    try std.Io.Dir.symLinkAbsolute(io, target_file, link_file, .{});

    var ws = try Workspace.init(allocator, io, root, null);
    defer ws.deinit();
    const resolved = try ws.resolve("link.zig");
    defer allocator.free(resolved);
    try std.testing.expectEqualStrings(target_file, resolved);
}

test "workspace rejects symlinked input outside root" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "root");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/outside.zig", .data = "pub const escaped = true;\n" });

    const rel_base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..] });
    defer allocator.free(rel_base);
    const base_z = try std.Io.Dir.cwd().realPathFileAlloc(io, rel_base, allocator);
    defer allocator.free(base_z);
    const base = base_z[0..];
    const root = try std.fs.path.join(allocator, &.{ base, "root" });
    defer allocator.free(root);
    const outside_file = try std.fs.path.join(allocator, &.{ base, "outside", "outside.zig" });
    defer allocator.free(outside_file);
    const link_file = try std.fs.path.join(allocator, &.{ root, "link.zig" });
    defer allocator.free(link_file);

    try std.Io.Dir.symLinkAbsolute(io, outside_file, link_file, .{});

    var ws = try Workspace.init(allocator, io, root, null);
    defer ws.deinit();
    try std.testing.expectError(WorkspaceError.PathOutsideWorkspace, ws.resolve("link.zig"));
}

test "workspace rejects default cache symlink outside root" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "root");
    try tmp.dir.createDirPath(io, "outside-cache");

    const rel_base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..] });
    defer allocator.free(rel_base);
    const base_z = try std.Io.Dir.cwd().realPathFileAlloc(io, rel_base, allocator);
    defer allocator.free(base_z);
    const base = base_z[0..];
    const root = try std.fs.path.join(allocator, &.{ base, "root" });
    defer allocator.free(root);
    const outside_cache = try std.fs.path.join(allocator, &.{ base, "outside-cache" });
    defer allocator.free(outside_cache);
    const cache_link = try std.fs.path.join(allocator, &.{ root, ".zigars-cache" });
    defer allocator.free(cache_link);

    try std.Io.Dir.symLinkAbsolute(io, outside_cache, cache_link, .{ .is_directory = true });

    try std.testing.expectError(WorkspaceError.PathOutsideWorkspace, Workspace.init(allocator, io, root, null));
}

test "workspace rejects output through symlinked parent" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "root");
    try tmp.dir.createDirPath(io, "outside");

    const rel_base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..] });
    defer allocator.free(rel_base);
    const base_z = try std.Io.Dir.cwd().realPathFileAlloc(io, rel_base, allocator);
    defer allocator.free(base_z);
    const base = base_z[0..];
    const root = try std.fs.path.join(allocator, &.{ base, "root" });
    defer allocator.free(root);
    const outside_dir = try std.fs.path.join(allocator, &.{ base, "outside" });
    defer allocator.free(outside_dir);
    const link_dir = try std.fs.path.join(allocator, &.{ root, "outlink" });
    defer allocator.free(link_dir);

    try std.Io.Dir.symLinkAbsolute(io, outside_dir, link_dir, .{ .is_directory = true });

    var ws = try Workspace.init(allocator, io, root, null);
    defer ws.deinit();
    try std.testing.expectError(WorkspaceError.PathOutsideWorkspace, ws.resolveOutput("outlink/generated.zig"));
}

test "workspace rejects output below missing directory under symlinked parent" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "root");
    try tmp.dir.createDirPath(io, "outside");

    const rel_base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..] });
    defer allocator.free(rel_base);
    const base_z = try std.Io.Dir.cwd().realPathFileAlloc(io, rel_base, allocator);
    defer allocator.free(base_z);
    const base = base_z[0..];
    const root = try std.fs.path.join(allocator, &.{ base, "root" });
    defer allocator.free(root);
    const outside_dir = try std.fs.path.join(allocator, &.{ base, "outside" });
    defer allocator.free(outside_dir);
    const link_dir = try std.fs.path.join(allocator, &.{ root, "outlink" });
    defer allocator.free(link_dir);

    try std.Io.Dir.symLinkAbsolute(io, outside_dir, link_dir, .{ .is_directory = true });

    var ws = try Workspace.init(allocator, io, root, null);
    defer ws.deinit();
    try std.testing.expectError(WorkspaceError.PathOutsideWorkspace, ws.resolveOutput("outlink/new/generated.zig"));
}

test "workspace rejects existing output symlink outside root" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "root");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/generated.zig", .data = "pub const escaped = true;\n" });

    const rel_base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..] });
    defer allocator.free(rel_base);
    const base_z = try std.Io.Dir.cwd().realPathFileAlloc(io, rel_base, allocator);
    defer allocator.free(base_z);
    const base = base_z[0..];
    const root = try std.fs.path.join(allocator, &.{ base, "root" });
    defer allocator.free(root);
    const outside_file = try std.fs.path.join(allocator, &.{ base, "outside", "generated.zig" });
    defer allocator.free(outside_file);
    const link_file = try std.fs.path.join(allocator, &.{ root, "generated.zig" });
    defer allocator.free(link_file);

    try std.Io.Dir.symLinkAbsolute(io, outside_file, link_file, .{});

    var ws = try Workspace.init(allocator, io, root, null);
    defer ws.deinit();
    try std.testing.expectError(WorkspaceError.PathOutsideWorkspace, ws.resolveOutput("generated.zig"));
}

test "workspace allows output below symlinked parent inside root" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "root/real");

    const rel_base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..] });
    defer allocator.free(rel_base);
    const base_z = try std.Io.Dir.cwd().realPathFileAlloc(io, rel_base, allocator);
    defer allocator.free(base_z);
    const base = base_z[0..];
    const root = try std.fs.path.join(allocator, &.{ base, "root" });
    defer allocator.free(root);
    const real_dir = try std.fs.path.join(allocator, &.{ root, "real" });
    defer allocator.free(real_dir);
    const link_dir = try std.fs.path.join(allocator, &.{ root, "link" });
    defer allocator.free(link_dir);

    try std.Io.Dir.symLinkAbsolute(io, real_dir, link_dir, .{ .is_directory = true });

    var ws = try Workspace.init(allocator, io, root, null);
    defer ws.deinit();
    const output = try ws.resolveOutput("link/new/generated.zig");
    defer allocator.free(output);
    const expected = try std.fs.path.join(allocator, &.{ real_dir, "new", "generated.zig" });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, output);
}

test "workspace readFileAlloc follows an inside symlink but rejects an outside one" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "root/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/src/main.zig", .data = "pub const internal = true;\n" });
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/evil.zig", .data = "pub const escaped = true;\n" });

    const rel_base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..] });
    defer allocator.free(rel_base);
    const base_z = try std.Io.Dir.cwd().realPathFileAlloc(io, rel_base, allocator);
    defer allocator.free(base_z);
    const base = base_z[0..];
    const root = try std.fs.path.join(allocator, &.{ base, "root" });
    defer allocator.free(root);
    const inside_target = try std.fs.path.join(allocator, &.{ root, "src", "main.zig" });
    defer allocator.free(inside_target);
    const outside_target = try std.fs.path.join(allocator, &.{ base, "outside", "evil.zig" });
    defer allocator.free(outside_target);
    const inside_link = try std.fs.path.join(allocator, &.{ root, "inside-link.zig" });
    defer allocator.free(inside_link);
    const outside_link = try std.fs.path.join(allocator, &.{ root, "outside-link.zig" });
    defer allocator.free(outside_link);

    try std.Io.Dir.symLinkAbsolute(io, inside_target, inside_link, .{});
    try std.Io.Dir.symLinkAbsolute(io, outside_target, outside_link, .{});

    var ws = try Workspace.init(allocator, io, root, null);
    defer ws.deinit();

    // Currently-correct behavior preserved: a symlink resolving inside the root
    // is read through to its canonical target.
    const inside_bytes = try ws.readFileAlloc(io, "inside-link.zig", 4096);
    defer allocator.free(inside_bytes);
    try std.testing.expectEqualStrings("pub const internal = true;\n", inside_bytes);

    // An outside-pointing symlink must never yield the outside file's contents.
    try std.testing.expectError(WorkspaceError.PathOutsideWorkspace, ws.readFileAlloc(io, "outside-link.zig", 4096));
}

test "workspace writeFile does not clobber through an outside symlink" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "root");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/secret.txt", .data = "original\n" });

    const rel_base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..] });
    defer allocator.free(rel_base);
    const base_z = try std.Io.Dir.cwd().realPathFileAlloc(io, rel_base, allocator);
    defer allocator.free(base_z);
    const base = base_z[0..];
    const root = try std.fs.path.join(allocator, &.{ base, "root" });
    defer allocator.free(root);
    const outside_target = try std.fs.path.join(allocator, &.{ base, "outside", "secret.txt" });
    defer allocator.free(outside_target);
    const link_file = try std.fs.path.join(allocator, &.{ root, "report.txt" });
    defer allocator.free(link_file);

    // A pre-existing final-component symlink inside the root that points out.
    try std.Io.Dir.symLinkAbsolute(io, outside_target, link_file, .{});

    var ws = try Workspace.init(allocator, io, root, null);
    defer ws.deinit();

    // The resolved output canonicalizes the symlink and rejects it; the write
    // must not reach the outside file.
    try std.testing.expectError(WorkspaceError.PathOutsideWorkspace, ws.writeFile(io, "report.txt", "overwritten\n"));

    // The outside file is untouched.
    const after = try std.Io.Dir.cwd().readFileAlloc(io, outside_target, allocator, .limited(4096));
    defer allocator.free(after);
    try std.testing.expectEqualStrings("original\n", after);
}

test "workspace allows existing output symlink inside root" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "root/real");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/real/generated.zig", .data = "pub const internal = true;\n" });

    const rel_base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..] });
    defer allocator.free(rel_base);
    const base_z = try std.Io.Dir.cwd().realPathFileAlloc(io, rel_base, allocator);
    defer allocator.free(base_z);
    const base = base_z[0..];
    const root = try std.fs.path.join(allocator, &.{ base, "root" });
    defer allocator.free(root);
    const target_file = try std.fs.path.join(allocator, &.{ root, "real", "generated.zig" });
    defer allocator.free(target_file);
    const link_file = try std.fs.path.join(allocator, &.{ root, "generated.zig" });
    defer allocator.free(link_file);

    try std.Io.Dir.symLinkAbsolute(io, target_file, link_file, .{});

    var ws = try Workspace.init(allocator, io, root, null);
    defer ws.deinit();
    const output = try ws.resolveOutput("generated.zig");
    defer allocator.free(output);
    try std.testing.expectEqualStrings(target_file, output);
}

test "workspace allows output below missing directory under real parent" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "root/safe");

    const rel_base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..] });
    defer allocator.free(rel_base);
    const base_z = try std.Io.Dir.cwd().realPathFileAlloc(io, rel_base, allocator);
    defer allocator.free(base_z);
    const root = try std.fs.path.join(allocator, &.{ base_z[0..], "root" });
    defer allocator.free(root);

    var ws = try Workspace.init(allocator, io, root, null);
    defer ws.deinit();
    const output = try ws.resolveOutput("safe/new/generated.zig");
    defer allocator.free(output);
    try std.testing.expect(isInside(ws.root, output));
}

test "workspace artifact writes never overwrite or create protected source" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "root/src");
    try tmp.dir.createDirPath(io, "root/.zigars-cache");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/src/main.zig", .data = "pub fn main() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "root/build.zig.zon", .data = ".{}\n" });

    const rel_base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..] });
    defer allocator.free(rel_base);
    const base = try std.Io.Dir.cwd().realPathFileAlloc(io, rel_base, allocator);
    defer allocator.free(base);
    const root = try std.fs.path.join(allocator, &.{ base, "root" });
    defer allocator.free(root);
    // A cache symlink that points back at a source file.
    const link = try std.fs.path.join(allocator, &.{ root, ".zigars-cache", "link.svg" });
    defer allocator.free(link);
    const main_abs = try std.fs.path.join(allocator, &.{ root, "src", "main.zig" });
    defer allocator.free(main_abs);
    try std.Io.Dir.symLinkAbsolute(io, main_abs, link, .{});

    var ws = try Workspace.init(allocator, io, root, null);
    defer ws.deinit();

    const svg = "<svg/>";
    try std.testing.expectError(WorkspaceError.ProtectedSourcePath, ws.writeArtifactFile(io, "src/main.zig", svg));
    try std.testing.expectError(WorkspaceError.ProtectedSourcePath, ws.writeArtifactFile(io, "build.zig.zon", svg));
    try std.testing.expectError(WorkspaceError.ProtectedSourcePath, ws.writeArtifactFile(io, "src/new.zig", svg));
    try std.testing.expectError(WorkspaceError.ProtectedSourcePath, ws.writeArtifactFile(io, ".zigars-cache/../src/main.zig", svg));
    try std.testing.expectError(WorkspaceError.ProtectedSourcePath, ws.writeArtifactFile(io, ".zigars-cache/link.svg", svg));
    try std.testing.expectError(WorkspaceError.ProtectedSourcePath, ws.writeArtifactFile(io, ".git/hooks/pre-commit", svg));
    try std.testing.expectError(WorkspaceError.ProtectedSourcePath, ws.resolveArtifactOutput("src/main.zig"));

    const unchanged = try ws.readFileAlloc(io, "src/main.zig", 4096);
    defer allocator.free(unchanged);
    try std.testing.expectEqualStrings("pub fn main() void {}\n", unchanged);
    var missing_buf: [16]u8 = undefined;
    try std.testing.expectError(error.FileNotFound, tmp.dir.readFile(io, "root/src/new.zig", &missing_buf));

    // Generated output, including zigars's own .zig probes under the cache,
    // is still written.
    try ws.writeArtifactFile(io, ".zigars-cache/profile/flame.svg", svg);
    try ws.writeArtifactFile(io, ".zigars-cache/abi-layout/probe.zig", "const x = 1;\n");
    try ws.writeArtifactFile(io, "reports/flame.svg", svg);

    // Apply-gated source mutations keep using writeFile.
    try ws.writeFile(io, "src/main.zig", "pub fn main() void { _ = 1; }\n");
}

/// Creates `<tmp>/root` and `<tmp>/outside` and returns their canonical paths.
fn sandboxFixture(allocator: std.mem.Allocator, io: std.Io, tmp: *std.testing.TmpDir) !struct { base: []u8, root: []u8, outside: []u8 } {
    try tmp.dir.createDirPath(io, "root");
    try tmp.dir.createDirPath(io, "outside");
    const rel_base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..] });
    defer allocator.free(rel_base);
    const base_z = try std.Io.Dir.cwd().realPathFileAlloc(io, rel_base, allocator);
    defer allocator.free(base_z);
    const base = try allocator.dupe(u8, base_z);
    errdefer allocator.free(base);
    const root = try std.fs.path.join(allocator, &.{ base, "root" });
    errdefer allocator.free(root);
    const outside = try std.fs.path.join(allocator, &.{ base, "outside" });
    return .{ .base = base, .root = root, .outside = outside };
}

test "workspace contained reads reject a final component swapped to an outside symlink" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx = try sandboxFixture(allocator, io, &tmp);
    defer allocator.free(fx.base);
    defer allocator.free(fx.root);
    defer allocator.free(fx.outside);
    try tmp.dir.writeFile(io, .{ .sub_path = "root/notes.txt", .data = "inside\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/secret.txt", .data = "secret\n" });

    var ws = try Workspace.init(allocator, io, fx.root, null);
    defer ws.deinit();

    const resolved = try ws.resolve("notes.txt");
    defer allocator.free(resolved);
    const inside = try ws.readResolvedAlloc(io, allocator, resolved, 1024);
    defer allocator.free(inside);
    try std.testing.expectEqualStrings("inside\n", inside);

    // Swap the checked file for a symlink to an outside secret.
    const secret = try std.fs.path.join(allocator, &.{ fx.outside, "secret.txt" });
    defer allocator.free(secret);
    try std.Io.Dir.cwd().deleteFile(io, resolved);
    try std.Io.Dir.symLinkAbsolute(io, secret, resolved, .{});

    try std.testing.expectError(error.SymLinkLoop, ws.readResolvedAlloc(io, allocator, resolved, 1024));
    try std.testing.expectError(error.SymLinkLoop, ws.openResolvedFile(io, resolved));
    // Deleting the swapped name removes the link, never the outside target.
    try ws.deleteResolvedFile(io, resolved);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("secret\n", try tmp.dir.readFile(io, "outside/secret.txt", &buf));
}

test "workspace contained opens reject an intermediate directory swapped to an outside symlink" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx = try sandboxFixture(allocator, io, &tmp);
    defer allocator.free(fx.base);
    defer allocator.free(fx.root);
    defer allocator.free(fx.outside);
    try tmp.dir.createDirPath(io, "root/a/b");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/a/b/file.txt", .data = "inside\n" });
    try tmp.dir.createDirPath(io, "outside/a/b");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/a/b/file.txt", .data = "outside\n" });

    var ws = try Workspace.init(allocator, io, fx.root, null);
    defer ws.deinit();

    const resolved = try ws.resolve("a/b/file.txt");
    defer allocator.free(resolved);
    const resolved_dir = try ws.resolve("a/b");
    defer allocator.free(resolved_dir);

    // Swap `a` (an intermediate component) for a symlink to an outside tree
    // with the same shape; the string path still looks contained.
    try tmp.dir.deleteTree(io, "root/a");
    const outside_a = try std.fs.path.join(allocator, &.{ fx.outside, "a" });
    defer allocator.free(outside_a);
    const root_a = try std.fs.path.join(allocator, &.{ fx.root, "a" });
    defer allocator.free(root_a);
    try std.Io.Dir.symLinkAbsolute(io, outside_a, root_a, .{ .is_directory = true });

    try std.testing.expectError(WorkspaceError.PathOutsideWorkspace, ws.readResolvedAlloc(io, allocator, resolved, 1024));
    try std.testing.expectError(WorkspaceError.PathOutsideWorkspace, ws.deleteResolvedFile(io, resolved));
    // `a/b` opens through the swapped `a` as the final component of its
    // parent, which the no-follow open refuses (NotDir on Linux, SymLinkLoop
    // elsewhere); either way nothing outside is opened.
    if (ws.openResolvedDir(io, resolved_dir, true)) |dir| {
        var opened = dir;
        opened.close(io);
        return error.TestExpectedError;
    } else |err| switch (err) {
        error.NotDir, error.SymLinkLoop, error.PathOutsideWorkspace => {},
        else => return err,
    }
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("outside\n", try tmp.dir.readFile(io, "outside/a/b/file.txt", &buf));

    // The root itself still opens as a directory.
    var root_dir = try ws.openResolvedDir(io, ws.root, true);
    root_dir.close(io);
}

test "workspace Windows path rules reject alternate data streams and device names below the root" {
    // The rule is enforced only on Windows; the checker itself is portable.
    try checkWindowsBelowRootOk("/ws", "/ws/src/main.zig");
    try checkWindowsBelowRootOk("/ws", "/ws");
    try checkWindowsBelowRootOk("/ws", "/ws/console/main.zig");
    try std.testing.expectError(WorkspaceError.UnsafeWindowsPath, workspace_mod.checkWindowsBelowRoot("/ws", "/ws/src/main.zig:hidden"));
    try std.testing.expectError(WorkspaceError.UnsafeWindowsPath, workspace_mod.checkWindowsBelowRoot("/ws", "/ws/src/main.zig::$DATA"));
    try std.testing.expectError(WorkspaceError.UnsafeWindowsPath, workspace_mod.checkWindowsBelowRoot("/ws", "/ws/NUL"));
    try std.testing.expectError(WorkspaceError.UnsafeWindowsPath, workspace_mod.checkWindowsBelowRoot("/ws", "/ws/logs/com1.txt"));
    try std.testing.expectError(WorkspaceError.UnsafeWindowsPath, workspace_mod.checkWindowsBelowRoot("C:\\ws", "C:\\ws\\src\\Aux.zig"));
}

/// Asserts that `checkWindowsBelowRoot` accepts `resolved`.
fn checkWindowsBelowRootOk(root: []const u8, resolved: []const u8) !void {
    try workspace_mod.checkWindowsBelowRoot(root, resolved);
}

test "workspace containment is exact on POSIX and case-insensitive on Windows" {
    if (builtin.os.tag == .windows) {
        try std.testing.expect(isInside("C:\\Work\\Proj", "c:\\work\\proj\\src"));
    } else {
        try std.testing.expect(isInside("/ws", "/ws/src"));
        try std.testing.expect(!isInside("/ws", "/WS/src"));
        try std.testing.expect(!isInside("/ws", "/wsx/src"));
    }
}

test "canonicalRoot matches the root Workspace.init serves" {
    var ws = try Workspace.init(std.testing.allocator, std.testing.io, ".", null);
    defer ws.deinit();
    const root = try workspace_mod.canonicalRoot(std.testing.allocator, std.testing.io, ".");
    defer std.testing.allocator.free(root);
    try std.testing.expectEqualStrings(ws.root, root);
    try std.testing.expectError(error.FileNotFound, workspace_mod.canonicalRoot(std.testing.allocator, std.testing.io, "definitely-missing-zigars-root"));
}

test "broadScope flags the home directory, its ancestors, and filesystem roots" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "users/me/proj");
    const base = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(base);
    const users = try std.fs.path.join(allocator, &.{ base, "users" });
    defer allocator.free(users);
    const home = try std.fs.path.join(allocator, &.{ users, "me" });
    defer allocator.free(home);
    const project = try std.fs.path.join(allocator, &.{ home, "proj" });
    defer allocator.free(project);

    try std.testing.expectEqual(@as(?BroadWorkspace, .home_directory), try workspace_mod.broadScope(allocator, io, home, home));
    try std.testing.expectEqual(@as(?BroadWorkspace, .contains_home_directory), try workspace_mod.broadScope(allocator, io, users, home));
    try std.testing.expectEqual(@as(?BroadWorkspace, null), try workspace_mod.broadScope(allocator, io, project, home));
    try std.testing.expectEqual(@as(?BroadWorkspace, .filesystem_root), try workspace_mod.broadScope(allocator, io, "/", home));
    // Unknown, empty, or relative home values skip the home checks.
    try std.testing.expectEqual(@as(?BroadWorkspace, null), try workspace_mod.broadScope(allocator, io, home, null));
    try std.testing.expectEqual(@as(?BroadWorkspace, null), try workspace_mod.broadScope(allocator, io, home, ""));
    try std.testing.expectEqual(@as(?BroadWorkspace, null), try workspace_mod.broadScope(allocator, io, home, "users/me"));
    // A trailing separator or `..` in HOME still names the same directory.
    const home_slash = try std.fmt.allocPrint(allocator, "{s}/proj/../", .{home});
    defer allocator.free(home_slash);
    try std.testing.expectEqual(@as(?BroadWorkspace, .home_directory), try workspace_mod.broadScope(allocator, io, home, home_slash));
}

test "broadScope canonicalizes a symlinked home directory" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real/me");
    const base = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(base);
    const real_home = try std.fs.path.join(allocator, &.{ base, "real", "me" });
    defer allocator.free(real_home);
    const link_home = try std.fs.path.join(allocator, &.{ base, "home-link" });
    defer allocator.free(link_home);
    try std.Io.Dir.symLinkAbsolute(io, real_home, link_home, .{ .is_directory = true });

    // HOME points at the symlink; the workspace root is the canonical target.
    try std.testing.expectEqual(@as(?BroadWorkspace, .home_directory), try workspace_mod.broadScope(allocator, io, real_home, link_home));
    // A home directory that does not exist still compares lexically.
    const missing_home = try std.fs.path.join(allocator, &.{ base, "real", "ghost" });
    defer allocator.free(missing_home);
    const real_parent = try std.fs.path.join(allocator, &.{ base, "real" });
    defer allocator.free(real_parent);
    try std.testing.expectEqual(@as(?BroadWorkspace, .contains_home_directory), try workspace_mod.broadScope(allocator, io, real_parent, missing_home));
}
