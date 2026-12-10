//! Pins the flamegraph-diff pipeline's late-stage failure handling: a per-input read
//! probe, the intermediate-parent ensureDir step, and a render failure surfacing after
//! both diff-folded and zflame have run. Asserts the exact two-stage argv and the
//! ordered workspace/command port calls. (Path-resolution cases live in flamegraph_diff.zig.)
const std = @import("std");

const app_context = @import("../../context.zig");
const flamegraph = @import("flamegraph.zig");
const flamegraph_diff = @import("flamegraph_diff.zig");
const fake_command = @import("../../../testing/fakes/command_runner.zig");
const fake_workspace = @import("../../../testing/fakes/workspace_store.zig");

test "flamegraph diff run reports late input parent and render failures" {
    const allocator = std.testing.allocator;

    {
        var commands = fake_command.FakeCommandRunner.init(allocator);
        defer commands.deinit();
        var workspace = fake_workspace.FakeWorkspaceStore.init(allocator);
        defer workspace.deinit();
        const context = testProfilingContext(&commands, &workspace);

        try workspace.expectResolve(.{ .path = "before.folded", .provenance = "profiling input path resolution" }, "/workspace/before.folded");
        try workspace.expectResolve(.{ .path = "after.folded", .provenance = "profiling input path resolution" }, "/workspace/after.folded");
        try workspace.expectResolve(.{ .path = "diff.svg", .for_output = true, .provenance = "profiling output path resolution" }, "/workspace/diff.svg");
        try workspace.expectResolve(.{ .path = "diff.folded", .for_output = true, .provenance = "profiling output path resolution" }, "/workspace/diff.folded");
        try workspace.expectRead(.{ .path = "before.folded", .max_bytes = 0, .provenance = "zig_flamegraph_diff input readability" }, "");
        try workspace.expectReadError(.{ .path = "after.folded", .max_bytes = 0, .provenance = "zig_flamegraph_diff input readability" }, error.AccessDenied);
        var result = try flamegraph_diff.run(allocator, context, .{ .before = "before.folded", .after = "after.folded", .output = "diff.svg", .intermediate = "diff.folded", .apply = true });
        defer result.deinit(allocator);
        try std.testing.expectEqual(.err, std.meta.activeTag(result));
        try std.testing.expectEqual(.workspace_input_read_failed, std.meta.activeTag(result.err.failure));
        try commands.verify();
        try workspace.verify();
    }

    {
        var commands = fake_command.FakeCommandRunner.init(allocator);
        defer commands.deinit();
        var workspace = fake_workspace.FakeWorkspaceStore.init(allocator);
        defer workspace.deinit();
        const context = testProfilingContext(&commands, &workspace);

        try workspace.expectResolve(.{ .path = "before.folded", .provenance = "profiling input path resolution" }, "/workspace/before.folded");
        try workspace.expectResolve(.{ .path = "after.folded", .provenance = "profiling input path resolution" }, "/workspace/after.folded");
        try workspace.expectResolve(.{ .path = "diff.svg", .for_output = true, .provenance = "profiling output path resolution" }, "/workspace/diff.svg");
        try workspace.expectResolve(.{ .path = "cache/diff.folded", .for_output = true, .provenance = "profiling output path resolution" }, "/workspace/cache/diff.folded");
        try workspace.expectRead(.{ .path = "before.folded", .max_bytes = 0, .provenance = "zig_flamegraph_diff input readability" }, "");
        try workspace.expectRead(.{ .path = "after.folded", .max_bytes = 0, .provenance = "zig_flamegraph_diff input readability" }, "");
        try workspace.expectEnsureDirError(.{ .path = "cache", .provenance = "zig_flamegraph_diff intermediate parent" }, error.AccessDenied);
        var result = try flamegraph_diff.run(allocator, context, .{ .before = "before.folded", .after = "after.folded", .output = "diff.svg", .intermediate = "cache/diff.folded", .apply = true });
        defer result.deinit(allocator);
        try std.testing.expectEqual(.err, std.meta.activeTag(result));
        try std.testing.expectEqual(.workspace_parent_prepare_failed, std.meta.activeTag(result.err.failure));
        try commands.verify();
        try workspace.verify();
    }

    {
        var commands = fake_command.FakeCommandRunner.init(allocator);
        defer commands.deinit();
        var workspace = fake_workspace.FakeWorkspaceStore.init(allocator);
        defer workspace.deinit();
        const context = testProfilingContext(&commands, &workspace);

        try workspace.expectResolve(.{ .path = "before.folded", .provenance = "profiling input path resolution" }, "/workspace/before.folded");
        try workspace.expectResolve(.{ .path = "after.folded", .provenance = "profiling input path resolution" }, "/workspace/after.folded");
        try workspace.expectResolve(.{ .path = "diff.svg", .for_output = true, .provenance = "profiling output path resolution" }, "/workspace/diff.svg");
        try workspace.expectResolve(.{ .path = "cache/diff.folded", .for_output = true, .provenance = "profiling output path resolution" }, "/workspace/cache/diff.folded");
        try workspace.expectRead(.{ .path = "before.folded", .max_bytes = 0, .provenance = "zig_flamegraph_diff input readability" }, "");
        try workspace.expectRead(.{ .path = "after.folded", .max_bytes = 0, .provenance = "zig_flamegraph_diff input readability" }, "");
        try workspace.expectEnsureDir(.{ .path = "cache", .provenance = "zig_flamegraph_diff intermediate parent" }, .{});
        try commands.expectRun(.{
            .argv = &.{ "/bin/diff-folded", "--output=/workspace/cache/diff.folded", "/workspace/before.folded", "/workspace/after.folded" },
            .cwd = "/workspace",
            .timeout_ms = 5000,
            .max_stdout_bytes = flamegraph_diff.command_output_limit,
            .max_stderr_bytes = flamegraph_diff.command_output_limit,
            .provenance = "zig_flamegraph_diff diff-folded render",
        }, .{ .stdout = "diff ok\n" });
        try workspace.expectRead(.{ .path = "cache/diff.folded", .max_bytes = flamegraph_diff.command_output_limit, .provenance = "zig_flamegraph_diff intermediate folded diff" }, "main;before 1\nmain;after 2\n");
        try workspace.expectRead(.{ .path = "cache/diff.folded", .max_bytes = 0, .provenance = "zig_flamegraph input readability" }, "");
        try commands.expectRun(.{
            .argv = &.{ "/bin/zflame", "recursive", "/workspace/cache/diff.folded" },
            .cwd = "/workspace",
            .timeout_ms = 5000,
            .max_stdout_bytes = flamegraph.command_output_limit,
            .max_stderr_bytes = flamegraph.command_output_limit,
            .provenance = "zig_flamegraph zflame render",
        }, .{ .stdout = "not svg\n" });
        var result = try flamegraph_diff.run(allocator, context, .{ .before = "before.folded", .after = "after.folded", .output = "diff.svg", .intermediate = "cache/diff.folded", .apply = true });
        defer result.deinit(allocator);
        try std.testing.expectEqual(.err, std.meta.activeTag(result));
        try std.testing.expectEqual(.render_failed, std.meta.activeTag(result.err.failure));
        try commands.verify();
        try workspace.verify();
    }
}

test "flamegraph diff refuses an output or intermediate that is an input or the other output" {
    const allocator = std.testing.allocator;

    const Case = struct {
        output: []const u8,
        output_abs: []const u8,
        intermediate: []const u8,
        intermediate_abs: []const u8,
        field: []const u8,
        other_field: []const u8,
    };
    const cases = [_]Case{
        // The reported case: diff-folded would write its result over `before`.
        .{ .output = "diff.svg", .output_abs = "/workspace/diff.svg", .intermediate = "before.folded", .intermediate_abs = "/workspace/before.folded", .field = "intermediate", .other_field = "before" },
        // A different spelling of `after` resolves to the same file.
        .{ .output = "diff.svg", .output_abs = "/workspace/diff.svg", .intermediate = "./after.folded", .intermediate_abs = "/workspace/after.folded", .field = "intermediate", .other_field = "after" },
        // The SVG would replace an input.
        .{ .output = "after.folded", .output_abs = "/workspace/after.folded", .intermediate = "diff.folded", .intermediate_abs = "/workspace/diff.folded", .field = "output", .other_field = "after" },
        // The SVG would replace the intermediate it is rendered from.
        .{ .output = "diff.out", .output_abs = "/workspace/diff.out", .intermediate = "diff.out", .intermediate_abs = "/workspace/diff.out", .field = "intermediate", .other_field = "output" },
    };

    for (cases) |case| {
        var commands = fake_command.FakeCommandRunner.init(allocator);
        defer commands.deinit();
        var workspace = fake_workspace.FakeWorkspaceStore.init(allocator);
        defer workspace.deinit();
        const context = testProfilingContext(&commands, &workspace);

        try workspace.expectResolve(.{ .path = "before.folded", .provenance = "profiling input path resolution" }, "/workspace/before.folded");
        try workspace.expectResolve(.{ .path = "after.folded", .provenance = "profiling input path resolution" }, "/workspace/after.folded");
        try workspace.expectResolve(.{ .path = case.output, .for_output = true, .provenance = "profiling output path resolution" }, case.output_abs);
        try workspace.expectResolve(.{ .path = case.intermediate, .for_output = true, .provenance = "profiling output path resolution" }, case.intermediate_abs);
        // apply=true lifts the artifact-root policy but never this refusal.
        var result = try flamegraph_diff.run(allocator, context, .{ .before = "before.folded", .after = "after.folded", .output = case.output, .intermediate = case.intermediate, .apply = true });
        defer result.deinit(allocator);
        try std.testing.expectEqual(.err, std.meta.activeTag(result));
        try std.testing.expectEqual(.output_collision, std.meta.activeTag(result.err.failure));
        const collision = result.err.failure.output_collision;
        try std.testing.expectEqualStrings(case.field, collision.field);
        try std.testing.expectEqualStrings(case.other_field, collision.other_field);
        // No input was probed, no directory created, no backend ran, nothing written.
        try std.testing.expectEqual(@as(usize, 0), workspace.writeCalls().len);
        try commands.verify();
        try workspace.verify();
    }
}

/// Implements test profiling context workflow logic using caller-owned inputs.
fn testProfilingContext(
    commands: *fake_command.FakeCommandRunner,
    workspace: *fake_workspace.FakeWorkspaceStore,
) app_context.ProfilingContext {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return .{
        .workspace = .{ .root = "/workspace", .cache_root = "/workspace/.zigars-cache" },
        .tool_paths = .{ .zflame = "/bin/zflame", .diff_folded = "/bin/diff-folded" },
        .timeouts = .{ .command_ms = 5000 },
        .command_runner = commands.port(),
        .workspace_store = workspace.port(),
        .clock_and_ids = null,
    };
}
