//! Pins the render facade's path-resolution boundary: input-resolution failures abort
//! before the backend, and a later output-resolution failure still frees the
//! already-resolved input path (no leak). `for_output` flags which side failed.
const std = @import("std");

const app_context = @import("../../context.zig");
const render = @import("render.zig");
const fakes = @import("../../../testing/fakes/root.zig");

test "profiling render reports input path resolution failures" {
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var command_runner = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command_runner.deinit();
    try workspace.expectResolveError(.{
        .path = "missing.folded",
        .for_output = false,
        .provenance = "profiling input path resolution",
    }, error.FileNotFound);

    var result = try render.run(std.testing.allocator, profilingContext(&workspace, &command_runner), .{
        .input = "missing.folded",
        .output = "out.svg",
        .format = .recursive,
    });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(error.FileNotFound, result.err.workspace_path_failed.err);
    try std.testing.expect(!result.err.workspace_path_failed.for_output);
    try workspace.verify();
    try command_runner.verify();
}

test "profiling render frees input path when output resolution fails" {
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var command_runner = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command_runner.deinit();
    try workspace.expectResolve(.{
        .path = "in.folded",
        .for_output = false,
        .provenance = "profiling input path resolution",
    }, "/repo/in.folded");
    try workspace.expectResolveError(.{
        .path = "outside/out.svg",
        .for_output = true,
        .provenance = "profiling output path resolution",
    }, error.PathOutsideWorkspace);

    var result = try render.run(std.testing.allocator, profilingContext(&workspace, &command_runner), .{
        .input = "in.folded",
        .output = "outside/out.svg",
        .format = .recursive,
    });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(error.PathOutsideWorkspace, result.err.workspace_path_failed.err);
    try std.testing.expect(result.err.workspace_path_failed.for_output);
    try workspace.verify();
    try command_runner.verify();
}

test "profiling render applies the artifact output policy before running zflame" {
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var command_runner = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command_runner.deinit();
    const context = profilingContext(&workspace, &command_runner);

    // A root-level SVG needs apply=true.
    try workspace.expectResolve(.{ .path = "in.folded", .provenance = "profiling input path resolution" }, "/repo/in.folded");
    try workspace.expectResolve(.{ .path = "out.svg", .for_output = true, .provenance = "profiling output path resolution" }, "/repo/out.svg");
    var outside = try render.run(std.testing.allocator, context, .{ .input = "in.folded", .output = "out.svg", .format = .recursive });
    defer outside.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("output", outside.err.output_requires_apply.field);
    try std.testing.expectEqualStrings("out.svg", outside.err.output_requires_apply.path);
    try std.testing.expectEqualStrings(".svg", outside.err.output_requires_apply.expected_extension);

    // Source is refused even with apply=true, checked on the canonical path
    // (here a symlink-looking name that resolves to src/main.zig).
    try workspace.expectResolve(.{ .path = "in.folded", .provenance = "profiling input path resolution" }, "/repo/in.folded");
    try workspace.expectResolve(.{ .path = ".zigars-cache/link.svg", .for_output = true, .provenance = "profiling output path resolution" }, "/repo/src/main.zig");
    var source = try render.run(std.testing.allocator, context, .{ .input = "in.folded", .output = ".zigars-cache/link.svg", .format = .recursive, .apply = true });
    defer source.deinit(std.testing.allocator);
    try std.testing.expectEqual(error.ProtectedSourcePath, source.err.workspace_path_failed.err);
    try std.testing.expect(source.err.workspace_path_failed.for_output);

    try workspace.verify();
    try command_runner.verify();
}

test "profiling render refuses an output that is the input file before running zflame" {
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var command_runner = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command_runner.deinit();
    const context = profilingContext(&workspace, &command_runner);

    // Two spellings of one file: the comparison is on the resolved path, and
    // apply=true does not lift it.
    try workspace.expectResolve(.{ .path = ".zigars-cache/profile/in.folded", .provenance = "profiling input path resolution" }, "/repo/.zigars-cache/profile/in.folded");
    try workspace.expectResolve(.{ .path = ".zigars-cache/./profile/in.folded", .for_output = true, .provenance = "profiling output path resolution" }, "/repo/.zigars-cache/profile/in.folded");
    var result = try render.run(std.testing.allocator, context, .{ .input = ".zigars-cache/profile/in.folded", .output = ".zigars-cache/./profile/in.folded", .format = .recursive, .apply = true });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("output", result.err.output_collision.field);
    try std.testing.expectEqualStrings(".zigars-cache/./profile/in.folded", result.err.output_collision.path);
    try std.testing.expectEqualStrings("input", result.err.output_collision.other_field);

    // Nothing was read, run or written.
    try std.testing.expectEqual(@as(usize, 0), workspace.writeCalls().len);
    try workspace.verify();
    try command_runner.verify();
}

/// Implements profiling context workflow logic using caller-owned inputs.
fn profilingContext(workspace: *fakes.FakeWorkspaceStore, command_runner: *fakes.FakeCommandRunner) app_context.ProfilingContext {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return .{
        .workspace = .{ .root = "/repo", .cache_root = "/repo/.zigars-cache" },
        .tool_paths = .{},
        .timeouts = .{},
        .command_runner = command_runner.port(),
        .workspace_store = workspace.port(),
    };
}
