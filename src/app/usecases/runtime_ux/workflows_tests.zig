//! Pins runtime-UX workflows to their port contract: job lifecycle, run events,
//! resource queries, roots guidance, and metrics flow only through the injected
//! fake ports, never touching the real filesystem or subprocesses.
const std = @import("std");

const app_context = @import("../../context.zig");
const ports = @import("../../ports.zig");
const workflows = @import("workflows.zig");
const fakes = @import("../../../testing/fakes/root.zig");

/// Builds a RuntimeUxContext wired entirely to caller-owned fake ports.
fn testContext(
    command_runner: *fakes.FakeCommandRunner,
    workspace_store: *fakes.FakeWorkspaceStore,
    workspace_scanner: *fakes.FakeWorkspaceScanner,
    runtime_session: *fakes.FakeRuntimeSession,
    tool_catalog: *fakes.FakeToolCatalog,
) app_context.RuntimeUxContext {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return .{
        .workspace = .{ .root = "/repo", .cache_root = "/repo/.zigars-cache" },
        .tool_paths = .{ .zig = "/bin/zig" },
        .timeouts = .{ .command_ms = 1000, .zls_ms = 2000 },
        .zls_state = .{},
        .command_runner = command_runner.port(),
        .workspace_store = workspace_store.port(),
        .workspace_scanner = workspace_scanner.port(),
        .runtime_session = runtime_session.port(),
        .tool_catalog = tool_catalog.port(),
    };
}

/// Queues the three entry-point existence probes a workspace-map render makes,
/// in the order workspaceMapValue checks them (build.zig, build.zig.zon, src).
fn expectWorkspaceMapExists(workspace: *fakes.FakeWorkspaceStore) !void {
    try workspace.expectExists(.{ .path = "build.zig", .provenance = "runtime_ux.workspace_map" }, .{ .exists = true, .kind = .file });
    try workspace.expectExists(.{ .path = "build.zig.zon", .provenance = "runtime_ux.workspace_map" }, .{ .exists = false });
    try workspace.expectExists(.{ .path = "src", .provenance = "runtime_ux.workspace_map" }, .{ .exists = true, .kind = .directory });
}

test "runtime UX run job delegates command execution through ports" {
    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    var session = fakes.FakeRuntimeSession{};
    defer session.deinit(std.testing.allocator);
    var catalog = fakes.FakeToolCatalog.init("{}");
    const context = testContext(&commands, &workspace, &scanner, &session, &catalog);

    try commands.expectRun(.{
        .argv = &.{ "/bin/zig", "build" },
        .cwd = "/repo",
        .timeout_ms = 1000,
        .provenance = "zigars_job_start",
    }, .{
        .exit_code = 0,
        .term = .{ .exited = 0 },
        .stdout = "ok\n",
        .stderr = "",
        .duration_ms = 7,
    });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try workflows.runJobValue(arena.allocator(), context, .{
        .tool_name = "zigars_job_start",
        .command = "build",
        .timeout_ms = 1000,
    });

    const obj = value.object;
    try std.testing.expect(obj.get("ok").?.bool);
    try std.testing.expectEqualStrings("job-1", obj.get("job_id").?.string);
    try std.testing.expectEqualStrings("ok\n", obj.get("stdout_tail").?.string);
    try commands.verify();
}

test "runtime UX job start honours its result mode" {
    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    var session = fakes.FakeRuntimeSession{};
    defer session.deinit(std.testing.allocator);
    var catalog = fakes.FakeToolCatalog.init("{}");
    const context = testContext(&commands, &workspace, &scanner, &session, &catalog);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const modes = [_][]const u8{ "compact", "standard", "deep" };
    for (modes) |_| try commands.expectRun(.{
        .argv = &.{ "/bin/zig", "build" },
        .cwd = "/repo",
        .timeout_ms = 1000,
        .provenance = "zigars_job_start",
    }, .{ .exit_code = 0, .term = .{ .exited = 0 }, .stdout = "ok\n", .stderr = "warn\n", .duration_ms = 3 });

    // compact: no tail bodies or events (even when asked), flags kept, and
    // the omitted sections are named.
    const compact = (try workflows.runJobValue(arena.allocator(), context, .{ .tool_name = "zigars_job_start", .command = "build", .timeout_ms = 1000, .include_events = true, .mode = "compact" })).object;
    try std.testing.expectEqualStrings("compact", compact.get("mode").?.string);
    try std.testing.expect(compact.get("stdout_tail") == null);
    try std.testing.expect(compact.get("stderr_tail") == null);
    try std.testing.expect(compact.get("events") == null);
    try std.testing.expect(!compact.get("stdout_truncated").?.bool);
    const omitted = compact.get("omitted_sections").?.array.items;
    try std.testing.expectEqualStrings("stdout_tail", omitted[0].string);
    try std.testing.expectEqualStrings("stderr_tail", omitted[1].string);
    try std.testing.expectEqualStrings("events", omitted[2].string);

    // standard keeps the tails and, without include_events, no events.
    const standard = (try workflows.runJobValue(arena.allocator(), context, .{ .tool_name = "zigars_job_start", .command = "build", .timeout_ms = 1000 })).object;
    try std.testing.expectEqualStrings("standard", standard.get("mode").?.string);
    try std.testing.expectEqualStrings("ok\n", standard.get("stdout_tail").?.string);
    try std.testing.expect(standard.get("events") == null);
    try std.testing.expectEqualStrings("events", standard.get("omitted_sections").?.array.items[0].string);

    // deep returns the tails and the event page, and omits nothing.
    const deep = (try workflows.runJobValue(arena.allocator(), context, .{ .tool_name = "zigars_job_start", .command = "build", .timeout_ms = 1000, .mode = "deep" })).object;
    try std.testing.expectEqualStrings("deep", deep.get("mode").?.string);
    try std.testing.expectEqualStrings("warn\n", deep.get("stderr_tail").?.string);
    try std.testing.expect(deep.get("events").?.object.get("items").?.array.items.len > 0);
    try std.testing.expectEqual(@as(usize, 0), deep.get("omitted_sections").?.array.items.len);
    try commands.verify();
}

test "runtime UX job lifecycle values come from runtime session port" {
    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    var session = fakes.FakeRuntimeSession{};
    defer session.deinit(std.testing.allocator);
    var catalog = fakes.FakeToolCatalog.init("{}");
    const context = testContext(&commands, &workspace, &scanner, &session, &catalog);

    try commands.expectRun(.{
        .argv = &.{ "/bin/zig", "build", "test" },
        .cwd = "/repo",
        .timeout_ms = 500,
        .provenance = "zigars_job_start",
    }, .{
        .exit_code = 0,
        .term = .{ .exited = 0 },
        .stdout = "tests ok\n",
        .stderr = "",
        .duration_ms = 11,
    });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    _ = try workflows.runJobValue(arena.allocator(), context, .{
        .tool_name = "zigars_job_start",
        .command = "build-test",
        .timeout_ms = 500,
        .include_events = true,
    });

    const status = try workflows.jobStatusValue(arena.allocator(), context, "job-1");
    try std.testing.expect(status.object.get("result_available").?.bool);

    const result = try workflows.jobResultValue(arena.allocator(), context, .{ .job_id = "job-1", .limit = 1 });
    try std.testing.expectEqualStrings("tests ok\n", result.object.get("stdout_tail").?.string);

    const events = try workflows.runEventsValue(arena.allocator(), context, .{ .job_id = "job-1", .limit = 1 });
    try std.testing.expectEqualStrings("zigars_run_events", events.object.get("kind").?.string);

    const jobs_resource = try workflows.jobsResourceValue(arena.allocator(), context);
    try std.testing.expectEqual(@as(i64, 1), jobs_resource.object.get("job_count").?.integer);

    const run_events_resource = try workflows.runEventsResourceValue(arena.allocator(), context);
    try std.testing.expectEqual(@as(i64, 2), run_events_resource.object.get("event_count").?.integer);

    const jobs_query = try workflows.resourceQueryValue(arena.allocator(), context, .{ .uri = "zigars://jobs", .limit = 1 });
    try std.testing.expectEqual(@as(i64, 1), jobs_query.object.get("job_count").?.integer);

    const all_events_query = try workflows.resourceQueryValue(arena.allocator(), context, .{ .uri = "zigars://run/events" });
    try std.testing.expectEqualStrings("zigars://run/events", all_events_query.object.get("uri").?.string);

    const cancel = try workflows.jobCancelValue(arena.allocator(), context, "job-1", "done");
    try std.testing.expect(cancel.object.get("ok").?.bool);

    const cancel_status = try workflows.cancelStatusValue(arena.allocator(), context, null);
    try std.testing.expectEqual(@as(i64, 1), cancel_status.object.get("job_count").?.integer);
    try commands.verify();
}

test "runtime UX workspace map and catalog use typed ports" {
    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    var session = fakes.FakeRuntimeSession{};
    defer session.deinit(std.testing.allocator);
    var catalog = fakes.FakeToolCatalog.init("{\"groups\":[]}");
    const context = testContext(&commands, &workspace, &scanner, &session, &catalog);

    try expectWorkspaceMapExists(&workspace);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const map_value = try workflows.workspaceMapResultValue(arena.allocator(), context, "zigars_workspace_map", null);
    const workspace_value = map_value.object.get("workspace").?.object;
    try std.testing.expectEqual(@as(i64, 1), workspace_value.get("root_count").?.integer);
    try std.testing.expectEqual(@as(usize, 2), workspace_value.get("entry_points").?.array.items.len);

    const rendered = try workflows.catalogResourceText(arena.allocator(), context);
    try std.testing.expectEqualStrings("{\"groups\":[]}", rendered);
    try std.testing.expectEqual(@as(usize, 1), catalog.calls);
    try workspace.verify();
}

test "runtime UX roots and subscription values use runtime session port" {
    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    var session = fakes.FakeRuntimeSession{};
    defer session.deinit(std.testing.allocator);
    var catalog = fakes.FakeToolCatalog.init("{}");
    const context = testContext(&commands, &workspace, &scanner, &session, &catalog);

    try expectWorkspaceMapExists(&workspace);
    try expectWorkspaceMapExists(&workspace);
    try expectWorkspaceMapExists(&workspace);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const preview = try workflows.rootsSyncValue(arena.allocator(), context, "file:///repo\n/tmp/other", false);
    try std.testing.expect(!preview.object.get("changed").?.bool);

    const applied = try workflows.rootsSyncValue(arena.allocator(), context, "file:///repo\n/tmp/other", true);
    try std.testing.expect(applied.object.get("changed").?.bool);

    const roots = try workflows.workspaceRootsResourceValue(arena.allocator(), context);
    try std.testing.expectEqualStrings("root-1", roots.object.get("selected_root_id").?.string);

    const selected = try workflows.workspaceSelectValue(arena.allocator(), context, "/tmp/other", true);
    try std.testing.expect(selected.object.get("apply").?.bool);

    const roots_query = try workflows.resourceQueryValue(arena.allocator(), context, .{ .uri = "zigars://workspace/roots" });
    try std.testing.expectEqualStrings("zigars://workspace/roots", roots_query.object.get("uri").?.string);

    const subscribed = try workflows.resourceSubscribeValue(arena.allocator(), context, "zigars://jobs");
    const sub_id = subscribed.object.get("subscription").?.object.get("subscription_id").?.string;
    const unsubscribed = try workflows.resourceUnsubscribeValue(arena.allocator(), context, sub_id, null);
    try std.testing.expect(!unsubscribed.object.get("subscription").?.object.get("active").?.bool);
    try workspace.verify();
}

test "runtime UX dynamic file resources read through workspace store" {
    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    var session = fakes.FakeRuntimeSession{};
    defer session.deinit(std.testing.allocator);
    var catalog = fakes.FakeToolCatalog.init("{}");
    const context = testContext(&commands, &workspace, &scanner, &session, &catalog);

    try workspace.expectRead(.{
        .path = "src/main.zig",
        .max_bytes = workflows.max_resource_read,
        .provenance = "runtime_ux.dynamic_resource",
    },
        \\const std = @import("std");
        \\pub fn main() void {}
    );

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try workflows.dynamicResourceValue(arena.allocator(), context, "zigars://file/src/main.zig/imports");
    const obj = value.object;
    try std.testing.expectEqualStrings("zigars_dynamic_file_resource", obj.get("kind").?.string);
    try std.testing.expectEqualStrings("imports", obj.get("resource_kind").?.string);
    try workspace.verify();
}

test "runtime UX dynamic resources decode percent-encoded paths before the sandboxed read" {
    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    var session = fakes.FakeRuntimeSession{};
    defer session.deinit(std.testing.allocator);
    var catalog = fakes.FakeToolCatalog.init("{}");
    const context = testContext(&commands, &workspace, &scanner, &session, &catalog);

    // RFC 6570 simple expansion of {path} sends `src%2Fmain.zig`; the workspace
    // store must see the decoded path, and an encoded traversal decodes to a
    // path the sandbox (not the decoder) rejects.
    try workspace.expectRead(.{
        .path = "src/main.zig",
        .max_bytes = workflows.max_resource_read,
        .provenance = "runtime_ux.dynamic_resource",
    }, "pub fn main() void {}\n");
    try workspace.expectReadError(.{
        .path = "../secret.zig",
        .max_bytes = workflows.max_resource_read,
        .provenance = "runtime_ux.dynamic_resource",
    }, error.PathOutsideWorkspace);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try workflows.dynamicResourceValue(arena.allocator(), context, "zigars://file/src%2Fmain.zig/symbols");
    try std.testing.expectEqualStrings("src/main.zig", value.object.get("path").?.string);
    try std.testing.expectEqualStrings("symbols", value.object.get("resource_kind").?.string);
    try std.testing.expectError(error.PathOutsideWorkspace, workflows.dynamicResourceValue(arena.allocator(), context, "zigars://file/..%2Fsecret.zig/imports"));
    try std.testing.expectError(error.InvalidArguments, workflows.dynamicResourceValue(arena.allocator(), context, "zigars://file/src%2/imports"));
    try std.testing.expectError(error.InvalidArguments, workflows.dynamicResourceValue(arena.allocator(), context, "zigars://file/a%00b.zig/imports"));
    try workspace.verify();

    // Without an arena, a failed read must not leak the decoded path.
    try workspace.expectReadError(.{
        .path = "src/gone.zig",
        .max_bytes = workflows.max_resource_read,
        .provenance = "runtime_ux.dynamic_resource",
    }, error.FileNotFound);
    try std.testing.expectError(error.FileNotFound, workflows.dynamicResourceValue(std.testing.allocator, context, "zigars://file/src%2Fgone.zig/imports"));
    try workspace.verify();
}

test "runtime UX guidance, metrics, prompts, and import graph render from app layer" {
    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    var session = fakes.FakeRuntimeSession{};
    defer session.deinit(std.testing.allocator);
    var catalog = fakes.FakeToolCatalog.init("{}");
    var context = testContext(&commands, &workspace, &scanner, &session, &catalog);
    var command_calls: u64 = 3;
    var zls_requests: u64 = 2;
    var tool_errors: u64 = 1;
    context.counters.command_calls = &command_calls;
    context.counters.zls_requests = &zls_requests;
    context.counters.tool_errors = &tool_errors;
    context.caches.backend_probe.zig = true;
    context.caches.analysis = .{ .cached = true, .signature = 0xabc, .hits = 4, .refreshes = 1 };

    try scanner.expectScan(.{ .max_files = workflows.max_roots * 12 + 8, .provenance = "static_analysis.import_graph" }, &.{"src/main.zig"});
    try workspace.expectRead(.{
        .path = "src/main.zig",
        .max_bytes = 512 * 1024,
        .provenance = "static_analysis.import_graph",
    },
        \\const std = @import("std");
        \\const local = @import("local.zig");
    );

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const agent = try workflows.agentGuideV2Value(arena.allocator(), "codex", "fix");
    try std.testing.expectEqualStrings("codex", agent.object.get("client").?.string);
    try std.testing.expectEqualStrings("runtime", agent.object.get("topic").?.string);

    const client = try workflows.clientGuideValue(arena.allocator(), "mcp", "discover");
    try std.testing.expectEqualStrings("mcp", client.object.get("client").?.string);
    try std.testing.expectEqualStrings("zigars_agent_guide", client.object.get("kind").?.string);

    const pack = try workflows.promptPackValue(arena.allocator(), "zigars_perf_workflow", "deep");
    try std.testing.expectEqual(@as(i64, 1), pack.object.get("workflow_count").?.integer);

    const prompt_query = try workflows.resourceQueryValue(arena.allocator(), context, .{ .uri = "zigars://prompts", .mode = "deep" });
    try std.testing.expectEqualStrings("zigars_prompt_pack", prompt_query.object.get("kind").?.string);

    const workspace_text = try workflows.workspaceResourceText(arena.allocator(), context);
    try std.testing.expect(std.mem.indexOf(u8, workspace_text, "workspace=/repo") != null);

    const zls = try workflows.zlsStatusResourceValue(arena.allocator(), context);
    try std.testing.expect(!zls.object.get("running").?.bool);

    const metrics = try workflows.metricsResourceValue(arena.allocator(), context);
    try std.testing.expectEqual(@as(i64, 3), metrics.object.get("command_calls").?.integer);

    const graph = try workflows.importGraphResourceText(arena.allocator(), context);
    try std.testing.expect(std.mem.indexOf(u8, graph, "local.zig") != null);

    try std.testing.expect(std.mem.startsWith(u8, workflows.profilePromptText(), "Use zigars_workspace_info"));
    try std.testing.expect(std.mem.indexOf(u8, workflows.workflowPromptText("zigars_release_workflow"), "release") != null);
    try std.testing.expect(std.mem.indexOf(u8, workflows.workflowPromptText("unknown"), "Discover relevant tests") != null);
    try workspace.verify();
    try scanner.verify();
}

test "runtime UX file command planning and command errors stay behind ports" {
    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    var session = fakes.FakeRuntimeSession{};
    defer session.deinit(std.testing.allocator);
    var catalog = fakes.FakeToolCatalog.init("{}");
    const context = testContext(&commands, &workspace, &scanner, &session, &catalog);

    try workspace.expectResolve(.{ .path = "src/main.zig", .provenance = "runtime_ux.run_plan" }, "/repo/src/main.zig");
    try commands.expectRun(.{
        .argv = &.{ "/bin/zig", "fmt", "--check", "/repo/src/main.zig", "--color", "off" },
        .cwd = "/repo",
        .timeout_ms = 250,
        .provenance = "zigars_job_start",
    }, .{
        .exit_code = 1,
        .term = .{ .exited = 1 },
        .stdout = "",
        .stderr = "format drift\n",
        .duration_ms = 3,
    });
    try workspace.expectResolve(.{ .path = "src/bad.zig", .provenance = "runtime_ux.run_plan" }, "/repo/src/bad.zig");
    try commands.expectRunError(.{
        .argv = &.{ "/bin/zig", "ast-check", "/repo/src/bad.zig" },
        .cwd = "/repo",
        .timeout_ms = 300,
        .provenance = "zigars_job_start",
    }, error.RequestTimeout);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const failed = try workflows.runJobValue(arena.allocator(), context, .{
        .tool_name = "zigars_job_start",
        .command = "fmt-check",
        .file = "src/main.zig",
        .extra_args = &.{ "--color", "off" },
        .timeout_ms = 250,
    });
    try std.testing.expect(!failed.object.get("ok").?.bool);
    try std.testing.expectEqualStrings("format drift\n", failed.object.get("stderr_tail").?.string);

    const command_error = try workflows.runJobValue(arena.allocator(), context, .{
        .tool_name = "zigars_job_start",
        .command = "check",
        .file = "src/bad.zig",
        .timeout_ms = 300,
        .include_events = true,
    });
    try std.testing.expect(!command_error.object.get("ok").?.bool);
    try std.testing.expectEqualStrings("timeout", command_error.object.get("error_kind").?.string);

    try std.testing.expectError(error.MissingFile, workflows.runJobValue(arena.allocator(), context, .{
        .tool_name = "zigars_job_start",
        .command = "test",
        .timeout_ms = 10,
    }));
    try std.testing.expectError(error.InvalidArguments, workflows.runJobValue(arena.allocator(), context, .{
        .tool_name = "zigars_job_start",
        .command = "unknown",
        .timeout_ms = 10,
    }));

    try commands.verify();
    try workspace.verify();
}

test "runtime UX run plans pass resolved absolute files and reject unsafe zig args" {
    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    var session = fakes.FakeRuntimeSession{};
    defer session.deinit(std.testing.allocator);
    var catalog = fakes.FakeToolCatalog.init("{}");
    const context = testContext(&commands, &workspace, &scanner, &session, &catalog);

    // A "file" spelled like a flag resolves inside the workspace and reaches zig
    // as an absolute path operand, never as `-femit-bin=/x`.
    try workspace.expectResolve(.{ .path = "-femit-bin=/tmp/escape", .provenance = "runtime_ux.run_plan" }, "/repo/-femit-bin=/tmp/escape");
    try commands.expectRun(.{
        .argv = &.{ "/bin/zig", "ast-check", "/repo/-femit-bin=/tmp/escape" },
        .cwd = "/repo",
        .timeout_ms = 50,
        .provenance = "zigars_job_start",
    }, .{ .exit_code = 1, .term = .{ .exited = 1 }, .stdout = "", .stderr = "error: FileNotFound\n" });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ran = try workflows.runJobValue(arena.allocator(), context, .{
        .tool_name = "zigars_job_start",
        .command = "check",
        .file = "-femit-bin=/tmp/escape",
        .timeout_ms = 50,
    });
    try std.testing.expect(!ran.object.get("ok").?.bool);

    // Denied flags fail before anything resolves or runs.
    const build_request: workflows.RunJobRequest = .{ .tool_name = "zigars_job_start", .command = "build", .extra_args = &.{ "--prefix", "/tmp/escape" }, .timeout_ms = 10 };
    try std.testing.expectEqualStrings("--prefix", workflows.runJobArgsRejection(build_request).?.arg);
    try std.testing.expectError(error.UnsafeBuildFlag, workflows.runJobValue(arena.allocator(), context, build_request));
    const test_request: workflows.RunJobRequest = .{ .tool_name = "zigars_job_start", .command = "test", .file = "src/main.zig", .extra_args = &.{"-Mevil=/tmp/evil.zig"}, .timeout_ms = 10 };
    try std.testing.expectEqualStrings("-Mevil=/tmp/evil.zig", workflows.runJobArgsRejection(test_request).?.arg);
    try std.testing.expectError(error.UnsafeBuildFlag, workflows.runJobValue(arena.allocator(), context, test_request));
    // Run-step arguments after `--` are not zig flags.
    try std.testing.expect(workflows.runJobArgsRejection(.{ .tool_name = "zigars_job_start", .command = "build", .extra_args = &.{ "run", "--", "-p", "8080" }, .timeout_ms = 10 }) == null);
    // Unknown commands are left to the command allow-list error.
    try std.testing.expect(workflows.runJobArgsRejection(.{ .tool_name = "zigars_job_start", .command = "rm", .extra_args = &.{"--prefix"}, .timeout_ms = 10 }) == null);

    try commands.verify();
    try workspace.verify();
}

test "runtime UX cursors at the u64 maximum page past the end instead of overflowing" {
    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    var session = fakes.FakeRuntimeSession{};
    defer session.deinit(std.testing.allocator);
    var catalog = fakes.FakeToolCatalog.init("{}");
    const context = testContext(&commands, &workspace, &scanner, &session, &catalog);

    try commands.expectRun(.{
        .argv = &.{ "/bin/zig", "build", "test" },
        .cwd = "/repo",
        .timeout_ms = 500,
        .provenance = "zigars_job_start",
    }, .{ .exit_code = 0, .term = .{ .exited = 0 }, .stdout = "ok\n", .stderr = "", .duration_ms = 1 });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    _ = try workflows.runJobValue(arena.allocator(), context, .{ .tool_name = "zigars_job_start", .command = "build-test", .timeout_ms = 500 });

    const max_cursor = std.math.maxInt(u64);
    // zigars_run_events {"cursor":"18446744073709551615"} used to panic on cursor + 1.
    const events = try workflows.runEventsValue(arena.allocator(), context, .{ .cursor = max_cursor, .limit = 200 });
    const page = events.object.get("events").?.object;
    try std.testing.expectEqual(@as(usize, 0), page.get("items").?.array.items.len);
    try std.testing.expect(page.get("nextCursor") == null);
    try std.testing.expectEqualStrings("18446744073709551615", page.get("cursor").?.string);

    const events_query = try workflows.resourceQueryValue(arena.allocator(), context, .{ .uri = "zigars://run/events", .cursor = max_cursor, .limit = std.math.maxInt(usize) });
    try std.testing.expectEqual(@as(usize, 0), events_query.object.get("resource").?.object.get("items").?.array.items.len);

    const jobs_query = try workflows.resourceQueryValue(arena.allocator(), context, .{ .uri = "zigars://jobs", .cursor = max_cursor, .limit = std.math.maxInt(usize) });
    try std.testing.expectEqual(@as(usize, 0), jobs_query.object.get("jobs").?.array.items.len);
    try std.testing.expect(jobs_query.object.get("nextCursor") == null);

    // The last valid cursor still pages normally with a saturating limit.
    const from_start = try workflows.resourceQueryValue(arena.allocator(), context, .{ .uri = "zigars://jobs", .cursor = 0, .limit = std.math.maxInt(usize) });
    try std.testing.expectEqual(@as(usize, 1), from_start.object.get("jobs").?.array.items.len);
    try commands.verify();
}

test "runtime UX roots are newline separated and file URIs are percent-decoded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const paths = try workflows.parseRootPaths(allocator, "/tmp/with space/dir\r\nfile:///tmp/a%20b\n\n  file://localhost/srv/z%C3%BCrich \n/plain");
    try std.testing.expectEqual(@as(usize, 4), paths.len);
    try std.testing.expectEqualStrings("/tmp/with space/dir", paths[0]);
    try std.testing.expectEqualStrings("/tmp/a b", paths[1]);
    try std.testing.expectEqualStrings("/srv/z\xc3\xbcrich", paths[2]);
    try std.testing.expectEqualStrings("/plain", paths[3]);

    // A literal path is not a URI: its percent signs are kept as written.
    const literal = try workflows.parseRootPaths(allocator, "/tmp/100%done");
    try std.testing.expectEqualStrings("/tmp/100%done", literal[0]);

    try std.testing.expectError(error.InvalidArguments, workflows.parseRootPaths(allocator, "file:///tmp/bad%zz"));
    try std.testing.expectError(error.InvalidArguments, workflows.parseRootPaths(allocator, "file:///tmp/nul%00"));
    try std.testing.expectError(error.InvalidArguments, workflows.parseRootPaths(allocator, "file://otherhost/share"));
    try std.testing.expectError(error.InvalidArguments, workflows.parseRootPaths(allocator, "file://no-path"));

    var many = std.ArrayList(u8).empty;
    var index: usize = 0;
    while (index < workflows.max_roots + 4) : (index += 1) try many.print(allocator, "/root/{d}\n", .{index});
    try std.testing.expectEqual(workflows.max_roots, (try workflows.parseRootPaths(allocator, many.items)).len);

    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    var session = fakes.FakeRuntimeSession{};
    defer session.deinit(std.testing.allocator);
    var catalog = fakes.FakeToolCatalog.init("{}");
    const context = testContext(&commands, &workspace, &scanner, &session, &catalog);
    try expectWorkspaceMapExists(&workspace);

    const preview = try workflows.rootsSyncValue(allocator, context, "/tmp/with space/dir\nfile:///tmp/a%20b", false);
    const roots = preview.object.get("preview_roots").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), roots.len);
    try std.testing.expectEqualStrings("/tmp/with space/dir", roots[0].object.get("path").?.string);
    try std.testing.expectEqualStrings("dir", roots[0].object.get("name").?.string);
    try std.testing.expectEqualStrings("/tmp/a b", roots[1].object.get("path").?.string);
    try std.testing.expectError(error.InvalidArguments, workflows.rootsSyncValue(allocator, context, "file:///tmp/bad%2", true));
    try workspace.verify();
}

test "runtime UX roots sync applies exactly the roots it previews" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    var session = fakes.FakeRuntimeSession{};
    defer session.deinit(std.testing.allocator);
    var catalog = fakes.FakeToolCatalog.init("{}");
    const context = testContext(&commands, &workspace, &scanner, &session, &catalog);

    // Decoded paths holding a newline or an edge space are single roots: the
    // applied list must not split or trim them into different roots.
    const roots = "file:///tmp/a%0Ab\nfile:///tmp/x%20\nfile:///tmp/p%0Dq";
    for ([_]bool{ false, true }) |apply| {
        try expectWorkspaceMapExists(&workspace);
        const value = try workflows.rootsSyncValue(allocator, context, roots, apply);
        const preview = value.object.get("preview_roots").?.array.items;
        try std.testing.expectEqual(@as(usize, 3), preview.len);
        try std.testing.expectEqualStrings("/tmp/a\nb", preview[0].object.get("path").?.string);
        try std.testing.expectEqualStrings("/tmp/x ", preview[1].object.get("path").?.string);
        try std.testing.expectEqualStrings("/tmp/p\rq", preview[2].object.get("path").?.string);
    }
    try std.testing.expectEqual(@as(usize, 3), try session.port().rootCount());
    try std.testing.expectEqualStrings("/tmp/a\nb", (try session.port().rootAt(0)).path);
    try std.testing.expectEqualStrings("/tmp/x ", (try session.port().rootAt(1)).path);
    try std.testing.expectEqualStrings("/tmp/p\rq", (try session.port().rootAt(2)).path);
    try workspace.verify();
}

test "runtime UX subscriptions reject empty and malformed URIs" {
    try std.testing.expect(workflows.isSubscribableUri("zigars://jobs"));
    try std.testing.expect(workflows.isSubscribableUri("zigars://file/src%2Fmain.zig/symbols"));
    try std.testing.expect(workflows.isSubscribableUri("file:///repo/src/main.zig"));
    try std.testing.expect(!workflows.isSubscribableUri(""));
    try std.testing.expect(!workflows.isSubscribableUri("   "));
    try std.testing.expect(!workflows.isSubscribableUri("jobs"));
    try std.testing.expect(!workflows.isSubscribableUri("zigars://"));
    try std.testing.expect(!workflows.isSubscribableUri("zigars:"));
    try std.testing.expect(!workflows.isSubscribableUri("://jobs"));
    try std.testing.expect(!workflows.isSubscribableUri("1zigars://jobs"));
    try std.testing.expect(!workflows.isSubscribableUri("zigars://jobs and more"));
    try std.testing.expect(!workflows.isSubscribableUri("zigars://jobs\n"));
    // Longer than the session retains: it would be stored truncated.
    var too_long: [workflows.max_subscription_uri_bytes + 1]u8 = @splat('a');
    @memcpy(too_long[0.."zigars://".len], "zigars://");
    try std.testing.expect(!workflows.isSubscribableUri(&too_long));
    try std.testing.expect(workflows.isSubscribableUri(too_long[0..workflows.max_subscription_uri_bytes]));

    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    var session = fakes.FakeRuntimeSession{};
    defer session.deinit(std.testing.allocator);
    var catalog = fakes.FakeToolCatalog.init("{}");
    const context = testContext(&commands, &workspace, &scanner, &session, &catalog);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.InvalidArguments, workflows.resourceSubscribeValue(arena.allocator(), context, ""));
    try std.testing.expectError(error.InvalidArguments, workflows.resourceSubscribeValue(arena.allocator(), context, "not a uri"));
    // Nothing was recorded for the rejected URIs.
    try std.testing.expectEqual(@as(usize, 0), session.subscriptions.items.len);
    _ = try workflows.resourceSubscribeValue(arena.allocator(), context, "zigars://jobs");
    try std.testing.expectEqual(@as(usize, 1), session.subscriptions.items.len);
}
