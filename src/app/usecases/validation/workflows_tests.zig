//! Pins the validation workflow (plan/run/history) to its ports: phase
//! selection and risk levels, history writes gated on apply=true, command
//! failures/timeouts captured as typed phase outcomes, JSONL history append and
//! parsing, and that history reads/writes stay inside the workspace sandbox.
const std = @import("std");

const app_context = @import("../../context.zig");
const ports = @import("../../ports.zig");
const fakes = @import("../../../testing/fakes/root.zig");
const validation = @import("workflows.zig");

/// Carries test ports data across use case and port boundaries.
const TestPorts = struct {
    command: *fakes.FakeCommandRunner,
    workspace: ports.WorkspaceStore,
    clock: *fakes.FakeClockAndIds,

    /// Returns a typed context backed by this fixture or runtime state.
    fn context(self: TestPorts) app_context.ValidationContext {
        // Derive context values from one source so audit and response metadata do not diverge.
        return .{
            .workspace = .{ .root = "/repo", .cache_root = "/repo/.zigars-cache" },
            .tool_paths = .{ .zig = "zig" },
            .timeouts = .{ .command_ms = 30_000, .zls_ms = 30_000 },
            .command_runner = self.command.port(),
            .workspace_store = self.workspace,
            .clock_and_ids = self.clock.port(),
        };
    }
};

test "validation plan selects command phases and skipped build gate" {
    var command = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();

    try workspace.expectRead(.{
        .path = "src/main.zig",
        .max_bytes = 0,
        .provenance = "zigars_validation_plan path probe",
    }, "");
    try workspace.expectResolve(.{
        .path = "src/main.zig",
        .provenance = "zigars_validation_plan source phase",
    }, "src/main.zig");
    try workspace.expectRead(build_steps_read, build_with_docs_check);
    const ctx = (TestPorts{ .command = &command, .workspace = workspace.port(), .clock = &clock }).context();

    var result = try validation.plan(std.testing.allocator, ctx, .{
        .mode = "quick",
        .changed_paths = &.{ "src/main.zig", "README.md" },
        .include_semantic = false,
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("quick", result.mode);
    try std.testing.expect(result.risk.touches_zig_source);
    try std.testing.expect(result.risk.touches_docs);
    try std.testing.expectEqual(@as(usize, 5), result.phases.len);
    try std.testing.expectEqual(validation.PhaseKind.tool_only, result.phases[0].kind);
    try std.testing.expectEqualStrings("patch_guard", result.phases[0].id);
    try std.testing.expectEqualStrings("format_check", result.phases[1].id);
    try std.testing.expectEqualStrings("zig", result.phases[1].argv.?.items[0]);
    try std.testing.expectEqualStrings("docs_check", result.phases[4].id);
    try std.testing.expectEqual(@as(usize, 1), result.skipped_phases.len);
    try workspace.verify();
    try command.verify();
    try clock.verify();
}

/// The planner's read of `build.zig` to see which steps the project declares.
const build_steps_read: ports.WorkspaceReadRequest = .{
    .path = "build.zig",
    .max_bytes = 4 * 1024 * 1024,
    .provenance = "zigars_validation_plan build steps",
};

const build_with_docs_check =
    \\pub fn build(b: *std.Build) void {
    \\    const test_step = b.step("test", "Run unit tests");
    \\    const docs_check_step = b.step("docs-check", "Check generated docs");
    \\    _ = .{ test_step, docs_check_step };
    \\}
;

const build_without_docs_check =
    \\pub fn build(b: *std.Build) void {
    \\    const test_step = b.step("test", "Run unit tests");
    \\    _ = test_step;
    \\}
;

test "validation plan skips docs_check unless build.zig declares the step" {
    var command = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();

    // A project whose build has no docs-check step: a changed README must not
    // add a required phase that can only fail with "no step named".
    {
        var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
        defer workspace.deinit();
        try workspace.expectRead(build_steps_read, build_without_docs_check);
        const ctx = (TestPorts{ .command = &command, .workspace = workspace.port(), .clock = &clock }).context();
        var result = try validation.plan(std.testing.allocator, ctx, .{
            .mode = "standard",
            .changed_paths = &.{"README.md"},
            .include_semantic = false,
        });
        defer result.deinit(std.testing.allocator);

        for (result.phases) |phase| try std.testing.expect(!std.mem.eql(u8, phase.id, "docs_check"));
        var skipped_docs_check = false;
        for (result.skipped_phases) |skipped| {
            if (!std.mem.eql(u8, skipped.name, "docs_check")) continue;
            skipped_docs_check = true;
            try std.testing.expect(std.mem.indexOf(u8, skipped.reason, "declares no docs-check step") != null);
        }
        try std.testing.expect(skipped_docs_check);
        try workspace.verify();
    }

    // No build.zig at all is the same: nothing to run.
    {
        var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
        defer workspace.deinit();
        try workspace.expectReadError(build_steps_read, error.FileNotFound);
        const ctx = (TestPorts{ .command = &command, .workspace = workspace.port(), .clock = &clock }).context();
        var result = try validation.plan(std.testing.allocator, ctx, .{
            .mode = "standard",
            .changed_paths = &.{"docs/guide.md"},
            .include_semantic = false,
        });
        defer result.deinit(std.testing.allocator);
        for (result.phases) |phase| try std.testing.expect(!std.mem.eql(u8, phase.id, "docs_check"));
        try workspace.verify();
    }

    // The step is declared: the phase is planned.
    {
        var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
        defer workspace.deinit();
        try workspace.expectRead(build_steps_read, build_with_docs_check);
        const ctx = (TestPorts{ .command = &command, .workspace = workspace.port(), .clock = &clock }).context();
        var result = try validation.plan(std.testing.allocator, ctx, .{
            .mode = "standard",
            .changed_paths = &.{"README.md"},
            .include_semantic = false,
        });
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("docs_check", result.phases[result.phases.len - 1].id);
        for (result.skipped_phases) |skipped| try std.testing.expect(!std.mem.eql(u8, skipped.name, "docs_check"));
        try workspace.verify();
    }
    try command.verify();
    try clock.verify();
}

test "validation run previews skipped command phases without history write" {
    var command = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();

    try clock.pushInstant(.{ .unix_ms = 1_700_000_000_000, .monotonic_ms = 1 });
    try workspace.expectReadError(.{
        .path = validation.history_path_default,
        .max_bytes = validation.history_max_bytes,
        .provenance = "zigars_validation_run history preimage",
    }, error.FileNotFound);
    const ctx = (TestPorts{ .command = &command, .workspace = workspace.port(), .clock = &clock }).context();

    var outcome = try validation.run(std.testing.allocator, ctx, .{
        .plan = .{ .mode = "quick", .changed_paths = &.{"notes.txt"} },
        .apply = false,
    });
    defer outcome.deinit(std.testing.allocator);
    const report = outcome.ok;

    // Nothing ran, so nothing was validated: that is not a pass.
    try std.testing.expect(!report.ok);
    try std.testing.expect(report.no_evidence);
    try std.testing.expectEqual(validation.RunStatus.no_evidence, report.status());
    try std.testing.expect(!report.history_record.ok);
    try std.testing.expectEqual(validation.RunStatus.no_evidence, report.history_record.status());
    try std.testing.expectEqual(@as(usize, 0), report.history_record.failures.len);
    try std.testing.expect(!report.history_applied);
    try std.testing.expect(report.requires_apply_for_history);
    try std.testing.expectEqual(@as(usize, 0), report.phases.len);
    try std.testing.expect(report.skipped_phases.len >= 1);
    try std.testing.expectEqual(@as(usize, 0), workspace.writeCalls().len);
    try workspace.verify();
    try command.verify();
    try clock.verify();
}

test "validation run records command failure and timeout as typed phase outcomes" {
    var command = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();

    try clock.pushInstant(.{ .unix_ms = 1_700_000_000_001, .monotonic_ms = 1 });
    try workspace.expectRead(.{
        .path = "src/main.zig",
        .max_bytes = 0,
        .provenance = "zigars_validation_plan path probe",
    }, "");
    try workspace.expectResolve(.{
        .path = "src/main.zig",
        .provenance = "zigars_validation_plan source phase",
    }, "src/main.zig");
    try workspace.expectReadError(.{
        .path = validation.history_path_default,
        .max_bytes = validation.history_max_bytes,
        .provenance = "zigars_validation_run history preimage",
    }, error.FileNotFound);
    try command.expectRun(.{
        .argv = &.{ "zig", "fmt", "--check", "src/main.zig" },
        .cwd = "/repo",
        .timeout_ms = 10,
        .max_stdout_bytes = validation.command_output_limit,
        .max_stderr_bytes = validation.command_output_limit,
        .provenance = "zigars_validation_run phase",
    }, .{
        .exit_code = 1,
        .term = .{ .exited = 1 },
        .stdout = "FAIL test.format\nPASS test.other\nStep 1/1 check\nplain output\n",
        .stderr = "src/main.zig:1:1: error: bad format\nsrc/main.zig:2:1: warning: style\n",
        .duration_ms = 5,
    });
    try command.expectRunError(.{
        .argv = &.{ "zig", "ast-check", "src/main.zig" },
        .cwd = "/repo",
        .timeout_ms = 10,
        .max_stdout_bytes = validation.command_output_limit,
        .max_stderr_bytes = validation.command_output_limit,
        .provenance = "zigars_validation_run phase",
    }, error.Timeout);
    const ctx = (TestPorts{ .command = &command, .workspace = workspace.port(), .clock = &clock }).context();

    var outcome = try validation.run(std.testing.allocator, ctx, .{
        .plan = .{ .mode = "quick", .changed_paths = &.{"src/main.zig"}, .include_semantic = false },
        .apply = false,
        .timeout_ms = 10,
    });
    defer outcome.deinit(std.testing.allocator);
    const report = outcome.ok;

    try std.testing.expect(!report.ok);
    try std.testing.expectEqual(@as(usize, 2), report.phases.len);
    try std.testing.expectEqualStrings("format_check", report.phases[0].name);
    try std.testing.expect(!report.phases[0].ok);
    try std.testing.expectEqual(ports.CommandTerm{ .exited = 1 }, report.phases[0].outcome.result.term);
    try std.testing.expectEqual(error.Timeout, report.phases[1].outcome.port_error);
    try std.testing.expectEqual(@as(usize, 2), report.history_record.failures.len);
    try workspace.verify();
    try command.verify();
    try clock.verify();
}

test "validation run applies history writes through workspace port" {
    var command = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command.deinit();
    var workspace = RecordingWorkspace.init();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();

    try clock.pushInstant(.{ .unix_ms = 1_700_000_000_002, .monotonic_ms = 1 });
    const ctx = (TestPorts{ .command = &command, .workspace = workspace.port(), .clock = &clock }).context();

    var outcome = try validation.run(std.testing.allocator, ctx, .{
        .plan = .{ .mode = "quick", .changed_paths = &.{"notes.txt"} },
        .apply = true,
    });
    defer outcome.deinit(std.testing.allocator);
    const report = outcome.ok;

    try std.testing.expect(report.history_applied);
    // One read serves both the preimage identity and the append.
    try std.testing.expectEqual(@as(usize, 1), workspace.read_count);
    try std.testing.expectEqual(@as(usize, 1), workspace.write_count);
    try std.testing.expect(std.mem.indexOf(u8, workspace.last_write_bytes, "\"recorded_unix_ms\":1700000000002") != null);
    // No command phase ran, so the stored record is not a passing run.
    try std.testing.expect(std.mem.indexOf(u8, workspace.last_write_bytes, "\"ok\":false,\"status\":\"no_evidence\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, workspace.last_write_bytes, "\"ok\":true") == null);
    try command.verify();
    try clock.verify();
}

test "validation run persists command and event details for failing history records" {
    var command = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command.deinit();
    var workspace = RecordingWorkspace.init();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();

    try clock.pushInstant(.{ .unix_ms = 1_700_000_000_003, .monotonic_ms = 1 });
    // Test lines follow the Zig test runner's grammar. The second test's name
    // contains "FAIL" and the last line contains "failed": neither is a failure.
    try command.expectRun(.{
        .argv = &.{ "zig", "fmt", "--check", "src/main.zig" },
        .cwd = "/repo",
        .timeout_ms = 10,
        .max_stdout_bytes = validation.command_output_limit,
        .max_stderr_bytes = validation.command_output_limit,
        .provenance = "zigars_validation_run phase",
    }, .{
        .exit_code = 1,
        .term = .{ .exited = 1 },
        .stdout = "1/2 fmt.test.format...FAIL (TestUnexpectedResult)\n2/2 fmt.test.FAIL token is parsed...OK\n1 passed; 0 skipped; 1 failed.\nStep 1/1 check\nplain output\nfailed command: zig fmt\n",
        .stderr = "src/main.zig:1:1: error: bad format\nsrc/main.zig:2:1: warning: style\n",
        .duration_ms = 5,
    });
    const ctx = (TestPorts{ .command = &command, .workspace = workspace.port(), .clock = &clock }).context();

    var outcome = try validation.run(std.testing.allocator, ctx, .{
        .plan = .{ .mode = "quick", .changed_paths = &.{"src/main.zig"}, .include_semantic = false },
        .apply = true,
        .stop_on_failure = true,
        .timeout_ms = 10,
    });
    defer outcome.deinit(std.testing.allocator);
    const report = outcome.ok;

    try std.testing.expect(!report.ok);
    try std.testing.expect(report.history_applied);
    // The source probe and one history read.
    try std.testing.expectEqual(@as(usize, 2), workspace.read_count);
    try std.testing.expectEqual(@as(usize, 1), workspace.write_count);

    const line = std.mem.trim(u8, workspace.last_write_bytes, "\n");
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, line, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("failed", root.get("status").?.string);
    const failures = root.get("failures").?.array;
    try std.testing.expectEqual(@as(usize, 1), failures.items.len);
    // A failure points at its phase and says how to rerun it; the command's
    // output is stored once, under `phases`.
    const failure = failures.items[0].object;
    try std.testing.expectEqualStrings("format_check", failure.get("phase").?.string);
    try std.testing.expect(failure.get("command") == null);
    try std.testing.expectEqualStrings("zig fmt --check src/main.zig", failure.get("rerun_command").?.string);
    try std.testing.expectEqual(@as(usize, 4), failure.get("argv").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, line, "\"stderr\":"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, line, "\"stdout\":"));

    const phases = root.get("phases").?.array;
    try std.testing.expectEqual(@as(usize, 1), phases.items.len);
    const phase = phases.items[0].object;
    const phase_command = phase.get("command").?.object;
    try std.testing.expectEqualStrings("command", phase_command.get("kind").?.string);
    try std.testing.expectEqualStrings("format_check", phase_command.get("title").?.string);
    try std.testing.expectEqualStrings("src/main.zig:1:1: error: bad format\nsrc/main.zig:2:1: warning: style\n", phase_command.get("stderr").?.string);
    const events = phase.get("events").?.object;
    try std.testing.expectEqualStrings("validation_phase", events.get("kind").?.string);
    const event_items = events.get("events").?.array;
    try std.testing.expectEqual(@as(usize, 6), event_items.items.len);
    const event = event_items.items[0].object;
    try std.testing.expectEqualStrings("compiler_error", event.get("event").?.string);
    try std.testing.expectEqualStrings("src/main.zig:1:1: error: bad format", event.get("message").?.string);
    try std.testing.expectEqualStrings("compiler_warning", event_items.items[1].object.get("event").?.string);
    try std.testing.expectEqualStrings("test_failure", event_items.items[2].object.get("event").?.string);
    try std.testing.expectEqualStrings("test_pass", event_items.items[3].object.get("event").?.string);
    try std.testing.expectEqualStrings("test_summary", event_items.items[4].object.get("event").?.string);
    try std.testing.expectEqualStrings("build_step", event_items.items[5].object.get("event").?.string);
    // Counts are the runner's summary, not the number of lines that mention FAIL.
    const summary = events.get("summary").?.object;
    try std.testing.expectEqual(@as(i64, 1), summary.get("test_failure_count").?.integer);
    try std.testing.expectEqual(@as(i64, 1), summary.get("test_pass_count").?.integer);
    try std.testing.expectEqual(@as(i64, 1), summary.get("compiler_error_count").?.integer);
    try std.testing.expectEqualStrings("runner_summary", summary.get("test_count_source").?.string);
    try std.testing.expectEqualStrings("high", events.get("confidence").?.string);

    try command.verify();
    try clock.verify();
}

test "validation history summarizes supplied records without MCP result shapes" {
    var command = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();
    const ctx = (TestPorts{ .command = &command, .workspace = workspace.port(), .clock = &clock }).context();

    var outcome = try validation.history(std.testing.allocator, ctx, .{
        .view = .runs,
        .history_text =
        \\{"ok":false,"failures":[{"fingerprint":"src/main.zig:1:error","message":"boom"}],"slow_phases":[]}
        \\{"ok":true,"failures":[],"slow_phases":[]}
        \\
        ,
    });
    defer outcome.deinit(std.testing.allocator);
    const result = outcome.ok;

    try std.testing.expect(result.history_available);
    try std.testing.expectEqual(@as(usize, 2), result.runs.len);
    try std.testing.expectEqual(@as(?usize, 1), result.last_good_index);
    try std.testing.expectEqual(@as(usize, 1), result.failure_groups.len);
    try std.testing.expectEqualStrings("src/main.zig:1:error", result.failure_groups[0].fingerprint);
    try workspace.verify();
    try command.verify();
    try clock.verify();
}

test "validation plan covers build config goals and missing source probes" {
    var command = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();

    try workspace.expectRead(.{
        .path = "build.zig",
        .max_bytes = 0,
        .provenance = "zigars_validation_plan path probe",
    }, "");
    try workspace.expectResolve(.{
        .path = "build.zig",
        .provenance = "zigars_validation_plan source phase",
    }, "build.zig");
    try workspace.expectReadError(.{
        .path = "src/missing.zig",
        .max_bytes = 0,
        .provenance = "zigars_validation_plan path probe",
    }, error.FileNotFound);
    try workspace.expectRead(build_steps_read, build_with_docs_check);
    const ctx = (TestPorts{ .command = &command, .workspace = workspace.port(), .clock = &clock }).context();

    var result = try validation.plan(std.testing.allocator, ctx, .{
        .mode = "standard",
        .goal = "release readiness",
        .changed_paths = &.{ "build.zig", "src/missing.zig", "README.md" },
        .include_semantic = true,
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("release readiness", result.goal.?);
    try std.testing.expect(result.risk.touches_build_config);
    try std.testing.expect(result.risk.touches_docs);
    try std.testing.expectEqualStrings("high", result.risk.level);
    try std.testing.expectEqual(@as(usize, 7), result.phases.len);
    try std.testing.expectEqualStrings("semantic_impact", result.phases[0].id);
    try std.testing.expectEqualStrings("build_test", result.phases[5].id);
    try std.testing.expectEqualStrings("docs_check", result.phases[6].id);
    try std.testing.expectEqual(@as(usize, 3), result.facts.items.len);
    try workspace.verify();
    try command.verify();
    try clock.verify();
}

test "validation run returns typed history write failures" {
    var command = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command.deinit();
    var workspace = FailingWriteWorkspace{};
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();

    try clock.pushInstant(.{ .unix_ms = 1_700_000_000_004, .monotonic_ms = 1 });
    const ctx = (TestPorts{ .command = &command, .workspace = workspace.port(), .clock = &clock }).context();

    var outcome = try validation.run(std.testing.allocator, ctx, .{
        .plan = .{ .mode = "quick", .changed_paths = &.{"notes.txt"} },
        .apply = true,
        .output = "history/fail.jsonl",
    });
    defer outcome.deinit(std.testing.allocator);

    try std.testing.expect(outcome == .err);
    try std.testing.expectEqual(error.PermissionDenied, outcome.err.history_write_failed.err);
    try std.testing.expectEqualStrings("history/fail.jsonl", outcome.err.history_write_failed.path);
    try std.testing.expectEqual(@as(usize, 1), workspace.read_count);
    try std.testing.expectEqual(@as(usize, 1), workspace.write_count);
    try command.verify();
    try clock.verify();
}

test "validation run appends existing history and records slow phases" {
    var command = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command.deinit();
    var workspace = AppendHistoryWorkspace{ .existing = "old-record" };
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();

    try clock.pushInstant(.{ .unix_ms = 1_700_000_000_005, .monotonic_ms = 1 });
    try command.expectRun(.{
        .argv = &.{ "zig", "build", "test" },
        .cwd = "/repo",
        .timeout_ms = 30_000,
        .max_stdout_bytes = validation.command_output_limit,
        .max_stderr_bytes = validation.command_output_limit,
        .provenance = "zigars_validation_run phase",
    }, .{
        .stdout = "1/1 main.test.all...OK\nAll 1 tests passed.\nStep 1/1 test\n",
        .duration_ms = 1501,
    });
    const ctx = (TestPorts{ .command = &command, .workspace = workspace.port(), .clock = &clock }).context();

    var outcome = try validation.run(std.testing.allocator, ctx, .{
        .plan = .{ .mode = "standard", .changed_paths = &.{} },
        .apply = true,
        .output = "history/run.jsonl",
    });
    defer outcome.deinit(std.testing.allocator);

    const report = outcome.ok;
    try std.testing.expect(report.ok);
    try std.testing.expect(report.preimage_identity.exists);
    try std.testing.expect(report.preimage_identity.sha256 != null);
    try std.testing.expectEqual(@as(usize, 1), workspace.read_count);
    try std.testing.expectEqual(@as(usize, 1), workspace.write_count);
    try std.testing.expect(report.history_rotation == null);
    try std.testing.expect(!report.history_output_elided);
    try std.testing.expect(std.mem.startsWith(u8, workspace.last_write_bytes, "old-record\n{"));
    try std.testing.expect(std.mem.indexOf(u8, workspace.last_write_bytes, "\"ok\":true,\"status\":\"passed\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, workspace.last_write_bytes, "\"slow_phases\":[{\"phase\":\"build_test\",\"duration_ms\":1501}]") != null);
    try std.testing.expect(std.mem.indexOf(u8, workspace.last_write_bytes, "\"event\":\"test_pass\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, workspace.last_write_bytes, "\"event\":\"build_step\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, workspace.last_write_bytes, "\"test_count_source\":\"runner_summary\"") != null);
    try command.verify();
    try clock.verify();
}

test "validation run serializes port errors into applied history" {
    var command = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command.deinit();
    var workspace = RecordingWorkspace.init();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();

    try clock.pushInstant(.{ .unix_ms = 1_700_000_000_006, .monotonic_ms = 1 });
    try command.expectRunError(.{
        .argv = &.{ "zig", "fmt", "--check", "src/main.zig" },
        .cwd = "/repo",
        .timeout_ms = 10,
        .max_stdout_bytes = validation.command_output_limit,
        .max_stderr_bytes = validation.command_output_limit,
        .provenance = "zigars_validation_run phase",
    }, error.StreamTooLong);
    const ctx = (TestPorts{ .command = &command, .workspace = workspace.port(), .clock = &clock }).context();

    var outcome = try validation.run(std.testing.allocator, ctx, .{
        .plan = .{ .mode = "quick", .changed_paths = &.{"src/main.zig"}, .include_semantic = false },
        .apply = true,
        .stop_on_failure = true,
        .timeout_ms = 10,
    });
    defer outcome.deinit(std.testing.allocator);

    try std.testing.expect(!outcome.ok.ok);
    try std.testing.expect(std.mem.indexOf(u8, workspace.last_write_bytes, "\"kind\":\"command_error\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, workspace.last_write_bytes, "\"error_kind\":\"output_limit\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, workspace.last_write_bytes, "\"output_limit_exceeded\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, workspace.last_write_bytes, "\"likely_scope\":\"tool_or_backend_configuration\"") != null);
    try command.verify();
    try clock.verify();
}

test "validation history handles missing unreadable array and static text sources" {
    var command = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();
    const ctx = (TestPorts{ .command = &command, .workspace = workspace.port(), .clock = &clock }).context();

    try workspace.expectReadError(.{
        .path = "missing.jsonl",
        .max_bytes = validation.history_max_bytes,
        .provenance = "zigars_validation_history read",
    }, error.FileNotFound);
    var missing = try validation.history(std.testing.allocator, ctx, .{ .view = .flakes, .path = "missing.jsonl" });
    defer missing.deinit(std.testing.allocator);
    try std.testing.expect(!missing.ok.history_available);
    try std.testing.expectEqual(@as(usize, 0), missing.ok.runs.len);

    try workspace.expectReadError(.{
        .path = "denied.jsonl",
        .max_bytes = validation.history_max_bytes,
        .provenance = "zigars_validation_history read",
    }, error.AccessDenied);
    var denied = try validation.history(std.testing.allocator, ctx, .{ .view = .failures, .path = "denied.jsonl" });
    defer denied.deinit(std.testing.allocator);
    try std.testing.expect(denied == .err);
    try std.testing.expectEqual(error.AccessDenied, denied.err.err);

    var static_workspace = StaticHistoryWorkspace{ .bytes = "[{\"ok\":false,\"failures\":[{\"phase\":\"fmt\"}]},42,{\"ok\":true,\"failures\":[]}]" };
    const static_ctx = (TestPorts{ .command = &command, .workspace = static_workspace.port(), .clock = &clock }).context();
    var from_static = try validation.history(std.testing.allocator, static_ctx, .{ .view = .runs, .path = "history.json", .limit = 2 });
    defer from_static.deinit(std.testing.allocator);
    try std.testing.expect(from_static.ok.history_available);
    // The stray `42` is skipped and counted; both runs are returned and the
    // newest one, which passed, is the last good run.
    try std.testing.expectEqual(@as(usize, 2), from_static.ok.runs.len);
    try std.testing.expectEqual(@as(usize, 2), from_static.ok.total_runs);
    try std.testing.expectEqual(@as(usize, 1), from_static.ok.malformed_records);
    try std.testing.expectEqual(@as(?usize, 1), from_static.ok.last_run_index);
    try std.testing.expectEqual(@as(?usize, 1), from_static.ok.last_good_index);
    try std.testing.expectEqualStrings("fmt", from_static.ok.failure_groups[0].fingerprint);
    try std.testing.expectError(error.UnexpectedCall, static_workspace.port().write(.{
        .path = "history.json",
        .bytes = "{}\n",
        .provenance = "unit",
    }));

    var inline_array = try validation.history(std.testing.allocator, ctx, .{
        .view = .runs,
        .limit = 10,
        .history_text = "[{\"ok\":false,\"failures\":[{\"fingerprint\":\"a\"},{\"fingerprint\":\"a\"},{\"fingerprint\":\"b\"}]},{\"ok\":true,\"failures\":[]}]",
    });
    defer inline_array.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), inline_array.ok.runs.len);
    try std.testing.expectEqual(@as(?usize, 1), inline_array.ok.last_good_index);
    try std.testing.expectEqual(@as(usize, 2), inline_array.ok.failure_groups.len);
    try std.testing.expectEqual(@as(usize, 2), inline_array.ok.failure_groups[0].count);

    try workspace.verify();
    try command.verify();
    try clock.verify();
}

test "validation history returns the newest runs and the last run of the file" {
    var command = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();
    const ctx = (TestPorts{ .command = &command, .workspace = workspace.port(), .clock = &clock }).context();

    // The run tool appends, so the newest record is the last line.
    var outcome = try validation.history(std.testing.allocator, ctx, .{
        .view = .runs,
        .limit = 2,
        .history_text =
        \\{"recorded_unix_ms":1,"ok":true,"failures":[]}
        \\{"recorded_unix_ms":2,"ok":true,"failures":[]}
        \\{"recorded_unix_ms":3,"ok":false,"failures":[{"fingerprint":"phase:build_test"}]}
        \\{"recorded_unix_ms":4,"ok":true,"failures":[]}
        \\{"recorded_unix_ms":5,"ok":false,"failures":[{"fingerprint":"phase:format_check"}]}
        \\
        ,
    });
    defer outcome.deinit(std.testing.allocator);
    const result = outcome.ok;

    try std.testing.expectEqual(@as(usize, 2), result.runs.len);
    try std.testing.expect(std.mem.indexOf(u8, result.runs[0].raw_json, "\"recorded_unix_ms\":4") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.runs[1].raw_json, "\"recorded_unix_ms\":5") != null);
    try std.testing.expectEqual(@as(?usize, 1), result.last_run_index);
    try std.testing.expectEqual(@as(?usize, 0), result.last_good_index);
    try std.testing.expectEqual(@as(usize, 5), result.total_runs);
    try std.testing.expectEqual(@as(usize, 0), result.malformed_records);
    try std.testing.expectEqual(@as(usize, 1), result.failure_groups.len);
    try std.testing.expectEqualStrings("phase:format_check", result.failure_groups[0].fingerprint);

    // The same for a JSON array of runs.
    var from_array = try validation.history(std.testing.allocator, ctx, .{
        .view = .runs,
        .limit = 1,
        .history_text = "[{\"recorded_unix_ms\":1,\"ok\":true,\"failures\":[]},{\"recorded_unix_ms\":2,\"ok\":false,\"failures\":[]}]",
    });
    defer from_array.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), from_array.ok.runs.len);
    try std.testing.expect(std.mem.indexOf(u8, from_array.ok.runs[0].raw_json, "\"recorded_unix_ms\":2") != null);
    try std.testing.expectEqual(@as(usize, 2), from_array.ok.total_runs);
    try std.testing.expectEqual(@as(?usize, null), from_array.ok.last_good_index);
    try workspace.verify();
}

test "validation history skips and counts malformed lines" {
    var command = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();
    const ctx = (TestPorts{ .command = &command, .workspace = workspace.port(), .clock = &clock }).context();

    // A torn write in the middle, a foreign line, and a torn last line.
    var outcome = try validation.history(std.testing.allocator, ctx, .{
        .view = .runs,
        .history_text =
        \\{"recorded_unix_ms":1,"ok":true,"failures":[]}
        \\{"recorded_unix_ms":2,"ok":fal
        \\not json
        \\{"recorded_unix_ms":3,"ok":false,"failures":[{"phase":"build_test"}]}
        \\{"recorded_unix_ms":4,"ok":true,"fail
        ,
    });
    defer outcome.deinit(std.testing.allocator);
    const result = outcome.ok;

    try std.testing.expectEqual(@as(usize, 2), result.runs.len);
    try std.testing.expectEqual(@as(usize, 2), result.total_runs);
    try std.testing.expectEqual(@as(usize, 3), result.malformed_records);
    try std.testing.expectEqual(@as(?usize, 1), result.last_run_index);
    try std.testing.expect(std.mem.indexOf(u8, result.runs[1].raw_json, "\"recorded_unix_ms\":3") != null);
    try std.testing.expectEqual(@as(?usize, 0), result.last_good_index);
    try std.testing.expectEqualStrings("build_test", result.failure_groups[0].fingerprint);
    try workspace.verify();
}

test "validation history skips runs nested too deep to serialize as malformed" {
    var command = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();
    const ctx = (TestPorts{ .command = &command, .workspace = workspace.port(), .clock = &clock }).context();
    const allocator = std.testing.allocator;

    // A run whose `n` holds 100,000 nested arrays: std.json parses it, but
    // the record serializer would recurse once per level.
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(allocator);
    try deep.appendSlice(allocator, "{\"recorded_unix_ms\":2,\"ok\":true,\"failures\":[],\"n\":");
    try deep.appendNTimes(allocator, '[', 100_000);
    try deep.appendNTimes(allocator, ']', 100_000);
    try deep.append(allocator, '}');
    const first = "{\"recorded_unix_ms\":1,\"ok\":true,\"failures\":[]}";
    const last = "{\"recorded_unix_ms\":3,\"ok\":false,\"failures\":[{\"phase\":\"build_test\"}]}";
    const jsonl = try std.mem.join(allocator, "\n", &.{ first, deep.items, last });
    defer allocator.free(jsonl);
    const array = try std.mem.concat(allocator, u8, &.{ "[", first, ",", deep.items, ",", last, "]" });
    defer allocator.free(array);

    for ([_][]const u8{ jsonl, array }) |text| {
        var outcome = try validation.history(allocator, ctx, .{ .view = .runs, .history_text = text });
        defer outcome.deinit(allocator);
        const result = outcome.ok;
        try std.testing.expectEqual(@as(usize, 2), result.runs.len);
        try std.testing.expectEqual(@as(usize, 2), result.total_runs);
        try std.testing.expectEqual(@as(usize, 1), result.malformed_records);
        try std.testing.expect(std.mem.indexOf(u8, result.runs[1].raw_json, "\"recorded_unix_ms\":3") != null);
    }
    try workspace.verify();
}

/// The `zig build test` phase a standard plan with no changed files runs.
fn expectBuildTestRun(command: *fakes.FakeCommandRunner, result: ports.CommandResult) !void {
    try command.expectRun(.{
        .argv = &.{ "zig", "build", "test" },
        .cwd = "/repo",
        .timeout_ms = 30_000,
        .max_stdout_bytes = validation.command_output_limit,
        .max_stderr_bytes = validation.command_output_limit,
        .provenance = "zigars_validation_run phase",
    }, result);
}

test "validation run rotates a full history file instead of replacing it" {
    const allocator = std.testing.allocator;
    var command = fakes.FakeCommandRunner.init(allocator);
    defer command.deinit();
    var store = MemoryStore{};
    defer store.deinit();
    var clock = fakes.FakeClockAndIds.init(allocator);
    defer clock.deinit();

    // A history file filled to its bound, to the byte, with numbered records.
    const pad: [8000]u8 = @splat('x');
    const last_overhead = "{\"recorded_unix_ms\":9999999,\"ok\":true,\"failures\":[],\"pad\":\"\"}\n".len;
    const line_len = last_overhead + 4000;
    var old: std.ArrayList(u8) = .empty;
    defer old.deinit(allocator);
    var number: usize = 1_000_000;
    while (old.items.len + line_len + last_overhead <= validation.history_max_bytes) : (number += 1) {
        try old.print(allocator, "{{\"recorded_unix_ms\":{d},\"ok\":true,\"failures\":[],\"pad\":\"{s}\"}}\n", .{ number, pad[0..4000] });
    }
    const last_pad = validation.history_max_bytes - old.items.len - last_overhead;
    try old.print(allocator, "{{\"recorded_unix_ms\":9999999,\"ok\":true,\"failures\":[],\"pad\":\"{s}\"}}\n", .{pad[0..last_pad]});
    try std.testing.expectEqual(validation.history_max_bytes, old.items.len);
    try store.put(validation.history_path_default, old.items);

    try clock.pushInstant(.{ .unix_ms = 1_700_000_000_009, .monotonic_ms = 1 });
    try expectBuildTestRun(&command, .{ .stderr = "All 3 tests passed.\n", .duration_ms = 7 });
    const ctx = (TestPorts{ .command = &command, .workspace = store.port(), .clock = &clock }).context();
    var outcome = try validation.run(allocator, ctx, .{
        .plan = .{ .mode = "standard", .changed_paths = &.{} },
        .apply = true,
    });
    defer outcome.deinit(allocator);
    const report = outcome.ok;

    try std.testing.expect(report.ok);
    try std.testing.expect(report.preimage_identity.exists);
    try std.testing.expectEqual(old.items.len, report.preimage_identity.bytes);
    const rotation = report.history_rotation.?;
    try std.testing.expectEqualStrings(".zigars-cache/validation/history.1700000000009.jsonl", rotation.archive_path);

    // Every earlier record is still there: the oldest in the archive, the
    // newest in the live file ahead of the new record.
    const archive = store.find(rotation.archive_path).?.bytes;
    const live = store.find(validation.history_path_default).?.bytes;
    try std.testing.expectEqual(rotation.archived_bytes, archive.len);
    try std.testing.expectEqual(old.items.len, archive.len + rotation.retained_bytes);
    try std.testing.expect(std.mem.eql(u8, old.items[0..archive.len], archive));
    try std.testing.expect(std.mem.startsWith(u8, live, old.items[archive.len..]));
    try std.testing.expect(rotation.retained_bytes > 0);
    try std.testing.expect(live.len <= validation.history_retain_bytes);
    const new_record = live[rotation.retained_bytes..];
    try std.testing.expect(std.mem.startsWith(u8, new_record, "{\"schema_version\":1,\"recorded_unix_ms\":1700000000009,\"ok\":true,\"status\":\"passed\""));
    try std.testing.expect(std.mem.endsWith(u8, new_record, "}\n"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, new_record, "\n"));

    // The history tool reads the rotated file and its last run is this one.
    var history_outcome = try validation.history(allocator, ctx, .{ .view = .runs, .limit = 1 });
    defer history_outcome.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, history_outcome.ok.runs[0].raw_json, "\"recorded_unix_ms\":1700000000009") != null);
    try command.verify();
    try clock.verify();
}

test "validation run leaves an unreadable history file untouched" {
    const allocator = std.testing.allocator;
    var command = fakes.FakeCommandRunner.init(allocator);
    defer command.deinit();
    var store = MemoryStore{};
    defer store.deinit();
    var clock = fakes.FakeClockAndIds.init(allocator);
    defer clock.deinit();

    // One byte over the read bound, as a file written by an older version can be.
    const oversized = try allocator.alloc(u8, validation.history_max_bytes + 1);
    defer allocator.free(oversized);
    @memset(oversized, 'x');
    try store.put(validation.history_path_default, oversized);
    const ctx = (TestPorts{ .command = &command, .workspace = store.port(), .clock = &clock }).context();

    try clock.pushInstant(.{ .unix_ms = 1_700_000_000_010, .monotonic_ms = 1 });
    try expectBuildTestRun(&command, .{ .stderr = "All 3 tests passed.\n", .duration_ms = 7 });
    var too_long = try validation.run(allocator, ctx, .{
        .plan = .{ .mode = "standard", .changed_paths = &.{} },
        .apply = true,
    });
    defer too_long.deinit(allocator);
    try std.testing.expect(too_long == .err);
    try std.testing.expectEqual(error.StreamTooLong, too_long.err.history_unreadable.err);
    try std.testing.expectEqualStrings(validation.history_path_default, too_long.err.history_unreadable.path);
    try std.testing.expectEqualStrings("validation_history_unreadable", too_long.err.history_unreadable.error_info.code);
    try std.testing.expectEqual(@as(usize, 0), store.write_count);
    try std.testing.expectEqual(oversized.len, store.find(validation.history_path_default).?.bytes.len);

    // A permission error is not "no history" either.
    store.unreadable = validation.history_path_default;
    try clock.pushInstant(.{ .unix_ms = 1_700_000_000_011, .monotonic_ms = 2 });
    try expectBuildTestRun(&command, .{ .stderr = "All 3 tests passed.\n", .duration_ms = 7 });
    var denied = try validation.run(allocator, ctx, .{
        .plan = .{ .mode = "standard", .changed_paths = &.{} },
        .apply = true,
    });
    defer denied.deinit(allocator);
    try std.testing.expectEqual(error.AccessDenied, denied.err.history_unreadable.err);
    try std.testing.expectEqual(@as(usize, 0), store.write_count);

    // A preview still runs, and reports the file as present but unreadable.
    try clock.pushInstant(.{ .unix_ms = 1_700_000_000_012, .monotonic_ms = 3 });
    try expectBuildTestRun(&command, .{ .stderr = "All 3 tests passed.\n", .duration_ms = 7 });
    var preview = try validation.run(allocator, ctx, .{
        .plan = .{ .mode = "standard", .changed_paths = &.{} },
        .apply = false,
    });
    defer preview.deinit(allocator);
    try std.testing.expect(preview.ok.ok);
    try std.testing.expect(preview.ok.preimage_identity.exists);
    try std.testing.expectEqualStrings("AccessDenied", preview.ok.preimage_identity.read_error.?);
    try std.testing.expect(preview.ok.preimage_identity.sha256 == null);
    try std.testing.expectEqual(@as(usize, 0), store.write_count);
    try std.testing.expectEqual(@as(usize, 1), store.count);
    try command.verify();
    try clock.verify();
}

test "validation run stores bounded output tails when the full record cannot fit" {
    const allocator = std.testing.allocator;
    var command = fakes.FakeCommandRunner.init(allocator);
    defer command.deinit();
    var store = MemoryStore{};
    defer store.deinit();
    var clock = fakes.FakeClockAndIds.init(allocator);
    defer clock.deinit();
    try store.put("build.zig", build_with_docs_check);
    try store.put(validation.history_path_default, "{\"recorded_unix_ms\":1,\"ok\":true,\"failures\":[]}\n");

    // Two phases that each fill both streams to the capture limit: more than
    // the live file keeps after a rotation.
    const stream = try allocator.alloc(u8, validation.command_output_limit);
    defer allocator.free(stream);
    @memset(stream, 'o');
    const last_line = "\nsrc/main.zig:3:5: error: the last line survives\n";
    @memcpy(stream[stream.len - last_line.len ..], last_line);
    try expectBuildTestRun(&command, .{ .exit_code = 1, .term = .{ .exited = 1 }, .stdout = stream, .stderr = stream, .duration_ms = 3 });
    try command.expectRun(.{
        .argv = &.{ "zig", "build", "docs-check" },
        .cwd = "/repo",
        .timeout_ms = 30_000,
        .max_stdout_bytes = validation.command_output_limit,
        .max_stderr_bytes = validation.command_output_limit,
        .provenance = "zigars_validation_run phase",
    }, .{ .stdout = stream, .stderr = stream, .duration_ms = 3 });
    try clock.pushInstant(.{ .unix_ms = 1_700_000_000_013, .monotonic_ms = 1 });
    const ctx = (TestPorts{ .command = &command, .workspace = store.port(), .clock = &clock }).context();

    var outcome = try validation.run(allocator, ctx, .{
        .plan = .{ .mode = "standard", .changed_paths = &.{"README.md"}, .include_semantic = false },
        .apply = true,
    });
    defer outcome.deinit(allocator);
    const report = outcome.ok;

    try std.testing.expect(report.history_output_elided);
    try std.testing.expect(report.history_rotation == null);
    const live = store.find(validation.history_path_default).?.bytes;
    try std.testing.expect(std.mem.startsWith(u8, live, "{\"recorded_unix_ms\":1,\"ok\":true,\"failures\":[]}\n{"));
    try std.testing.expect(live.len < 256 * 1024);
    try std.testing.expect(std.mem.indexOf(u8, live, "\"output_elided\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, live, "\"stderr_byte_count\":1048576") != null);
    try std.testing.expect(std.mem.indexOf(u8, live, "\"stderr_elided_bytes\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, live, "error: the last line survives") != null);
    try std.testing.expect(std.mem.indexOf(u8, live, "\"compiler_error_count\":2") != null);
    try command.verify();
    try clock.verify();
}

const MemoryStore = @import("jsonl_log_tests.zig").MemoryStore;

const RecordingWorkspace = struct {
    read_count: usize = 0,
    write_count: usize = 0,
    last_write_path: []const u8 = "",
    last_write_bytes: []const u8 = "",
    buffer: [4096]u8 = undefined,

    /// Initializes the fixture with caller-provided state.
    fn init() RecordingWorkspace {
        return .{};
    }

    /// Returns the fixture port table used by this test context.
    fn port(self: *RecordingWorkspace) ports.WorkspaceStore {
        // Keep this logic centralized so callers observe one consistent behavior path.
        return .{
            .ptr = self,
            .vtable = &.{
                .resolve = resolve,
                .read = read,
                .write = write,
            },
        };
    }

    /// Resolves the requested path unchanged so source-phase argv stays workspace-relative.
    fn resolve(_: *anyopaque, _: std.mem.Allocator, request: ports.WorkspaceResolveRequest) ports.PortError!ports.WorkspaceResolveResult {
        return .{ .path = request.path };
    }

    /// Fixture read: empty bytes for src/main.zig (so the source probe passes),
    /// FileNotFound otherwise; counts the call.
    fn read(ptr: *anyopaque, _: std.mem.Allocator, request: ports.WorkspaceReadRequest) ports.PortError!ports.WorkspaceReadResult {
        const self: *RecordingWorkspace = @ptrCast(@alignCast(ptr));
        self.read_count += 1;
        if (std.mem.eql(u8, request.path, "src/main.zig")) return .{ .bytes = "" };
        return error.FileNotFound;
    }

    /// Fixture write: records the path and a bounded copy of the bytes so tests
    /// can assert on the serialized history line.
    fn write(ptr: *anyopaque, request: ports.WorkspaceWriteRequest) ports.PortError!ports.WorkspaceWriteResult {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const self: *RecordingWorkspace = @ptrCast(@alignCast(ptr));
        self.write_count += 1;
        self.last_write_path = request.path;
        const len = @min(self.buffer.len, request.bytes.len);
        @memcpy(self.buffer[0..len], request.bytes[0..len]);
        self.last_write_bytes = self.buffer[0..len];
        return .{ .bytes_written = request.bytes.len };
    }
};

const FailingWriteWorkspace = struct {
    read_count: usize = 0,
    write_count: usize = 0,

    /// Returns the fixture port table used by this test context.
    fn port(self: *FailingWriteWorkspace) ports.WorkspaceStore {
        // Keep this logic centralized so callers observe one consistent behavior path.
        return .{
            .ptr = self,
            .vtable = &.{
                .read = read,
                .write = write,
            },
        };
    }

    /// Fixture read: always FileNotFound (no prior history); counts the call.
    fn read(ptr: *anyopaque, _: std.mem.Allocator, _: ports.WorkspaceReadRequest) ports.PortError!ports.WorkspaceReadResult {
        const self: *FailingWriteWorkspace = @ptrCast(@alignCast(ptr));
        self.read_count += 1;
        return error.FileNotFound;
    }

    /// Fixture write: always fails with PermissionDenied to exercise the typed
    /// history-write-failure path.
    fn write(ptr: *anyopaque, _: ports.WorkspaceWriteRequest) ports.PortError!ports.WorkspaceWriteResult {
        const self: *FailingWriteWorkspace = @ptrCast(@alignCast(ptr));
        self.write_count += 1;
        return error.PermissionDenied;
    }
};

const AppendHistoryWorkspace = struct {
    existing: []const u8,
    read_count: usize = 0,
    write_count: usize = 0,
    last_write_bytes: []const u8 = "",
    buffer: [8192]u8 = undefined,

    /// Returns the fixture port table used by this test context.
    fn port(self: *AppendHistoryWorkspace) ports.WorkspaceStore {
        // Keep this logic centralized so callers observe one consistent behavior path.
        return .{
            .ptr = self,
            .vtable = &.{
                .read = read,
                .write = write,
            },
        };
    }

    /// Fixture read: always returns the canned `existing` history bytes so the
    /// run appends to prior content; counts the call.
    fn read(ptr: *anyopaque, _: std.mem.Allocator, _: ports.WorkspaceReadRequest) ports.PortError!ports.WorkspaceReadResult {
        const self: *AppendHistoryWorkspace = @ptrCast(@alignCast(ptr));
        self.read_count += 1;
        return .{ .bytes = self.existing };
    }

    /// Fixture write: records a bounded copy of the bytes (as a replacement) so
    /// the test can assert the new record was appended after the existing one.
    fn write(ptr: *anyopaque, request: ports.WorkspaceWriteRequest) ports.PortError!ports.WorkspaceWriteResult {
        const self: *AppendHistoryWorkspace = @ptrCast(@alignCast(ptr));
        self.write_count += 1;
        const len = @min(self.buffer.len, request.bytes.len);
        @memcpy(self.buffer[0..len], request.bytes[0..len]);
        self.last_write_bytes = self.buffer[0..len];
        return .{ .bytes_written = request.bytes.len, .replaced_existing = true };
    }
};

const StaticHistoryWorkspace = struct {
    bytes: []const u8,
    read_count: usize = 0,

    /// Returns the fixture port table used by this test context.
    fn port(self: *StaticHistoryWorkspace) ports.WorkspaceStore {
        // Keep this logic centralized so callers observe one consistent behavior path.
        return .{
            .ptr = self,
            .vtable = &.{
                .read = read,
                .write = write,
            },
        };
    }

    /// Fixture read: always returns the canned static history bytes (read-only
    /// history view); counts the call.
    fn read(ptr: *anyopaque, _: std.mem.Allocator, _: ports.WorkspaceReadRequest) ports.PortError!ports.WorkspaceReadResult {
        const self: *StaticHistoryWorkspace = @ptrCast(@alignCast(ptr));
        self.read_count += 1;
        return .{ .bytes = self.bytes };
    }

    /// Fixture write: asserts the history view never writes by failing the call.
    fn write(_: *anyopaque, _: ports.WorkspaceWriteRequest) ports.PortError!ports.WorkspaceWriteResult {
        return error.UnexpectedCall;
    }
};
