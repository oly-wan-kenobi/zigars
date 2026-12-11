//! Pins the project-intelligence use cases through a stub runtime: next-action
//! routing, patch guarding of generated/out-of-sandbox paths, validate-patch and
//! semantic impact, profiles/memory/decision records with apply gating, and the
//! validation plan/run/history projections, and quoting of suggested test commands.
const std = @import("std");

const app_context = @import("../../context.zig");
const ports = @import("../../ports.zig");
const project_intelligence = @import("project_intelligence.zig");
const validation_workflows = @import("workflows.zig");

test "project intelligence routes next action and patch guards generated paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const plan = (try project_intelligence.nextActionPlanValue(allocator, "fix compile error", "src/main.zig", "error: bad")).object;
    try std.testing.expectEqualStrings("zig_compile_error_index", plan.get("recommended_steps").?.array.items[0].object.get("tool").?.string);
}

/// Carries stub runtime data across use case and port boundaries.
const StubRuntime = struct {
    command_runs: usize = 0,
    writes: usize = 0,
    git_status_stdout: []const u8 = " M src/main.zig\n M build.zig.zon\n",
    command_error: ?ports.PortError = null,
    fail_on: ?[]const u8 = null,
    nonzero_on: ?[]const u8 = null,

    /// Returns a typed context backed by this fixture or runtime state.
    fn context(self: *StubRuntime) app_context.ProjectIntelligenceContext {
        // Derive context values from one source so audit and response metadata do not diverge.
        return .{
            .workspace = .{ .root = "/repo", .cache_root = "/repo/.zigars-cache", .transport = "test" },
            .tool_paths = .{ .zig = "zig" },
            .timeouts = .{ .command_ms = 30_000, .zls_ms = 30_000 },
            .zls_state = .{ .status = "connected", .running = true },
            .command_runner = self.commandPort(),
            .workspace_store = self.workspacePort(),
            .workspace_scanner = self.scannerPort(),
            .clock_and_ids = self.clockPort(),
        };
    }

    /// Returns the fixture port table used by this test context.
    fn commandPort(self: *StubRuntime) ports.CommandRunner {
        return .{ .ptr = self, .vtable = &.{ .run = commandRun } };
    }

    /// Returns the fixture port table used by this test context.
    fn workspacePort(self: *StubRuntime) ports.WorkspaceStore {
        // Keep this logic centralized so callers observe one consistent behavior path.
        return .{
            .ptr = self,
            .vtable = &.{
                .resolve = workspaceResolve,
                .read = workspaceRead,
                .write = workspaceWrite,
                .exists = workspaceExists,
            },
        };
    }

    /// Returns the fixture port table used by this test context.
    fn scannerPort(self: *StubRuntime) ports.WorkspaceScanner {
        return .{ .ptr = self, .vtable = &.{ .scan_zig_files = scanZigFiles } };
    }

    /// Returns the fixture port table used by this test context.
    fn clockPort(self: *StubRuntime) ports.ClockAndIds {
        return .{ .ptr = self, .vtable = &.{ .now = now, .nextId = nextId } };
    }

    /// Invokes command run with caller-owned inputs; command and allocation failures propagate.
    fn commandRun(ptr: *anyopaque, allocator: std.mem.Allocator, request: ports.CommandRequest) ports.PortError!ports.CommandResult {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const self: *StubRuntime = @ptrCast(@alignCast(ptr));
        self.command_runs += 1;
        const joined = try std.mem.join(allocator, " ", request.argv);
        defer allocator.free(joined);
        if (self.command_error) |err| {
            if (self.fail_on == null or std.mem.indexOf(u8, joined, self.fail_on.?) != null) return err;
        }
        const failed = if (self.nonzero_on) |needle| std.mem.indexOf(u8, joined, needle) != null else false;
        const stdout = if (std.mem.indexOf(u8, joined, "git status") != null)
            self.git_status_stdout
        else if (std.mem.indexOf(u8, joined, "build test") != null or std.mem.indexOf(u8, joined, "test") != null)
            "PASS util_test 12ms\nStep test succeeded\n"
        else
            "";
        const stderr = if (failed)
            "src/main.zig:1:1: error: failed command\n"
        else if (std.mem.indexOf(u8, joined, "ast-check") != null)
            "src/main.zig:1:1: warning: checked\n"
        else
            "";
        return .{
            .exit_code = if (failed) 1 else 0,
            .stdout = try allocator.dupe(u8, stdout),
            .stderr = try allocator.dupe(u8, stderr),
            .duration_ms = 12,
            .owns_stdout = true,
            .owns_stderr = true,
        };
    }

    /// Resolves a workspace-relative fixture path.
    fn workspaceResolve(_: *anyopaque, allocator: std.mem.Allocator, request: ports.WorkspaceResolveRequest) ports.PortError!ports.WorkspaceResolveResult {
        if (std.mem.indexOf(u8, request.path, "..") != null) return error.PathOutsideWorkspace;
        return .{ .path = try std.fmt.allocPrint(allocator, "/repo/{s}", .{request.path}), .owns_path = true };
    }

    /// Reads workspace fixture bytes for the requested path.
    fn workspaceRead(_: *anyopaque, allocator: std.mem.Allocator, request: ports.WorkspaceReadRequest) ports.PortError!ports.WorkspaceReadResult {
        const bytes = if (std.mem.eql(u8, request.path, "build.zig"))
            \\const std = @import("std");
            \\pub fn build(b: *std.Build) void {
            \\    const exe = b.addExecutable(.{ .name = "app", .root_source_file = b.path("src/main.zig") });
            \\    const tests = b.addTest(.{ .root_source_file = b.path("tests/util_test.zig") });
            \\    _ = b.step("smoke", "run smoke");
            \\}
        else if (std.mem.eql(u8, request.path, "build.zig.zon"))
            \\.{
            \\    .name = .fixture,
            \\    .dependencies = .{
            \\        .dep = .{ .url = "https://example.invalid/dep.tar.gz", .hash = "abc" },
            \\    },
            \\    .paths = .{ "src", "build.zig" },
            \\}
        else if (std.mem.eql(u8, request.path, "src/main.zig"))
            \\const util = @import("util.zig");
            \\pub fn main() void { util.run(); }
        else if (std.mem.eql(u8, request.path, "src/util.zig"))
            \\pub fn run() void {}
            \\pub const Api = struct {};
        else if (std.mem.eql(u8, request.path, "tests/util_test.zig"))
            \\const util = @import("../src/util.zig");
            \\test "run" { util.run(); }
        else if (std.mem.eql(u8, request.path, ".zigars/profile.v2.json"))
            \\{"schema_version":2}
        else if (std.mem.eql(u8, request.path, ".zigars/profile.json"))
            \\{"schema_version":1,"existing":true}
        else if (std.mem.eql(u8, request.path, ".zigars/project-memory.jsonl"))
            \\{"category":"architecture","title":"Existing","decision":"Keep hex ports","rationale":"testing"}
        else
            return error.FileNotFound;
        return .{ .bytes = try allocator.dupe(u8, bytes), .owns_bytes = true };
    }

    /// Stores workspace fixture bytes for the requested path.
    fn workspaceWrite(ptr: *anyopaque, request: ports.WorkspaceWriteRequest) ports.PortError!ports.WorkspaceWriteResult {
        const self: *StubRuntime = @ptrCast(@alignCast(ptr));
        self.writes += 1;
        return .{ .bytes_written = request.bytes.len };
    }

    /// Reports whether the requested workspace path exists.
    fn workspaceExists(_: *anyopaque, _: std.mem.Allocator, request: ports.WorkspaceExistsRequest) ports.PortError!ports.WorkspaceExistsResult {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const exists = std.mem.eql(u8, request.path, "build.zig") or
            std.mem.eql(u8, request.path, "build.zig.zon") or
            std.mem.eql(u8, request.path, "src") or
            std.mem.eql(u8, request.path, "src/main.zig") or
            std.mem.eql(u8, request.path, "src/util.zig") or
            std.mem.eql(u8, request.path, "tests/util_test.zig");
        return .{ .exists = exists, .kind = if (std.mem.eql(u8, request.path, "src")) .directory else .file };
    }

    /// Scans fixture workspace entries and returns matching paths.
    fn scanZigFiles(_: *anyopaque, allocator: std.mem.Allocator, _: ports.WorkspaceScanRequest) ports.PortError!ports.WorkspaceScanResult {
        const names = [_][]const u8{ "src/main.zig", "src/util.zig", "tests/util_test.zig" };
        const files = try allocator.alloc(ports.WorkspaceScanFile, names.len);
        errdefer allocator.free(files);
        for (names, 0..) |name, index| files[index] = .{ .path = try allocator.dupe(u8, name) };
        return .{ .files = files, .owns_memory = true };
    }

    /// Returns the fixture clock timestamp.
    fn now(_: *anyopaque) ports.PortError!ports.Instant {
        return .{ .unix_ms = 1_700_000_000_000, .monotonic_ms = 42 };
    }

    /// Allocates the next deterministic fixture identifier.
    fn nextId(_: *anyopaque, allocator: std.mem.Allocator, request: ports.IdRequest) ports.PortError![]const u8 {
        return std.fmt.allocPrint(allocator, "{s}-0001", .{request.prefix});
    }
};

test "project intelligence routes pure planning, events, memory, and capabilities" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var runtime = StubRuntime{};
    const context = runtime.context();

    var failing_scan = std.testing.FailingAllocator.init(arena.allocator(), .{ .fail_index = 1 });
    try std.testing.expectError(error.OutOfMemory, StubRuntime.scanZigFiles(&runtime, failing_scan.allocator(), .{}));
    const generated_id = try StubRuntime.nextId(&runtime, allocator, .{ .prefix = "project" });
    try std.testing.expectEqualStrings("project-0001", generated_id);

    const guide = (try project_intelligence.agentGuideValue(allocator, "codex", "fix failing test")).object;
    try std.testing.expectEqualStrings("zigars_agent_guide", guide.get("kind").?.string);

    const build_plan = (try project_intelligence.nextActionPlanValue(allocator, "fix compile error", "src/main.zig", null)).object;
    try std.testing.expectEqualStrings("zig_compile_error_index", build_plan.get("recommended_steps").?.array.items[0].object.get("tool").?.string);
    const profile_plan = (try project_intelligence.nextActionPlanValue(allocator, "profile flamegraph", null, null)).object;
    try std.testing.expectEqualStrings("zig_profile_plan", profile_plan.get("recommended_steps").?.array.items[0].object.get("tool").?.string);

    const events = (try project_intelligence.commandEventsValue(allocator, context, "zig_build_events", .{
        .text = "src/main.zig:1:1: error: bad\nwarning: slow\n1/2 util_test.test.run...FAIL (TestUnexpectedResult)\n2/2 util_test.test.other...OK\n1 passed; 0 skipped; 1 failed.\nStep test failed\n",
        .timeout_ms = 10,
        .kind = .build,
    })).object;
    // compiler_error, compiler_warning, test_failure, test_pass, test_summary, build_step
    try std.testing.expectEqual(@as(usize, 6), events.get("events").?.array.items.len);
    try std.testing.expectEqual(@as(i64, 1), events.get("summary").?.object.get("test_failure_count").?.integer);
    try std.testing.expectEqual(@as(i64, 1), events.get("summary").?.object.get("test_pass_count").?.integer);

    // Test accounting follows the Zig test runner's grammar. Passing tests
    // whose names contain "FAIL" or "failed", and the build runner's
    // `failed command:` line, are not failures.
    const passing = (try project_intelligence.commandEventsValue(allocator, context, "zig_test_events", .{
        .text = "1/3 names.test.FAIL token is parsed...OK\n2/3 names.test.retries a failed request...OK\n3/3 names.test.plain...OK\nAll 3 tests passed.\n",
        .timeout_ms = 10,
        .kind = .test_cmd,
    })).object;
    try std.testing.expect(passing.get("ok").?.bool);
    try std.testing.expectEqual(@as(i64, 0), passing.get("summary").?.object.get("test_failure_count").?.integer);
    try std.testing.expectEqual(@as(i64, 3), passing.get("summary").?.object.get("test_pass_count").?.integer);
    try std.testing.expectEqualStrings("runner_summary", passing.get("summary").?.object.get("test_count_source").?.string);
    for (passing.get("events").?.array.items) |event| {
        try std.testing.expect(!std.mem.eql(u8, event.object.get("event").?.string, "test_failure"));
    }

    // A real `zig build test` failure: counts come from the Build Summary
    // line, a leak is reported, and build-runner lines are not test failures.
    const build_run = (try project_intelligence.commandEventsValue(allocator, context, "zig_test_events", .{
        .text = "error: 'mixed.test.mismatch' failed:\n       expected 3, found 4\nerror: 'mixed.test.leaks' leaked 1 allocations:\nfailed command: ./.zig-cache/o/abc/test --cache-dir=./.zig-cache --seed=0x1 --listen=-\nBuild Summary: 1/3 steps succeeded (1 failed); 3/6 tests passed (1 skipped, 2 failed)\n",
        .timeout_ms = 10,
        .kind = .test_cmd,
    })).object;
    try std.testing.expect(!build_run.get("ok").?.bool);
    const build_summary = build_run.get("summary").?.object;
    try std.testing.expectEqual(@as(i64, 2), build_summary.get("test_failure_count").?.integer);
    try std.testing.expectEqual(@as(i64, 3), build_summary.get("test_pass_count").?.integer);
    try std.testing.expectEqual(@as(i64, 1), build_summary.get("test_skip_count").?.integer);
    try std.testing.expectEqual(@as(i64, 1), build_summary.get("test_leak_count").?.integer);
    try std.testing.expectEqualStrings("build_summary", build_summary.get("test_count_source").?.string);

    // Output that matches neither grammar gives zero counts that mean
    // "nothing recognised": the result says so instead of claiming confidence.
    const unrecognised = (try project_intelligence.commandEventsValue(allocator, context, "zig_test_events", .{
        .text = "something went wrong in a custom runner\nFAIL util_test\n",
        .timeout_ms = 10,
        .kind = .test_cmd,
    })).object;
    try std.testing.expectEqualStrings("low", unrecognised.get("confidence").?.string);
    try std.testing.expectEqual(@as(i64, 0), unrecognised.get("summary").?.object.get("test_failure_count").?.integer);
    try std.testing.expect(!unrecognised.get("ok").?.bool);
    const timing = (try project_intelligence.testTimingValue(allocator, "PASS util_test 12ms\nslow case 340ms\n")).object;
    try std.testing.expectEqual(@as(usize, 2), timing.get("timings").?.array.items.len);

    const memory = (try project_intelligence.projectMemoryValue(allocator, context, .{
        .content =
        \\{"category":"architecture","title":"Hex","decision":"Use typed app use cases","rationale":"boundary"}
        \\{"category":"notes","title":"Skip","decision":"Other"}
        ,
        .query = "typed",
        .category = "architecture",
        .include_builtins = true,
        .tool_name = "zigars_project_memory",
    })).object;
    try std.testing.expectEqual(@as(i64, 1), memory.get("note_count").?.integer);
    try std.testing.expect(memory.get("built_in_project_policies").?.array.items.len >= 1);

    const risk = project_intelligence.ToolRisk{
        .level = "medium",
        .mcp_read_only_hint = true,
        .writes_source = false,
        .writes_artifacts = false,
        .writes_require_apply = false,
        .preview_by_default = true,
        .mutates_lsp_state = false,
        .executes_project_code = false,
        .executes_user_command = false,
        .executes_backend = false,
    };
    const matches = (try project_intelligence.capabilityMatchValue(allocator, "semantic impact tests", 2, &.{
        .{ .name = "zigars_impact", .description = "semantic impact and test selection", .group = "validation", .group_keywords = &.{ "semantic", "tests" }, .risk = risk, .plan_kind = "read" },
        .{ .name = "zig_format", .description = "format source", .group = "editing", .group_keywords = &.{"format"}, .risk = risk, .plan_kind = "mutate" },
    })).object;
    try std.testing.expectEqualStrings("zigars_impact", matches.get("matches").?.array.items[0].object.get("tool").?.string);

    const sequence = (try project_intelligence.toolSequencePlanValue(allocator, "impact changed files", "src/main.zig")).object;
    try std.testing.expectEqualStrings("zigars_impact", sequence.get("sequence").?.array.items[0].object.get("tool").?.string);
}

test "project intelligence validates patches, impact, profiles, and patch guard through typed ports" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var runtime = StubRuntime{};
    const context = runtime.context();

    const validation = (try project_intelligence.validatePatchValue(allocator, context, .{
        .mode = "full",
        .changed_files = "src/main.zig build.zig.zon",
        .timeout_ms = 1000,
    })).object;
    try std.testing.expect(validation.get("ok").?.bool);
    try std.testing.expect(validation.get("phases").?.array.items.len >= 3);
    try std.testing.expect(validation.get("ran_full_build_test").?.bool);

    const impact = (try project_intelligence.impactValue(allocator, context, .{
        .files = "src/util.zig",
        .symbols = "run",
        .limit = 10,
    })).object;
    try std.testing.expect(impact.get("likely_tests").?.array.items.len >= 1);
    try std.testing.expect(impact.get("recommended_commands").?.array.items.len >= 1);

    const guard = (try project_intelligence.patchGuardValue(allocator, context, .{
        .patch =
        \\diff --git a/src/main.zig b/src/main.zig
        \\--- a/src/main.zig
        \\+++ b/src/main.zig
        \\diff --git a/zig-out/generated.zig b/zig-out/generated.zig
        \\--- a/zig-out/generated.zig
        \\+++ b/zig-out/generated.zig
        ,
    })).object;
    try std.testing.expect(!guard.get("safe").?.bool);
    try std.testing.expectEqual(@as(usize, 1), guard.get("violations").?.array.items.len);
}

test "project intelligence derives semantic impact and focused tests from source scans" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var runtime = StubRuntime{};
    const context = runtime.context();

    const semantic = (try project_intelligence.semanticImpactValue(allocator, context, .{
        .files = "src/util.zig",
        .symbols = "run Api",
        .limit = 20,
    })).object;
    try std.testing.expectEqualStrings("zigars_impact", semantic.get("kind").?.string);
    try std.testing.expect(semantic.get("affected_tests").?.array.items.len >= 1);
    try std.testing.expect(semantic.get("recommended_checks").?.array.items.len >= 1);

    const selected = (try project_intelligence.testSelectSemanticValue(allocator, context, .{
        .diff =
        \\diff --git a/src/util.zig b/src/util.zig
        \\--- a/src/util.zig
        \\+++ b/src/util.zig
        ,
        .symbols = "run",
        .limit = 20,
    })).object;
    try std.testing.expectEqualStrings("zig_test_select", selected.get("kind").?.string);
    try std.testing.expectEqualStrings("semantic", selected.get("mode").?.string);
    try std.testing.expect(selected.get("commands").?.array.items.len >= 1);
}

test "project intelligence snapshots handoff and decision records with preimage identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var runtime = StubRuntime{};
    const context = runtime.context();

    const snapshot = (try project_intelligence.sessionSnapshotValue(allocator, context, .{
        .kind = "zigars_session_snapshot",
        .goal = "finish ARCH-109",
        .changed_files = "src/app/usecases/validation/project_intelligence.zig",
        .diff =
        \\diff --git a/src/app/usecases/validation/project_intelligence.zig b/src/app/usecases/validation/project_intelligence.zig
        \\--- a/src/app/usecases/validation/project_intelligence.zig
        \\+++ b/src/app/usecases/validation/project_intelligence.zig
        ,
        .validation = "{\"ok\":true}",
        .last_error = null,
    })).object;
    try std.testing.expectEqualStrings("zigars_session_snapshot", snapshot.get("kind").?.string);
    try std.testing.expect(snapshot.get("profile_state").?.object.get("profile_v2_present").?.bool);

    const handoff = (try project_intelligence.handoffPackValue(allocator, context, .{
        .kind = "zigars_session_snapshot",
        .goal = "finish ARCH-109",
        .changed_files = "src/app/usecases/validation/project_intelligence.zig",
    })).object;
    try std.testing.expectEqualStrings("zigars_session_snapshot", handoff.get("kind").?.string);
    try std.testing.expect(handoff.get("handoff").?.bool);
    // The embedded snapshot keeps its kind but not the pack-level handoff echo.
    const embedded = handoff.get("snapshot").?.object;
    try std.testing.expectEqualStrings("zigars_session_snapshot", embedded.get("kind").?.string);
    try std.testing.expect(embedded.get("handoff") == null);

    const decision = (try project_intelligence.decisionRecordValue(allocator, context, .{
        .title = "Move project intelligence",
        .decision = "Use app use cases and MCP projection",
        .rationale = "ARCH-109 boundary closure",
        .apply = true,
    })).object;
    try std.testing.expect(decision.get("applied").?.bool);
    try std.testing.expect(runtime.writes >= 1);
}

test "project intelligence covers command, path, and validation projection edge cases" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var runtime = StubRuntime{};
    const context = runtime.context();

    const auto_validation = (try project_intelligence.validatePatchValue(allocator, context, .{
        .mode = "quick",
        .changed_files = null,
        .timeout_ms = 1000,
    })).object;
    try std.testing.expectEqualStrings("zigars_validate_patch", auto_validation.get("kind").?.string);
    try std.testing.expect(auto_validation.get("phases").?.array.items.len >= 2);
    try std.testing.expect(!auto_validation.get("ran_full_build_test").?.bool);

    const guard = (try project_intelligence.patchGuardValue(allocator, context, .{
        .files = "../secret src/main.zig",
    })).object;
    try std.testing.expect(!guard.get("safe").?.bool);
    try std.testing.expectEqual(@as(usize, 1), guard.get("violations").?.array.items.len);

    const fusion = (try project_intelligence.failureFusionFromCommandValue(allocator, context, .{
        .command = "check",
        .file = "src/main.zig",
        .timeout_ms = 1000,
    })).object;
    try std.testing.expectEqualStrings("zigars_failure_fusion", fusion.get("kind").?.string);
    try std.testing.expect(fusion.get("compiler") != null);
    try std.testing.expect(fusion.get("suggested_tools").?.array.items.len >= 3);

    const events = (try project_intelligence.commandEventsValue(allocator, context, "zig_test_events", .{
        .command = "test",
        .file = "tests/util_test.zig",
        .filter = "run",
        .extra_args = &.{"--summary"},
        .timeout_ms = 1000,
        .kind = .test_cmd,
    })).object;
    try std.testing.expectEqualStrings("executed_command", events.get("parsing_basis").?.string);
    try std.testing.expect(events.get("summary").?.object.get("event_count").?.integer >= 1);

    const memory_from_file = (try project_intelligence.projectMemoryValue(allocator, context, .{
        .path = project_intelligence.memory_path_default,
        .query = "hex",
        .category = "architecture",
        .limit = 2,
        .include_builtins = false,
        .tool_name = "zigars_project_memory",
    })).object;
    try std.testing.expect(memory_from_file.get("memory_available").?.bool);

    const handoff_sequence = (try project_intelligence.toolSequencePlanValue(allocator, "resume handoff", null)).object;
    try std.testing.expectEqualStrings("zigars_session_snapshot", handoff_sequence.get("sequence").?.array.items[0].object.get("tool").?.string);
    const default_sequence = (try project_intelligence.toolSequencePlanValue(allocator, "orient workspace", null)).object;
    try std.testing.expectEqualStrings("zigars_next_action", default_sequence.get("sequence").?.array.items[0].object.get("tool").?.string);
    try std.testing.expectEqualStrings("sequence", default_sequence.get("mode").?.string);
}

test "project intelligence renders validation plans, runs, and history records" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const phase_argv = validation_workflows.OwnedArgv{ .items = &.{ "zig", "build", "test" } };
    const check_argv = validation_workflows.OwnedArgv{ .items = &.{ "zig", "ast-check", "src/main.zig" } };
    var phases = [_]validation_workflows.Phase{
        .{ .id = "fmt", .kind = .command, .tool = "zig_format_check", .argv = phase_argv, .reason = "format changed source", .required = true, .risk = "medium" },
        .{ .id = "review", .kind = .tool_only, .tool = null, .argv = null, .reason = "inspect advisory evidence", .required = false, .risk = "low" },
    };
    var skipped = [_]validation_workflows.SkippedPhase{
        .{ .name = "coverage", .reason = "not requested" },
    };
    const facts = validation_workflows.OwnedStringList{ .items = &.{ "src/main.zig changed", "build.zig exists" } };
    const unknowns = validation_workflows.OwnedStringList{ .items = &.{"coverage not run"} };
    const plan = validation_workflows.PlanResult{
        .plan_id = "plan-1",
        .mode = "standard",
        .goal = "fix test",
        .facts = facts,
        .risk = .{ .changed_file_count = 2, .touches_zig_source = true, .touches_build_config = true, .touches_docs = false, .level = "high" },
        .phases = phases[0..],
        .skipped_phases = skipped[0..],
        .unknowns = unknowns,
    };

    const plan_value = (try project_intelligence.validationPlanValueFromUsecase(allocator, plan)).object;
    try std.testing.expectEqualStrings("zigars_validation_plan", plan_value.get("kind").?.string);
    try std.testing.expectEqual(@as(usize, 2), plan_value.get("phases").?.array.items.len);

    var phase_runs = [_]validation_workflows.PhaseRun{
        .{
            .name = "build_test",
            .ok = false,
            .argv = phase_argv,
            .cwd = "/repo",
            .timeout_ms = 1000,
            .outcome = .{ .result = .{
                .exit_code = 1,
                .term = .{ .exited = 1 },
                .stdout = "PASS other_test 12ms\n",
                .stderr = "src/main.zig:1:1: error: bad\n1/1 test.foo...FAIL (TestExpectedEqual)\nStep test failed\nslow case 340ms\n",
                .duration_ms = 340,
                .timed_out = false,
                .stdout_truncated = true,
                .stderr_truncated = false,
            } },
        },
        .{
            .name = "ast_check",
            .ok = false,
            .argv = check_argv,
            .cwd = "/repo",
            .timeout_ms = 1000,
            .outcome = .{ .port_error = error.Timeout },
        },
    };
    var failures = [_]validation_workflows.FailureRecord{
        .{ .phase = "build_test", .fingerprint = "src/main.zig:error:bad" },
    };
    var slow = [_]validation_workflows.SlowPhase{
        .{ .phase = "build_test", .duration_ms = 340 },
    };
    const record = validation_workflows.HistoryRecord{
        .recorded_unix_ms = 1_700_000_000_000,
        .ok = false,
        .plan_id = "plan-1",
        .phase_count = 2,
        .skipped_count = 1,
        .failures = failures[0..],
        .slow_phases = slow[0..],
    };
    const report = validation_workflows.RunReport{
        .ok = false,
        .plan = plan,
        .phases = phase_runs[0..],
        .skipped_phases = skipped[0..],
        .history_record = record,
        .history_path = ".zigars-cache/validation/history.jsonl",
        .history_applied = false,
        .requires_apply_for_history = true,
        .preimage_identity = .{ .exists = true, .bytes = 12, .sha256 = "abc" },
    };
    const run = (try project_intelligence.validationRunValue(allocator, report)).object;
    try std.testing.expectEqualStrings("zigars_validation_run", run.get("kind").?.string);
    try std.testing.expect(!run.get("ok").?.bool);
    try std.testing.expectEqual(@as(usize, 2), run.get("phases").?.array.items.len);

    var no_history_failures = [_]validation_workflows.HistoryFailure{};
    var runs = [_]validation_workflows.HistoryRun{
        .{ .raw_json = "{\"ok\":false,\"id\":1}", .ok = false, .failures = no_history_failures[0..] },
        .{ .raw_json = "not-json", .ok = true, .failures = no_history_failures[0..] },
    };
    var groups = [_]validation_workflows.FailureGroup{
        .{ .fingerprint = "src/main.zig:error:bad", .count = 2, .sample_json = "{\"phase\":\"build_test\"}" },
        .{ .fingerprint = "raw", .count = 1, .sample_json = "not-json" },
    };
    const history = validation_workflows.HistoryResult{
        .view = .runs,
        .history_available = true,
        .runs = runs[0..],
        .last_run_index = 0,
        .last_good_index = 1,
        .failure_groups = groups[0..],
    };
    const runs_value = (try project_intelligence.validationHistoryToolValue(allocator, "zigars_validation_history", history)).object;
    try std.testing.expectEqual(@as(i64, 2), runs_value.get("run_count").?.integer);

    var flakes_history = history;
    flakes_history.view = .flakes;
    const flakes = (try project_intelligence.validationHistoryToolValue(allocator, "zigars_validation_flakes", flakes_history)).object;
    try std.testing.expectEqualStrings("zigars_validation_flakes", flakes.get("kind").?.string);

    var failures_history = history;
    failures_history.view = .failures;
    const recurring = (try project_intelligence.validationHistoryToolValue(allocator, "zigars_validation_failures", failures_history)).object;
    try std.testing.expectEqual(@as(i64, 2), recurring.get("run_count").?.integer);
}

test "project intelligence covers context packs and routing fallbacks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var runtime = StubRuntime{};
    const context = runtime.context();

    const pack = (try project_intelligence.contextPackValue(allocator, context, .{
        .mode = "deep",
        .token_budget = 100_000,
    })).object;
    try std.testing.expectEqualStrings("zigars_context_pack", pack.get("kind").?.string);
    try std.testing.expectEqual(@as(i64, 50_000), pack.get("token_budget").?.integer);
    try std.testing.expect(pack.get("tests") != null);
    try std.testing.expect(pack.get("deps") != null);

    const format_plan = (try project_intelligence.nextActionPlanValue(allocator, "format touched files", null, null)).object;
    try std.testing.expectEqualStrings("zig_format_check", format_plan.get("recommended_steps").?.array.items[0].object.get("tool").?.string);
    const review_plan = (try project_intelligence.nextActionPlanValue(allocator, "review PR done", null, null)).object;
    try std.testing.expectEqualStrings("zigars_validate_patch", review_plan.get("recommended_steps").?.array.items[0].object.get("tool").?.string);
    const test_sequence = (try project_intelligence.toolSequencePlanValue(allocator, "fix failing tests", null)).object;
    try std.testing.expectEqualStrings("zig_test_events", test_sequence.get("sequence").?.array.items[0].object.get("tool").?.string);

    const phases = std.json.Array.init(allocator);
    // Not ok with no failing phase means no command ran: there is nothing to
    // rerun, so the next action is to plan phases that can run.
    const blocked = (try project_intelligence.validationNextActionValue(allocator, false, phases)).object;
    try std.testing.expectEqualStrings("no_evidence", blocked.get("status").?.string);
    try std.testing.expectEqualStrings("zigars_validation_plan", blocked.get("tool").?.string);

    var compiler_summary = std.json.ObjectMap.empty;
    try compiler_summary.put(allocator, "primary", .{ .string = "compile-primary" });
    var compiler = std.json.ObjectMap.empty;
    try compiler.put(allocator, "summary", .{ .object = compiler_summary });
    try std.testing.expectEqualStrings("compile-primary", (try project_intelligence.primaryFailureValue(allocator, .{ .object = compiler }, .null)).string);

    var failure_item = std.json.ObjectMap.empty;
    try failure_item.put(allocator, "name", .{ .string = "unit fails" });
    var failures = std.json.Array.init(allocator);
    try failures.append(.{ .object = failure_item });
    var tests_obj = std.json.ObjectMap.empty;
    try tests_obj.put(allocator, "failures", .{ .array = failures });
    const primary_from_tests = (try project_intelligence.primaryFailureValue(allocator, .{ .object = std.json.ObjectMap.empty }, .{ .object = tests_obj })).object;
    try std.testing.expectEqualStrings("unit fails", primary_from_tests.get("name").?.string);
}

test "project intelligence covers failed validation command paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var fmt_runtime = StubRuntime{ .nonzero_on = "fmt --check /repo/src/main.zig" };
    const fmt_failed = (try project_intelligence.validatePatchValue(allocator, fmt_runtime.context(), .{
        .mode = "quick",
        .changed_files = "src/main.zig",
        .timeout_ms = 1000,
        .stop_on_failure = true,
    })).object;
    try std.testing.expect(!fmt_failed.get("ok").?.bool);

    var ast_runtime = StubRuntime{ .nonzero_on = "ast-check" };
    const ast_failed = (try project_intelligence.validatePatchValue(allocator, ast_runtime.context(), .{
        .mode = "quick",
        .changed_files = "src/main.zig",
        .timeout_ms = 1000,
    })).object;
    try std.testing.expect(!ast_failed.get("ok").?.bool);

    var empty_runtime = StubRuntime{ .git_status_stdout = "" };
    const workspace_fmt = (try project_intelligence.validatePatchValue(allocator, empty_runtime.context(), .{
        .mode = "quick",
        .changed_files = null,
        .timeout_ms = 1000,
    })).object;
    try std.testing.expectEqualStrings("workspace_format_check", workspace_fmt.get("phases").?.array.items[0].object.get("name").?.string);

    var failing_workspace_runtime = StubRuntime{ .git_status_stdout = "", .nonzero_on = "fmt --check" };
    const workspace_failed = (try project_intelligence.validatePatchValue(allocator, failing_workspace_runtime.context(), .{
        .mode = "quick",
        .changed_files = null,
        .timeout_ms = 1000,
        .stop_on_failure = true,
    })).object;
    try std.testing.expect(!workspace_failed.get("ok").?.bool);

    var port_error_runtime = StubRuntime{ .command_error = error.StreamTooLong, .fail_on = "fmt" };
    const stream_limited = (try project_intelligence.validatePatchValue(allocator, port_error_runtime.context(), .{
        .mode = "quick",
        .changed_files = "src/main.zig",
        .timeout_ms = 1000,
    })).object;
    const command = stream_limited.get("phases").?.array.items[0].object.get("command").?.object;
    try std.testing.expect(command.get("output_limit_exceeded").?.bool);
    try std.testing.expect(command.get("note") != null);
}

test "project intelligence covers command construction and fallback data paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var runtime = StubRuntime{};
    const context = runtime.context();

    const build_fusion = (try project_intelligence.failureFusionFromCommandValue(allocator, context, .{
        .command = "build",
        .timeout_ms = 1000,
    })).object;
    try std.testing.expectEqualStrings("zigars_failure_fusion", build_fusion.get("kind").?.string);

    const default_fusion = (try project_intelligence.failureFusionFromCommandValue(allocator, context, .{
        .timeout_ms = 1000,
    })).object;
    try std.testing.expectEqualStrings("zigars_failure_fusion", default_fusion.get("kind").?.string);

    const fmt_events = (try project_intelligence.commandEventsValue(allocator, context, "zig_build_events", .{
        .command = "fmt-check",
        .timeout_ms = 1000,
        .kind = .build,
    })).object;
    try std.testing.expectEqualStrings("executed_command", fmt_events.get("parsing_basis").?.string);

    const empty_semantic = (try project_intelligence.semanticImpactValue(allocator, context, .{})).object;
    try std.testing.expect(empty_semantic.get("unknowns").?.array.items.len >= 1);

    const memory_array = (try project_intelligence.projectMemoryValue(allocator, context, .{
        .content =
        \\[
        \\  {"category":"architecture","title":"Array","decision":"Use JSON arrays"},
        \\  {"category":"notes","title":"Skip","decision":"Other"}
        \\]
        ,
        .category = "architecture",
        .limit = 1,
        .tool_name = "zigars_project_memory",
    })).object;
    try std.testing.expectEqual(@as(i64, 1), memory_array.get("note_count").?.integer);

    const missing_memory = (try project_intelligence.projectMemoryValue(allocator, context, .{
        .path = ".zigars/missing.jsonl",
        .limit = 10,
        .tool_name = "zigars_project_memory",
    })).object;
    try std.testing.expect(!missing_memory.get("memory_available").?.bool);
    try std.testing.expectEqual(@as(i64, 0), missing_memory.get("note_count").?.integer);
}

test "validation command suggestions quote hostile test file paths" {
    const internals = @import("project_intelligence/internals.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var hostile = std.json.ObjectMap.empty;
    try hostile.put(allocator, "file", .{ .string = "src/my dir/it's $(id).zig" });
    var plain = std.json.ObjectMap.empty;
    try plain.put(allocator, "file", .{ .string = "src/plain.zig" });
    var matches = std.json.Array.init(allocator);
    try matches.append(.{ .object = hostile });
    try matches.append(.{ .object = plain });

    var commands = std.json.Array.init(allocator);
    try internals.appendCommandsFromMatches(allocator, &commands, matches);
    try std.testing.expectEqualStrings("zig test 'src/my dir/it'\\''s $(id).zig'", commands.items[0].string);
    try std.testing.expectEqualStrings("zig test src/plain.zig", commands.items[1].string);

    var impact_commands = std.json.Array.init(allocator);
    var reasons = std.json.Array.init(allocator);
    try internals.appendCommandsForImpact(allocator, &impact_commands, &reasons, .{ .array = matches }, "changed Zig file", .null);
    try std.testing.expectEqualStrings("zig test 'src/my dir/it'\\''s $(id).zig'", impact_commands.items[0].string);
}

/// Workspace of fixed files served through the store and scanner ports, for
/// tests that need their own source tree.
const TableWorkspace = struct {
    files: []const File,

    const File = struct { path: []const u8, bytes: []const u8 };

    fn storePort(self: *TableWorkspace) ports.WorkspaceStore {
        return .{ .ptr = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn scannerPort(self: *TableWorkspace) ports.WorkspaceScanner {
        return .{ .ptr = self, .vtable = &.{ .scan_zig_files = scanZigFiles } };
    }

    fn read(ptr: *anyopaque, allocator: std.mem.Allocator, request: ports.WorkspaceReadRequest) ports.PortError!ports.WorkspaceReadResult {
        const self: *TableWorkspace = @ptrCast(@alignCast(ptr));
        for (self.files) |file| {
            if (std.mem.eql(u8, file.path, request.path)) return .{ .bytes = try allocator.dupe(u8, file.bytes), .owns_bytes = true };
        }
        return error.FileNotFound;
    }

    fn write(_: *anyopaque, _: ports.WorkspaceWriteRequest) ports.PortError!ports.WorkspaceWriteResult {
        return error.AccessDenied;
    }

    /// Lists every `.zig` source except build.zig, like the workspace scanner,
    /// up to `max_files`, and reports a cut listing the way it does.
    fn scanZigFiles(ptr: *anyopaque, allocator: std.mem.Allocator, request: ports.WorkspaceScanRequest) ports.PortError!ports.WorkspaceScanResult {
        const self: *TableWorkspace = @ptrCast(@alignCast(ptr));
        var list = std.ArrayList(ports.WorkspaceScanFile).empty;
        errdefer {
            for (list.items) |file| allocator.free(file.path);
            list.deinit(allocator);
        }
        var matched: usize = 0;
        for (self.files) |file| {
            if (!std.mem.endsWith(u8, file.path, ".zig") or std.mem.eql(u8, file.path, "build.zig")) continue;
            matched += 1;
            if (request.max_files) |max| if (list.items.len >= max) continue;
            try list.append(allocator, .{ .path = try allocator.dupe(u8, file.path) });
        }
        const kept = list.items.len;
        return .{
            .files = try list.toOwnedSlice(allocator),
            .owns_memory = true,
            .truncated = matched > kept,
            .matched_file_count = matched,
        };
    }
};

/// A multi-module project: `leaf` is imported by `mid` and `lazy`, both by
/// `core`; `core` is a named module imported by `main` and the integration
/// test; `core` itself imports the named modules `dep` and `config`.
const module_project_files = [_]TableWorkspace.File{
    .{ .path = "build.zig", .bytes =
    \\const std = @import("std");
    \\pub fn build(b: *std.Build) void {
    \\    const target = b.standardTargetOptions(.{});
    \\    const dep = b.dependency("dep", .{ .target = target });
    \\    const opts = b.addOptions();
    \\    // a comment with a ; in it
    \\    const core = b.addModule("core", .{ .root_source_file = b.path("src/core.zig"), .target = target });
    \\    core.addImport("dep", dep.module("dep"));
    \\    core.addOptions("config", opts);
    \\    const exe_mod = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target });
    \\    exe_mod.addImport("core", core);
    \\    const integ_mod = b.createModule(.{ .root_source_file = b.path("tests/integration.zig"), .target = target });
    \\    integ_mod.addImport("core", core);
    \\    const test_step = b.step("test", "Run all; tests");
    \\    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = integ_mod })).step);
    \\}
    },
    .{ .path = "src/util/leaf.zig", .bytes = "const std = @import(\"std\");\npub fn leaf() u8 {\n    return 1;\n}\ntest \"leaf value\" {\n    try std.testing.expectEqual(@as(u8, 1), leaf());\n}\n" },
    .{ .path = "src/util/mid.zig", .bytes = "const leaf = @import(\"leaf.zig\");\npub fn mid() u8 {\n    return leaf.leaf();\n}\n" },
    .{ .path = "src/util/lazy.zig", .bytes = "const leaf = @import(\"./leaf.zig\");\npub fn lazy() u8 {\n    return leaf.leaf();\n}\n" },
    .{ .path = "src/util/other.zig", .bytes = "pub fn other() u8 {\n    return 2;\n}\n" },
    .{ .path = "src/core.zig", .bytes = "const dep = @import(\"dep\");\nconst config = @import(\"config\");\nconst mid = @import(\"util/mid.zig\");\npub const other = @import(\"util/other.zig\");\npub fn run() u8 {\n    return mid.mid() + dep.value + @intFromBool(config.extra);\n}\n" },
    .{ .path = "src/main.zig", .bytes = "const core = @import(\"core\");\npub fn main() void {\n    _ = core.run();\n}\n" },
    .{ .path = "tests/integration.zig", .bytes = "const std = @import(\"std\");\nconst core = @import(\"core\");\ntest \"core integration\" {\n    try std.testing.expect(core.run() > 0);\n}\n" },
};

fn impactFiles(value: std.json.Value) !std.ArrayList([]const u8) {
    var out = std.ArrayList([]const u8).empty;
    errdefer out.deinit(std.testing.allocator);
    for (value.array.items) |item| try out.append(std.testing.allocator, item.object.get("file").?.string);
    return out;
}

fn expectFileSet(value: std.json.Value, expected: []const []const u8) !void {
    var files = try impactFiles(value);
    defer files.deinit(std.testing.allocator);
    std.mem.sort([]const u8, files.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    try std.testing.expectEqual(expected.len, files.items.len);
    for (expected, files.items) |want, got| try std.testing.expectEqualStrings(want, got);
}

fn hasCommand(value: std.json.Value, command: []const u8) bool {
    for (value.array.items) |item| {
        if (std.mem.eql(u8, item.string, command)) return true;
    }
    return false;
}

test "semantic impact follows imports transitively and reports unresolved named modules" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var runtime = StubRuntime{};
    var workspace = TableWorkspace{ .files = &module_project_files };
    var context = runtime.context();
    context.workspace_store = workspace.storePort();
    context.workspace_scanner = workspace.scannerPort();

    // leaf <- mid, lazy (direct) <- core (relative) <- main, integration (named module `core`).
    const leaf = (try project_intelligence.semanticImpactValue(allocator, context, .{ .files = "src/util/leaf.zig", .limit = 50 })).object;
    try expectFileSet(leaf.get("affected_importers").?, &.{ "src/core.zig", "src/main.zig", "src/util/lazy.zig", "src/util/mid.zig", "tests/integration.zig" });
    for (leaf.get("affected_importers").?.array.items) |item| {
        const importer = item.object;
        const file = importer.get("file").?.string;
        if (std.mem.eql(u8, file, "src/util/mid.zig") or std.mem.eql(u8, file, "src/util/lazy.zig")) {
            try std.testing.expectEqualStrings("imports_changed_file", importer.get("reason").?.string);
            try std.testing.expectEqualStrings("parser", importer.get("source").?.string);
        } else {
            try std.testing.expectEqualStrings("imports_changed_file_transitively", importer.get("reason").?.string);
            try std.testing.expect(importer.get("via") != null);
        }
        if (std.mem.eql(u8, file, "src/main.zig")) {
            try std.testing.expectEqualStrings("src/core.zig", importer.get("via").?.string);
            try std.testing.expectEqualStrings("build_file", importer.get("source").?.string);
            try std.testing.expectEqualStrings("medium", importer.get("confidence").?.string);
        }
    }
    // `dep` and `config` have no literal root in build.zig: say so, and do not
    // claim high confidence for a list that may be missing importers.
    try std.testing.expectEqualStrings("medium", leaf.get("confidence").?.string);
    try std.testing.expectEqual(@as(usize, 1), leaf.get("unknowns").?.array.items.len);
    try std.testing.expect(std.mem.indexOf(u8, leaf.get("unknowns").?.array.items[0].string, "dep, config") != null);
    const unresolved = leaf.get("unresolved_named_imports").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), unresolved.len);
    try std.testing.expectEqualStrings("dep", unresolved[0].object.get("module").?.string);
    try std.testing.expectEqualStrings("src/core.zig", unresolved[0].object.get("imported_by").?.array.items[0].string);
    // leaf itself needs no named module, so it can still be tested directly.
    try std.testing.expect(hasCommand(leaf.get("recommended_checks").?, "zig test src/util/leaf.zig"));

    // core is a module root: its importers come from build.zig, and neither it
    // nor the integration test can be compiled by `zig test <file>`.
    const core = (try project_intelligence.semanticImpactValue(allocator, context, .{ .files = "./src/core.zig", .limit = 50 })).object;
    try expectFileSet(core.get("affected_importers").?, &.{ "src/main.zig", "tests/integration.zig" });
    const checks = core.get("recommended_checks").?;
    try std.testing.expect(hasCommand(checks, "zig ast-check src/core.zig"));
    try std.testing.expect(hasCommand(checks, "zig build test"));
    try std.testing.expect(!hasCommand(checks, "zig test src/core.zig"));
    try std.testing.expect(!hasCommand(checks, "zig test tests/integration.zig"));
    try expectFileSet(core.get("build_graph_only_files").?, &.{ "src/core.zig", "tests/integration.zig" });
    const core_only = core.get("build_graph_only_files").?.array.items[0].object;
    try std.testing.expectEqualStrings("dep", core_only.get("named_imports").?.array.items[0].string);
    try std.testing.expectEqualStrings("zig build test", core_only.get("command").?.string);

    const selected = (try project_intelligence.testSelectSemanticValue(allocator, context, .{ .files = "src/core.zig", .limit = 50 })).object;
    try std.testing.expectEqualStrings("medium", selected.get("confidence").?.string);
    try std.testing.expect(!hasCommand(selected.get("commands").?, "zig test src/core.zig"));
    try std.testing.expect(!hasCommand(selected.get("commands").?, "zig test tests/integration.zig"));
    try std.testing.expect(hasCommand(selected.get("commands").?, "zig build test"));

    // A project without named modules keeps high confidence and no unknowns.
    var plain_runtime = StubRuntime{};
    const plain = (try project_intelligence.semanticImpactValue(allocator, plain_runtime.context(), .{ .files = "src/util.zig", .limit = 20 })).object;
    try std.testing.expectEqualStrings("high", plain.get("confidence").?.string);
    try std.testing.expectEqual(@as(usize, 0), plain.get("unknowns").?.array.items.len);
    try expectFileSet(plain.get("affected_importers").?, &.{ "src/main.zig", "tests/util_test.zig" });
    try std.testing.expect(hasCommand(plain.get("recommended_checks").?, "zig test src/util.zig"));
}

test "semantic impact is low confidence when the index stops at its file limit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var runtime = StubRuntime{};
    var workspace = TableWorkspace{ .files = &module_project_files };
    var context = runtime.context();
    context.workspace_store = workspace.storePort();
    context.workspace_scanner = workspace.scannerPort();

    // Two of the seven Zig files are indexed: importers in the other five
    // cannot be seen, so the list is not evidence that they are unaffected.
    const leaf = (try project_intelligence.semanticImpactValue(allocator, context, .{ .files = "src/util/leaf.zig", .limit = 2 })).object;
    try std.testing.expectEqualStrings("low", leaf.get("confidence").?.string);
    try std.testing.expect(leaf.get("inspected").?.object.get("scan_truncated").?.bool);
    var truncation: ?[]const u8 = null;
    for (leaf.get("unknowns").?.array.items) |item| {
        if (std.mem.startsWith(u8, item.string, "Semantic index truncated")) truncation = item.string;
    }
    try std.testing.expect(std.mem.indexOf(u8, truncation.?, "covers 2 of 7 workspace Zig files (limit 2)") != null);

    const selected = (try project_intelligence.testSelectSemanticValue(allocator, context, .{ .files = "src/util/leaf.zig", .limit = 2 })).object;
    try std.testing.expectEqualStrings("low", selected.get("confidence").?.string);

    // The same request with room for every file keeps its earlier confidence.
    const whole = (try project_intelligence.semanticImpactValue(allocator, context, .{ .files = "src/util/leaf.zig", .limit = 50 })).object;
    try std.testing.expectEqualStrings("medium", whole.get("confidence").?.string);
    try std.testing.expect(!whole.get("inspected").?.object.get("scan_truncated").?.bool);
}

test "untrusted test counts and durations saturate instead of crashing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var runtime = StubRuntime{};
    const context = runtime.context();
    const max_i64 = std.math.maxInt(i64);

    for ([_][]const u8{
        "All 9223372036854775808 tests passed.",
        "18446744073709551615 passed; 1 skipped; 0 failed.",
    }) |text| {
        const events = (try project_intelligence.commandEventsValue(allocator, context, "zig_test_events", .{ .text = text, .timeout_ms = 1, .kind = .test_cmd })).object;
        try std.testing.expectEqual(@as(i64, max_i64), events.get("summary").?.object.get("test_pass_count").?.integer);
        const summary = events.get("tests").?.object.get("summary").?.object;
        try std.testing.expectEqual(@as(i64, max_i64), summary.get("passed").?.integer);
        try std.testing.expectEqual(@as(i64, max_i64), summary.get("total").?.integer);
    }

    const timing = (try project_intelligence.testTimingValue(allocator, "run test 9999999999s\n+- run test huge 999999999999m\n")).object;
    const rows = timing.get("timings").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqual(@as(i64, max_i64), rows[0].object.get("duration_ns").?.integer);
    try std.testing.expectEqual(@as(i64, 9_999_999_999_000), rows[0].object.get("duration_ms").?.integer);
    try std.testing.expectEqual(@as(i64, max_i64), rows[1].object.get("duration_ns").?.integer);
    try std.testing.expectEqual(@as(i64, @intCast(std.math.maxInt(u64) / std.time.ns_per_ms)), rows[1].object.get("duration_ms").?.integer);
}

test "captured test output counts no compile errors and offers no rerun command" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var runtime = StubRuntime{};
    const context = runtime.context();

    // `zig build test` from Zig 0.17.1 over tests that compile (trimmed): the
    // build runner's per-test reports and a run step's exit are not compile
    // errors.
    const text =
        \\test
        \\+- run test 4 pass, 1 skip, 1 fail, 1 crash (7 total); 1 leaks
        \\error: 'main.test.fails' failed:
        \\       expected 3, found 4
        \\error: 'main.test.leaks' leaked 1 allocations:
        \\error: 'main.test.logs error' logged 1 errors:
        \\       [default] (err): boom
        \\error: 'main.test.crashes' terminated with signal ABRT with stderr:
        \\       thread 32592 panic: index out of bounds: index 5, len 2
        \\failed command: ./.zig-cache/o/291e/test --cache-dir=./.zig-cache --seed=0x9f7c3d6a --listen=-
        \\+- run sh failure
        \\error: process exited with code 3
        \\
        \\Build Summary: 1/4 steps succeeded (2 failed); 4/7 tests passed (1 skipped, 1 failed, 1 crashed)
        \\
    ;
    const events = (try project_intelligence.commandEventsValue(allocator, context, "zig_test_events", .{ .text = text, .timeout_ms = 1, .kind = .test_cmd })).object;
    try std.testing.expectEqual(@as(i64, 0), events.get("summary").?.object.get("compiler_error_count").?.integer);
    try std.testing.expectEqual(@as(i64, 2), events.get("summary").?.object.get("test_failure_count").?.integer);
    try std.testing.expectEqual(@as(i64, 0), events.get("compiler").?.object.get("error_count").?.integer);
    const tests = events.get("tests").?.object;
    try std.testing.expectEqual(@as(usize, 0), tests.get("rerun_commands").?.array.items.len);
    try std.testing.expect(tests.get("compile_diagnostics").?.object.get("summary").?.object.get("next_command").? == .null);
    try std.testing.expect(!events.get("ok").?.bool);
}

test "import graph resolves relative imports and literal build.zig module roots" {
    const import_graph = @import("project_intelligence/import_graph.zig");
    const allocator = std.testing.allocator;

    const resolved = (try import_graph.resolveRelative(allocator, "tests/util_test.zig", "../src/util.zig")).?;
    defer allocator.free(resolved);
    try std.testing.expectEqualStrings("src/util.zig", resolved);
    const nested = (try import_graph.resolveRelative(allocator, "src/a/b.zig", "./c/../d.zig")).?;
    defer allocator.free(nested);
    try std.testing.expectEqualStrings("src/a/d.zig", nested);
    const top = (try import_graph.resolveRelative(allocator, "main.zig", "util.zig")).?;
    defer allocator.free(top);
    try std.testing.expectEqualStrings("util.zig", top);
    try std.testing.expect(try import_graph.resolveRelative(allocator, "main.zig", "../outside.zig") == null);

    const roots = try import_graph.moduleRoots(allocator,
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const text = "addModule(\"fake\", .{ .root_source_file = b.path(\"no.zig\") });";
        \\    // const ghost = b.addModule("ghost", .{ .root_source_file = b.path("ghost.zig") });
        \\    const core = b.addModule("core", .{ .root_source_file = b.path("./src/core.zig") });
        \\    const helper = b.createModule(.{ .root_source_file = b.path("src/helper.zig") });
        \\    const computed = b.createModule(.{ .root_source_file = generated.getOutput() });
        \\    const exe = b.addExecutable(.{ .name = "app", .root_module = b.createModule(.{
        \\        .root_source_file = b.path("src/main.zig"),
        \\        .imports = &.{ .{ .name = "helper", .module = helper }, .{ .name = "gen", .module = computed } },
        \\    }) });
        \\    exe.root_module.addImport("core2", core);
        \\    exe.root_module.addImport("dep", dep.module("dep"));
        \\    _ = text;
        \\}
    );
    defer allocator.free(roots);
    try std.testing.expectEqual(@as(usize, 3), roots.len);
    try std.testing.expectEqualStrings("core", roots[0].name);
    try std.testing.expectEqualStrings("src/core.zig", roots[0].path);
    try std.testing.expectEqualStrings("core2", roots[1].name);
    try std.testing.expectEqualStrings("src/core.zig", roots[1].path);
    try std.testing.expectEqualStrings("helper", roots[2].name);
    try std.testing.expectEqualStrings("src/helper.zig", roots[2].path);
}

/// A workspace holding one project-memory file. Reads of that path return
/// `bytes` (or `read_error`, or `StreamTooLong` past the read bound); every
/// write is recorded.
const MemoryStore = struct {
    allocator: std.mem.Allocator,
    bytes: ?[]const u8 = null,
    read_error: ?ports.PortError = null,
    writes: std.ArrayList(Write) = .empty,

    const Write = struct { path: []const u8, bytes: []const u8 };

    fn port(self: *MemoryStore) ports.WorkspaceStore {
        return .{ .ptr = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn read(ptr: *anyopaque, allocator: std.mem.Allocator, request: ports.WorkspaceReadRequest) ports.PortError!ports.WorkspaceReadResult {
        const self: *MemoryStore = @ptrCast(@alignCast(ptr));
        if (!std.mem.eql(u8, request.path, project_intelligence.memory_path_default)) return error.FileNotFound;
        if (self.read_error) |err| return err;
        const bytes = self.bytes orelse return error.FileNotFound;
        if (request.max_bytes) |max| if (bytes.len > max) return error.StreamTooLong;
        return .{ .bytes = try allocator.dupe(u8, bytes), .owns_bytes = true };
    }

    fn write(ptr: *anyopaque, request: ports.WorkspaceWriteRequest) ports.PortError!ports.WorkspaceWriteResult {
        const self: *MemoryStore = @ptrCast(@alignCast(ptr));
        try self.writes.append(self.allocator, .{
            .path = try self.allocator.dupe(u8, request.path),
            .bytes = try self.allocator.dupe(u8, request.bytes),
        });
        return .{ .bytes_written = request.bytes.len };
    }
};

/// `{"title":"deep","n":` followed by `depth - 1` nested arrays around a 0
/// and the closing brackets: one record nested `depth` levels deep.
fn deepRecord(allocator: std.mem.Allocator, depth: usize) ![]u8 {
    const head = "{\"title\":\"deep\",\"decision\":\"d\",\"n\":";
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(allocator, head);
    try out.appendNTimes(allocator, '[', depth - 1);
    try out.append(allocator, '0');
    try out.appendNTimes(allocator, ']', depth - 1);
    try out.append(allocator, '}');
    return out.toOwnedSlice(allocator);
}

test "project memory skips records nested too deep to clone as malformed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var runtime = StubRuntime{};
    var store = MemoryStore{ .allocator = allocator };
    var context = runtime.context();
    context.workspace_store = store.port();

    const deep = try deepRecord(allocator, 100_000);
    const at_bound = try deepRecord(allocator, 64);
    const good = "{\"title\":\"kept\",\"decision\":\"d\"}";
    const jsonl = try std.mem.join(allocator, "\n", &.{ good, deep, at_bound });
    const array = try std.mem.concat(allocator, u8, &.{ "[", good, ",", deep, ",", at_bound, "]" });
    // The same text inline (`content`) and from the memory file.
    for ([_][]const u8{ jsonl, array }) |text| {
        for ([_]bool{ true, false }) |inline_content| {
            store.bytes = text;
            const memory = (try project_intelligence.projectMemoryValue(allocator, context, .{
                .content = if (inline_content) text else null,
                .tool_name = "zigars_project_memory",
            })).object;
            try std.testing.expectEqual(@as(i64, 1), memory.get("malformed_record_count").?.integer);
            try std.testing.expectEqual(@as(usize, 2), memory.get("notes").?.array.items.len);
        }
    }
}

test "decision record never rewrites a memory file it cannot read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var runtime = StubRuntime{};
    var store = MemoryStore{ .allocator = allocator, .read_error = error.StreamTooLong };
    var context = runtime.context();
    context.workspace_store = store.port();

    // A file over the read bound used to count as "no memory" and was
    // replaced by the one new record.
    try std.testing.expectError(error.StreamTooLong, project_intelligence.decisionRecordValue(allocator, context, .{
        .title = "new",
        .decision = "small",
        .apply = true,
    }));
    store.read_error = error.AccessDenied;
    try std.testing.expectError(error.AccessDenied, project_intelligence.decisionRecordValue(allocator, context, .{
        .title = "new",
        .decision = "small",
        .apply = true,
    }));
    try std.testing.expectEqual(@as(usize, 0), store.writes.items.len);

    // A preview reports the file as there with an unknown identity.
    store.read_error = error.StreamTooLong;
    const preview = (try project_intelligence.decisionRecordValue(allocator, context, .{ .title = "new", .decision = "small" })).object;
    const preimage = preview.get("preimage_identity").?.object;
    try std.testing.expect(preimage.get("exists").?.bool);
    try std.testing.expectEqualStrings("StreamTooLong", preimage.get("read_error").?.string);
    try std.testing.expectEqual(@as(usize, 0), store.writes.items.len);
}

test "decision record rotates a full memory file instead of dropping records" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var existing = std.ArrayList(u8).empty;
    var count: usize = 0;
    while (existing.items.len < project_intelligence.project_memory_max_bytes - 64) : (count += 1) {
        try existing.print(allocator, "{{\"id\":\"decision-{d}\",\"title\":\"record {d}\"}}\n", .{ count, count });
    }
    var runtime = StubRuntime{};
    var store = MemoryStore{ .allocator = allocator, .bytes = existing.items };
    var context = runtime.context();
    context.workspace_store = store.port();

    const result = (try project_intelligence.decisionRecordValue(allocator, context, .{
        .title = "newest",
        .decision = "kept with every earlier record",
        .apply = true,
    })).object;
    const rotation = result.get("memory_rotation").?.object;
    try std.testing.expectEqual(@as(usize, 2), store.writes.items.len);
    // The archive is written first and holds the oldest lines.
    const archive = store.writes.items[0];
    try std.testing.expectEqualStrings(".zigars/project-memory.1700000000000.jsonl", archive.path);
    try std.testing.expectEqualStrings(archive.path, rotation.get("archive_path").?.string);
    const live = store.writes.items[1];
    try std.testing.expectEqualStrings(project_intelligence.memory_path_default, live.path);
    try std.testing.expect(live.bytes.len <= project_intelligence.project_memory_retain_bytes);
    // Archive plus live file hold every earlier line, in order, then the new one.
    const last_newline = std.mem.lastIndexOfScalar(u8, live.bytes[0 .. live.bytes.len - 1], '\n').?;
    const joined = try std.mem.concat(allocator, u8, &.{ archive.bytes, live.bytes[0 .. last_newline + 1] });
    try std.testing.expectEqualStrings(existing.items, joined);
    try std.testing.expect(std.mem.indexOf(u8, live.bytes[last_newline..], "\"title\":\"newest\"") != null);
}

test "project memory searches every record and returns the newest matches" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var runtime = StubRuntime{};

    var content = std.ArrayList(u8).empty;
    for (0..150) |index| {
        try content.print(allocator, "{{\"category\":\"architecture\",\"title\":\"decision {d}\",\"decision\":\"body {d}{s}\"}}\n", .{ index, index, if (index == 149) " NEWESTKEY" else "" });
        // A torn write in the middle must not hide the records around it.
        if (index == 70) try content.appendSlice(allocator, "{\"title\":\"torn\n");
    }

    const found = (try project_intelligence.projectMemoryValue(allocator, runtime.context(), .{
        .content = content.items,
        .query = "newestkey",
        .limit = 100,
        .tool_name = "zigars_project_memory",
    })).object;
    try std.testing.expectEqual(@as(i64, 1), found.get("note_count").?.integer);
    try std.testing.expectEqualStrings("decision 149", found.get("notes").?.array.items[0].object.get("title").?.string);
    try std.testing.expectEqual(@as(i64, 150), found.get("record_count").?.integer);
    try std.testing.expectEqual(@as(i64, 1), found.get("malformed_record_count").?.integer);

    const newest = (try project_intelligence.projectMemoryValue(allocator, runtime.context(), .{
        .content = content.items,
        .limit = 3,
        .tool_name = "zigars_project_memory",
    })).object;
    const notes = newest.get("notes").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), notes.len);
    try std.testing.expectEqualStrings("decision 147", notes[0].object.get("title").?.string);
    try std.testing.expectEqualStrings("decision 149", notes[2].object.get("title").?.string);
    try std.testing.expectEqual(@as(i64, 150), newest.get("matched_count").?.integer);
}

test "timing rows read every duration unit Zig prints" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const value = (try project_intelligence.testTimingValue(allocator,
        \\test
        \\+- run test 3 pass (3 total) 3s MaxRSS:2M
        \\|  +- compile test Debug native success 12ms MaxRSS:100M
        \\+- run exe gen success 850us
        \\+- run test forms validated 45ms
        \\+- compile exe big Debug native success 2m MaxRSS:1G
        \\+- run test slow 1.5s
        \\+- run test tiny 340ns
        \\+- run test items success
    )).object;
    const rows = value.get("timings").?.array.items;
    const expected_ns = [_]i64{ 3_000_000_000, 12_000_000, 850_000, 45_000_000, 120_000_000_000, 1_500_000_000, 340 };
    try std.testing.expectEqual(expected_ns.len, rows.len);
    for (expected_ns, rows) |ns, row| {
        try std.testing.expectEqual(ns, row.object.get("duration_ns").?.integer);
        try std.testing.expectEqual(@divTrunc(ns, std.time.ns_per_ms), row.object.get("duration_ms").?.integer);
    }
}

test "a test filter without a test file is refused instead of dropped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var runtime = StubRuntime{};
    const context = runtime.context();

    try std.testing.expectError(error.FilterNeedsTestFile, project_intelligence.commandEventsValue(allocator, context, "zig_test_events", .{
        .command = "build-test",
        .filter = "parser",
        .timeout_ms = 1000,
        .kind = .test_cmd,
    }));
    try std.testing.expectError(error.FilterNeedsTestFile, project_intelligence.failureFusionFromCommandValue(allocator, context, .{
        .command = "build-test",
        .filter = "parser",
        .timeout_ms = 1000,
    }));
    try std.testing.expectEqual(@as(usize, 0), runtime.command_runs);

    // With a file the filter reaches `zig test` and the rerun command.
    const filtered = (try project_intelligence.commandEventsValue(allocator, context, "zig_test_events", .{
        .command = "test",
        .file = "src/main.zig",
        .filter = "parser one",
        .timeout_ms = 1000,
        .kind = .test_cmd,
    })).object;
    const argv = filtered.get("argv").?.array.items;
    try std.testing.expectEqualStrings("--test-filter", argv[argv.len - 2].string);
    try std.testing.expectEqualStrings("parser one", argv[argv.len - 1].string);
    const rerun = filtered.get("tests").?.object.get("rerun_commands").?.array.items[0].string;
    try std.testing.expect(std.mem.endsWith(u8, rerun, "--test-filter 'parser one'"));
}

test "failure fusion reruns the command that failed and nothing for captured text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var runtime = StubRuntime{ .nonzero_on = "build test" };
    const context = runtime.context();

    // Captured text came from no known command; guessing `zig build test`
    // would send the caller to a different command.
    const captured = (try project_intelligence.failureFusionFromCommandValue(allocator, context, .{
        .text = "src/a.zig:2:12: error: expected type 'u32', found '*const [12:0]u8'\n",
        .timeout_ms = 1000,
    })).object;
    try std.testing.expect(captured.get("rerun_command").? == .null);

    const executed = (try project_intelligence.failureFusionFromCommandValue(allocator, context, .{
        .command = "build-test",
        .extra_args = &.{"-Dtest-filter=a b"},
        .timeout_ms = 1000,
    })).object;
    try std.testing.expectEqualStrings("zig build test '-Dtest-filter=a b'", executed.get("rerun_command").?.string);
}
