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
    // Win32 strips a trailing dot or space, so `src\new.zig.` would reach a
    // backend as a name without a source extension and be created as
    // `src\new.zig`. The root's own spelling is not checked.
    try std.testing.expectError(WorkspaceError.UnsafeWindowsPath, workspace_mod.checkWindowsBelowRoot("C:\\ws", "C:\\ws\\src\\new.zig."));
    try std.testing.expectError(WorkspaceError.UnsafeWindowsPath, workspace_mod.checkWindowsBelowRoot("C:\\ws", "C:\\ws\\src \\new.zig"));
    try std.testing.expectError(WorkspaceError.UnsafeWindowsPath, workspace_mod.checkWindowsBelowRoot("/ws", "/ws/src/new.zig "));
    try checkWindowsBelowRootOk("C:\\ws.", "C:\\ws.\\src\\new.zig");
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

test "workspace refuses a dangling symlink as an output, an input, or a parent" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx = try sandboxFixture(allocator, io, &tmp);
    defer allocator.free(fx.base);
    defer allocator.free(fx.root);
    defer allocator.free(fx.outside);
    try tmp.dir.createDirPath(io, "root/src");

    // Links whose targets do not exist. A writer handed any of these names
    // would create the target: outside the workspace, or as protected source.
    const links = [_]struct { name: []const u8, target: []const u8 }{
        .{ .name = "root/out.svg", .target = "../outside/created.svg" },
        .{ .name = "root/trace.svg", .target = "src/planted.zig" },
        .{ .name = "root/linkdir", .target = "../outside/newdir" },
        .{ .name = "root/loop-a", .target = "loop-b" },
        .{ .name = "root/loop-b", .target = "loop-a" },
    };
    for (links) |link| try tmp.dir.symLink(io, link.target, link.name, .{});
    const absolute_target = try std.fs.path.join(allocator, &.{ fx.outside, "absolute.svg" });
    defer allocator.free(absolute_target);
    const absolute_link = try std.fs.path.join(allocator, &.{ fx.root, "abs.svg" });
    defer allocator.free(absolute_link);
    try std.Io.Dir.symLinkAbsolute(io, absolute_target, absolute_link, .{});

    var ws = try Workspace.init(allocator, io, fx.root, null);
    defer ws.deinit();

    for ([_][]const u8{
        "out.svg",
        "trace.svg",
        "abs.svg",
        "loop-a",
        // A dangling link in the middle of the path, one and two levels up.
        "linkdir/out.svg",
        "linkdir/deeper/out.svg",
        "./src/../out.svg",
    }) |path| {
        try std.testing.expectError(WorkspaceError.PathOutsideWorkspace, ws.resolveOutput(path));
        try std.testing.expectError(WorkspaceError.PathOutsideWorkspace, ws.resolveArtifactOutput(path));
        try std.testing.expectError(WorkspaceError.PathOutsideWorkspace, ws.resolve(path));
        try std.testing.expectError(WorkspaceError.PathOutsideWorkspace, ws.writeFile(io, path, "written through a link\n"));
        try std.testing.expectError(WorkspaceError.PathOutsideWorkspace, ws.writeArtifactFile(io, path, "written through a link\n"));
        try std.testing.expectError(WorkspaceError.PathOutsideWorkspace, ws.readFileAlloc(io, path, 1024));
    }
    try std.testing.expectError(WorkspaceError.PathOutsideWorkspace, ws.resolveOutput(absolute_link));

    // Nothing was created at any link target.
    var outside_dir = try tmp.dir.openDir(io, "outside", .{ .iterate = true });
    defer outside_dir.close(io);
    var outside_entries = outside_dir.iterate();
    try std.testing.expect(try outside_entries.next(io) == null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "root/src/planted.zig", .{}));

    // A name with nothing at it is still an output, at any depth.
    const fresh = try ws.resolveOutput("reports/2026/out.svg");
    defer allocator.free(fresh);
    const expected_fresh = try std.fs.path.join(allocator, &.{ fx.root, "reports", "2026", "out.svg" });
    defer allocator.free(expected_fresh);
    try std.testing.expectEqualStrings(expected_fresh, fresh);
}

test "workspace refuses over-long paths and walks deep ones without recursion" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx = try sandboxFixture(allocator, io, &tmp);
    defer allocator.free(fx.base);
    defer allocator.free(fx.root);
    defer allocator.free(fx.outside);

    var ws = try Workspace.init(allocator, io, fx.root, null);
    defer ws.deinit();

    // 50,000 components that do not exist. Resolving this used to recurse
    // once per component and overflow the stack; 400,000 did so in release
    // builds.
    for ([_]usize{ 50_000, 400_000 }) |components| {
        var deep: std.ArrayList(u8) = .empty;
        defer deep.deinit(allocator);
        for (0..components) |_| try deep.appendSlice(allocator, "a/");
        try deep.appendSlice(allocator, "x.zig");
        try std.testing.expectError(WorkspaceError.PathTooLong, ws.resolveOutput(deep.items));
        try std.testing.expectError(WorkspaceError.PathTooLong, ws.resolve(deep.items));
        try std.testing.expectError(WorkspaceError.PathTooLong, ws.resolveEntry(deep.items));
        try std.testing.expectError(WorkspaceError.PathTooLong, ws.writeFile(io, deep.items, "x"));
    }

    // The cap is on bytes, before and after the path is joined to the root.
    // An over-long path has its own error, not PathOutsideWorkspace: it may
    // well be inside the workspace.
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(allocator);
    try long.appendNTimes(allocator, 'a', workspace_mod.max_path_bytes);
    try std.testing.expectError(WorkspaceError.PathTooLong, ws.resolveOutput(long.items));
    try std.testing.expectError(WorkspaceError.PathTooLong, ws.resolveArtifactOutput(long.items));
    long.shrinkRetainingCapacity(workspace_mod.max_path_bytes - 1);
    try std.testing.expectError(WorkspaceError.PathTooLong, ws.resolveOutput(long.items));
    try std.testing.expectError(WorkspaceError.PathTooLong, ws.resolve(long.items));
    try std.testing.expectError(WorkspaceError.PathTooLong, ws.resolveEntry(long.items));

    // As deep as the cap allows still resolves: every missing component is
    // walked, in a loop.
    var near: std.ArrayList(u8) = .empty;
    defer near.deinit(allocator);
    while (fx.root.len + near.items.len + "a/x.zig".len + 2 < workspace_mod.max_path_bytes) try near.appendSlice(allocator, "a/");
    try near.appendSlice(allocator, "x.zig");
    try std.testing.expect(near.items.len > 3000);
    const resolved = try ws.resolveOutput(near.items);
    defer allocator.free(resolved);
    try std.testing.expect(isInside(fx.root, resolved));
    try std.testing.expect(std.mem.endsWith(u8, resolved, "/a/a/x.zig"));

    // A single component no file system can hold is a missing name, not a crash.
    var wide: std.ArrayList(u8) = .empty;
    defer wide.deinit(allocator);
    try wide.appendNTimes(allocator, 'b', 300);
    try wide.appendSlice(allocator, ".zig");
    const wide_resolved = try ws.resolveOutput(wide.items);
    defer allocator.free(wide_resolved);
    try std.testing.expect(isInside(fx.root, wide_resolved));
    if (ws.readFileAlloc(io, wide.items, 1024)) |bytes| {
        allocator.free(bytes);
        return error.TestExpectedError;
    } else |_| {}
}

test "workspace reads refuse a FIFO and a directory without blocking" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx = try sandboxFixture(allocator, io, &tmp);
    defer allocator.free(fx.base);
    defer allocator.free(fx.root);
    defer allocator.free(fx.outside);
    try tmp.dir.createDirPath(io, "root/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/src/main.zig", .data = "pub fn main() void {}\n" });
    // A FIFO with no writer: a blocking open of it never returns.
    const linux = std.os.linux;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknodat(tmp.dir.handle, "root/src/pipe.zig", linux.S.IFIFO | 0o644, 0)));

    var ws = try Workspace.init(allocator, io, fx.root, null);
    defer ws.deinit();

    const pipe = try ws.resolve("src/pipe.zig");
    defer allocator.free(pipe);
    try std.testing.expectError(error.NotRegularFile, ws.openResolvedFile(io, pipe));
    try std.testing.expectError(error.NotRegularFile, ws.readResolvedAlloc(io, allocator, pipe, 1024));
    try std.testing.expectError(error.NotRegularFile, ws.readFileAlloc(io, "src/pipe.zig", 1024));
    try std.testing.expectError(error.IsDir, ws.readFileAlloc(io, "src", 1024));

    // Regular files read as before.
    const source = try ws.readFileAlloc(io, "src/main.zig", 1024);
    defer allocator.free(source);
    try std.testing.expectEqualStrings("pub fn main() void {}\n", source);
}

test "workspace directory creation does not follow a symlink swapped in after resolve" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx = try sandboxFixture(allocator, io, &tmp);
    defer allocator.free(fx.base);
    defer allocator.free(fx.root);
    defer allocator.free(fx.outside);

    var ws = try Workspace.init(allocator, io, fx.root, null);
    defer ws.deinit();

    // Time of check: nothing exists below `gen`, so the path resolves.
    const resolved = try ws.resolveOutput("gen/sub/deep");
    defer allocator.free(resolved);

    // Time of use: `gen` has become a link to a directory outside the root.
    // Creating the path by its string would make `outside/sub/deep`.
    const link = try std.fs.path.join(allocator, &.{ fx.root, "gen" });
    defer allocator.free(link);
    try std.Io.Dir.symLinkAbsolute(io, fx.outside, link, .{ .is_directory = true });
    if (ws.ensureResolvedDir(io, resolved)) |_| {
        return error.TestExpectedError;
    } else |err| switch (err) {
        error.NotDir, error.SymLinkLoop, error.PathOutsideWorkspace => {},
        else => return err,
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "outside/sub", .{}));

    // Without the link the same call creates every missing directory.
    try tmp.dir.deleteFile(io, "root/gen");
    try ws.ensureResolvedDir(io, resolved);
    try ws.ensureResolvedDir(io, resolved);
    try std.testing.expectEqual(std.Io.File.Kind.directory, (try tmp.dir.statFile(io, "root/gen/sub/deep", .{})).kind);
    try ws.ensureResolvedDir(io, ws.root);
    try std.testing.expectError(WorkspaceError.PathOutsideWorkspace, ws.ensureResolvedDir(io, fx.outside));
}

test "workspace writes report whether an existing entry was replaced" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx = try sandboxFixture(allocator, io, &tmp);
    defer allocator.free(fx.base);
    defer allocator.free(fx.root);
    defer allocator.free(fx.outside);

    var ws = try Workspace.init(allocator, io, fx.root, null);
    defer ws.deinit();

    try std.testing.expect(!(try ws.writeFileOutcome(io, "out/report.txt", "one\n")).replaced_existing);
    try std.testing.expect((try ws.writeFileOutcome(io, "out/report.txt", "two\n")).replaced_existing);
    try std.testing.expect(!(try ws.writeArtifactFileOutcome(io, "out/other.txt", "one\n")).replaced_existing);
    try std.testing.expect((try ws.writeArtifactFileOutcome(io, "out/other.txt", "two\n")).replaced_existing);
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("two\n", try tmp.dir.readFile(io, "root/out/report.txt", &buf));
}

test "workspace entries name a symlink itself and artifact entries are written over it, not through it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx = try sandboxFixture(allocator, io, &tmp);
    defer allocator.free(fx.base);
    defer allocator.free(fx.root);
    defer allocator.free(fx.outside);
    const source = "pub fn main() void {}\n";
    try tmp.dir.createDirPath(io, "root/src");
    try tmp.dir.createDirPath(io, "root/.zigars-cache/artifacts");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/src/main.zig", .data = source });
    // A planted registry: a link from a name zigars rewrites to source.
    try tmp.dir.symLink(io, "../../src/main.zig", "root/.zigars-cache/artifacts/registry.jsonl", .{});
    try tmp.dir.symLink(io, "src", "root/srclink", .{ .is_directory = true });
    try tmp.dir.symLink(io, "../outside", "root/out", .{ .is_directory = true });

    var ws = try Workspace.init(allocator, io, fx.root, null);
    defer ws.deinit();

    const registry = ".zigars-cache/artifacts/registry.jsonl";
    const expected_entry = try std.fs.path.join(allocator, &.{ fx.root, ".zigars-cache", "artifacts", "registry.jsonl" });
    defer allocator.free(expected_entry);
    const entry = try ws.resolveArtifactEntry(registry);
    defer allocator.free(entry);
    try std.testing.expectEqualStrings(expected_entry, entry);
    // `resolve` follows the link to the source file it names.
    const followed = try ws.resolve(registry);
    defer allocator.free(followed);
    try std.testing.expect(std.mem.endsWith(u8, followed, "/src/main.zig"));

    // Reads refuse the link; the write replaces it and leaves the source alone.
    try std.testing.expectError(error.SymLinkLoop, ws.readResolvedAlloc(io, allocator, entry, 1024));
    try std.testing.expect((try ws.writeResolvedArtifact(io, entry, "{}\n")).replaced_existing);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(source, try tmp.dir.readFile(io, "root/src/main.zig", &buf));
    try std.testing.expectEqualStrings("{}\n", try tmp.dir.readFile(io, "root/" ++ registry, &buf));
    try std.testing.expectEqual(std.Io.File.Kind.file, (try tmp.dir.statFile(io, "root/" ++ registry, .{ .follow_symlinks = false })).kind);

    // The directory holding the entry is canonicalized: an in-workspace link
    // is followed and the result held to the artifact policy, an outside one
    // is refused.
    const via_link = try ws.resolveEntry("srclink/notes.txt");
    defer allocator.free(via_link);
    try std.testing.expect(std.mem.endsWith(u8, via_link, "/src/notes.txt"));
    try std.testing.expectError(WorkspaceError.ProtectedSourcePath, ws.resolveArtifactEntry("srclink/new.zig"));
    try std.testing.expectError(WorkspaceError.ProtectedSourcePath, ws.resolveArtifactEntry("src/main.zig"));
    try std.testing.expectError(WorkspaceError.ProtectedSourcePath, ws.resolveArtifactEntry(".git/config"));
    try std.testing.expectError(WorkspaceError.PathOutsideWorkspace, ws.resolveEntry("out/report.txt"));
    try std.testing.expectError(WorkspaceError.PathOutsideWorkspace, ws.resolveEntry("../outside/report.txt"));
    try std.testing.expectError(WorkspaceError.PathOutsideWorkspace, ws.resolveEntry("."));
    try std.testing.expectError(WorkspaceError.EmptyPath, ws.resolveEntry(""));
    try std.testing.expectError(WorkspaceError.ProtectedSourcePath, ws.writeResolvedArtifact(io, followed, "x"));
    const outside_file = try std.fs.path.join(allocator, &.{ fx.outside, "report.txt" });
    defer allocator.free(outside_file);
    try std.testing.expectError(WorkspaceError.PathOutsideWorkspace, ws.writeResolvedArtifact(io, outside_file, "x"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "outside/report.txt", .{}));
}

test "workspace opens a resolved parent from the root handle without following a swapped-in symlink" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx = try sandboxFixture(allocator, io, &tmp);
    defer allocator.free(fx.base);
    defer allocator.free(fx.root);
    defer allocator.free(fx.outside);

    var ws = try Workspace.init(allocator, io, fx.root, null);
    defer ws.deinit();

    const resolved = try ws.resolveOutput("logs/zigars/audit.jsonl");
    defer allocator.free(resolved);
    // After resolution `logs` becomes a link to a directory outside.
    try tmp.dir.symLink(io, "../outside", "root/logs", .{ .is_directory = true });
    if (ws.openResolvedParent(io, resolved)) |parent| {
        parent.dir.close(io);
        return error.TestExpectedError;
    } else |err| switch (err) {
        error.NotDir, error.SymLinkLoop, error.PathOutsideWorkspace => {},
        else => return err,
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "outside/zigars", .{}));

    // Without the link the parents are created and the name is returned.
    try tmp.dir.deleteFile(io, "root/logs");
    const parent = try ws.openResolvedParent(io, resolved);
    defer parent.dir.close(io);
    try std.testing.expectEqualStrings("audit.jsonl", parent.name);
    try parent.dir.writeFile(io, .{ .sub_path = parent.name, .data = "{}\n" });
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("{}\n", try tmp.dir.readFile(io, "root/logs/zigars/audit.jsonl", &buf));
}

test "workspace refuses a path with a NUL byte and never hands one to a system call" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx = try sandboxFixture(allocator, io, &tmp);
    defer allocator.free(fx.base);
    defer allocator.free(fx.root);
    defer allocator.free(fx.outside);
    try tmp.dir.createDirPath(io, "root/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/src/main.zig", .data = "pub fn main() void {}\n" });

    var ws = try Workspace.init(allocator, io, fx.root, null);
    defer ws.deinit();

    // exec and every system call read a path up to its first NUL, so a
    // backend given this output would write src/main.zig, while the artifact
    // policy saw the `.svg` extension and let it through.
    const truncating = "src/main.zig\x00.svg";
    try std.testing.expectError(WorkspaceError.PathOutsideWorkspace, ws.resolve(truncating));
    try std.testing.expectError(WorkspaceError.PathOutsideWorkspace, ws.resolveOutput(truncating));
    try std.testing.expectError(WorkspaceError.PathOutsideWorkspace, ws.resolveArtifactOutput(truncating));
    try std.testing.expectError(WorkspaceError.PathOutsideWorkspace, ws.resolveOutput("zig-out/report.svg\x00"));
    try std.testing.expectError(WorkspaceError.PathOutsideWorkspace, ws.readFileAlloc(io, truncating, 1024));
    try std.testing.expectError(WorkspaceError.PathOutsideWorkspace, ws.writeArtifactFile(io, truncating, "x"));
    try std.testing.expectError(WorkspaceError.PathOutsideWorkspace, ws.writeFile(io, truncating, "x"));
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("pub fn main() void {}\n", try tmp.dir.readFile(io, "root/src/main.zig", &buf));

    // A caller that built the path itself gets an error from the open, not a
    // failed assertion inside std.posix.
    const hand_built = try std.fs.path.join(allocator, &.{ fx.root, "src", "main.zig\x00.txt" });
    defer allocator.free(hand_built);
    try std.testing.expectError(error.BadPathName, ws.openResolvedFile(io, hand_built));
}
