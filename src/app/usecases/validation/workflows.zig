//! Validation workflow state and history tracking around command/tool execution phases.
const std = @import("std");

const app_context = @import("../../context.zig");
const app_errors = @import("../../errors.zig");

// Shared validation types extracted to workflows/types.zig.
const types = @import("workflows/types.zig");
pub const schema_version = types.schema_version;
pub const history_path_default = types.history_path_default;
pub const history_max_bytes = types.history_max_bytes;
pub const history_retain_bytes = types.history_retain_bytes;
pub const command_output_limit = types.command_output_limit;
pub const RunStatus = types.RunStatus;
pub const HistoryRotation = types.HistoryRotation;
pub const PhaseKind = types.PhaseKind;
pub const OwnedStringList = types.OwnedStringList;
pub const OwnedArgv = types.OwnedArgv;
pub const Phase = types.Phase;
pub const SkippedPhase = types.SkippedPhase;
pub const Risk = types.Risk;
pub const PlanRequest = types.PlanRequest;
pub const PlanResult = types.PlanResult;
pub const RunRequest = types.RunRequest;
pub const CommandOutcome = types.CommandOutcome;
pub const CommandResult = types.CommandResult;
pub const PhaseRun = types.PhaseRun;
pub const Preimage = types.Preimage;
pub const HistoryRecord = types.HistoryRecord;
pub const FailureRecord = types.FailureRecord;
pub const SlowPhase = types.SlowPhase;
pub const RunReport = types.RunReport;
pub const WorkspaceFailure = types.WorkspaceFailure;
pub const RunFailure = types.RunFailure;
pub const RunOutcome = types.RunOutcome;
pub const HistoryView = types.HistoryView;
pub const HistoryRequest = types.HistoryRequest;
pub const HistoryRun = types.HistoryRun;
pub const HistoryFailure = types.HistoryFailure;
pub const FailureGroup = types.FailureGroup;
pub const HistoryResult = types.HistoryResult;
pub const HistoryFailureResult = types.HistoryFailureResult;
pub const HistoryOutcome = types.HistoryOutcome;

// Validation internals extracted to workflows/internals.zig.
const internals = @import("workflows/internals.zig");
const appendPhase = internals.appendPhase;
const appendSkipped = internals.appendSkipped;
const appendOwnedString = internals.appendOwnedString;
const runPhase = internals.runPhase;
const buildHistoryRecord = internals.buildHistoryRecord;
const readHistoryFile = internals.readHistoryFile;
const preimageOf = internals.preimageOf;
const appendHistory = internals.appendHistory;
const buildDeclaresStep = internals.buildDeclaresStep;
const buildSourceDeclaresStep = internals.buildSourceDeclaresStep;
const workspacePathExists = internals.workspacePathExists;
const parseHistoryRuns = internals.parseHistoryRuns;
const buildFailureGroups = internals.buildFailureGroups;
const historyLineForRun = internals.historyLineForRun;
const safeTextAlloc = internals.safeTextAlloc;
const classifyEventLine = internals.classifyEventLine;
const commandErrorKind = internals.commandErrorKind;
const isOutputLimitError = internals.isOutputLimitError;
const isTimeoutError = internals.isTimeoutError;
const serializeJsonValueAlloc = internals.serializeJsonValueAlloc;
const serializeJsonString = internals.serializeJsonString;
const phaseByName = internals.phaseByName;
const lastGoodIndex = internals.lastGoodIndex;
const normalizedTimeout = internals.normalizedTimeout;
const saturatingI64 = internals.saturatingI64;
const cloneArgv = internals.cloneArgv;
const deinitFailureRecords = internals.deinitFailureRecords;
const deinitSlowPhases = internals.deinitSlowPhases;
const deinitHistoryRuns = internals.deinitHistoryRuns;
const deinitFailureGroups = internals.deinitFailureGroups;
const freeStringItems = internals.freeStringItems;
const planId = internals.planId;

/// Builds a validation plan from changed paths, requested mode, and available workspace evidence.
pub fn plan(allocator: std.mem.Allocator, context: app_context.ValidationContext, request: PlanRequest) !PlanResult {
    var facts = std.ArrayList([]const u8).empty;
    errdefer {
        freeStringItems(allocator, facts.items);
        facts.deinit(allocator);
    }
    var phases = std.ArrayList(Phase).empty;
    errdefer {
        for (phases.items) |*item| item.deinit(allocator);
        phases.deinit(allocator);
    }
    var skipped = std.ArrayList(SkippedPhase).empty;
    errdefer {
        for (skipped.items) |*item| item.deinit(allocator);
        skipped.deinit(allocator);
    }
    var unknowns = std.ArrayList([]const u8).empty;
    errdefer {
        freeStringItems(allocator, unknowns.items);
        unknowns.deinit(allocator);
    }

    // Classify changed paths once, then derive required and skipped phases from those facts.
    var saw_zig = false;
    var saw_build = false;
    var saw_docs = false;
    for (request.changed_paths) |path| {
        if (std.mem.endsWith(u8, path, ".zig")) saw_zig = true;
        if (std.mem.eql(u8, path, "build.zig") or std.mem.eql(u8, path, "build.zig.zon")) saw_build = true;
        if (std.mem.endsWith(u8, path, ".md")) saw_docs = true;
        try appendOwnedString(allocator, &facts, path);
    }

    // Phase selection is intentionally conservative: source and build changes add hard gates.
    if (request.include_semantic) try appendPhase(allocator, &phases, .{
        .id = "semantic_impact",
        .kind = .tool_only,
        .tool = "zigars_impact",
        .reason = "Map touched files and symbols to importers, declarations, tests, and public API.",
        .required = true,
        .risk = "none",
    });
    if (request.changed_paths.len > 0) try appendPhase(allocator, &phases, .{
        .id = "patch_guard",
        .kind = .tool_only,
        .tool = "zigars_patch_guard",
        .reason = "Check workspace boundaries and generated-path policy before validating edits.",
        .required = true,
        .risk = "none",
    });
    if (saw_zig) {
        for (request.changed_paths) |path| {
            if (!std.mem.endsWith(u8, path, ".zig")) continue;
            if (!workspacePathExists(allocator, context, path)) continue;
            // Embed the workspace-resolved path in the argv (matching buildZigArgv)
            // rather than the raw caller-supplied path. The path already passed the
            // sandboxed workspacePathExists probe, so any escape was dropped above;
            // a resolve error here (e.g. OutOfMemory) propagates rather than masking.
            const resolved = try context.workspace_store.resolve(allocator, .{
                .path = path,
                .provenance = "zigars_validation_plan source phase",
            });
            defer resolved.deinit(allocator);
            try appendPhase(allocator, &phases, .{
                .id = "format_check",
                .kind = .command,
                .argv = &.{ context.tool_paths.zig, "fmt", "--check", resolved.path },
                .reason = "Touched Zig source requires formatting verification.",
                .required = true,
                .risk = "project_code",
            });
            try appendPhase(allocator, &phases, .{
                .id = "ast_check",
                .kind = .command,
                .argv = &.{ context.tool_paths.zig, "ast-check", resolved.path },
                .reason = "Touched Zig source requires compiler syntax validation.",
                .required = true,
                .risk = "project_code",
            });
        }
        try appendPhase(allocator, &phases, .{
            .id = "semantic_test_select",
            .kind = .tool_only,
            .tool = "zig_test_select",
            .reason = "Select focused tests from semantic index evidence.",
            .required = true,
            .risk = "none",
        });
    } else {
        try appendSkipped(allocator, &skipped, "source_file_checks", "No changed Zig source files were supplied.");
    }
    if (!std.mem.eql(u8, request.mode, "quick") or saw_build or request.changed_paths.len == 0) {
        try appendPhase(allocator, &phases, .{
            .id = "build_test",
            .kind = .command,
            .argv = &.{ context.tool_paths.zig, "build", "test" },
            .reason = if (saw_build) "Build configuration changed." else "Standard/full validation includes the project build test gate.",
            .required = true,
            .risk = "project_code",
        });
    } else {
        try appendSkipped(allocator, &skipped, "build_test", "quick mode skipped the project build test; do not treat this as pass evidence.");
    }
    if (saw_docs) {
        // `docs-check` is a step a project may or may not define. Planning it
        // for a project without one would add a required phase that can only
        // fail with "no step named 'docs-check'".
        if (try buildDeclaresStep(allocator, context, "docs-check")) {
            try appendPhase(allocator, &phases, .{
                .id = "docs_check",
                .kind = .command,
                .argv = &.{ context.tool_paths.zig, "build", "docs-check" },
                .reason = "Product documentation changed and build.zig declares a docs-check step.",
                .required = true,
                .risk = "project_code",
            });
        } else {
            try appendSkipped(allocator, &skipped, "docs_check", "Documentation changed, but build.zig declares no docs-check step (b.step(\"docs-check\", ...)); no documentation check was planned.");
        }
    }
    if (request.changed_paths.len == 0) try appendOwnedString(allocator, &unknowns, "No changed_files or diff were supplied; plan uses workspace-level fallback checks.");

    // Convert working lists into owned slices only after all phase decisions have succeeded.
    const facts_items = try facts.toOwnedSlice(allocator);
    errdefer {
        freeStringItems(allocator, facts_items);
        allocator.free(facts_items);
    }
    const phase_items = try phases.toOwnedSlice(allocator);
    errdefer {
        for (phase_items) |*phase| phase.deinit(allocator);
        allocator.free(phase_items);
    }
    const skipped_items = try skipped.toOwnedSlice(allocator);
    errdefer {
        for (skipped_items) |*item| item.deinit(allocator);
        allocator.free(skipped_items);
    }
    const unknown_items = try unknowns.toOwnedSlice(allocator);
    errdefer {
        freeStringItems(allocator, unknown_items);
        allocator.free(unknown_items);
    }
    const mode = try allocator.dupe(u8, request.mode);
    errdefer allocator.free(mode);
    const goal = if (request.goal) |goal_value| try allocator.dupe(u8, goal_value) else null;
    errdefer if (goal) |goal_value| allocator.free(goal_value);
    const plan_id = try planId(allocator, request.changed_paths, request.mode);

    return .{
        .plan_id = plan_id,
        .mode = mode,
        .goal = goal,
        .facts = .{ .items = facts_items },
        .risk = .{
            .changed_file_count = request.changed_paths.len,
            .touches_zig_source = saw_zig,
            .touches_build_config = saw_build,
            .touches_docs = saw_docs,
            .level = if (saw_build) "high" else if (saw_zig) "medium" else "low",
        },
        .phases = phase_items,
        .skipped_phases = skipped_items,
        .unknowns = .{ .items = unknown_items },
    };
}

/// Plans then executes the command phases (tool-only phases are recorded as
/// skipped), building a history record and a preimage of the history file. A
/// run in which no command phase ran is `no_evidence`, not a pass. The JSONL
/// history is appended only when request.apply is true. The append never
/// drops earlier records: a history file that exists but cannot be read is
/// left untouched (typed `history_unreadable` failure), and a file that would
/// outgrow its bound is rotated into an archive file. A write failure returns
/// a typed RunFailure rather than throwing. Returns an allocator-owned
/// RunOutcome the caller must deinit.
pub fn run(allocator: std.mem.Allocator, context: app_context.ValidationContext, request: RunRequest) !RunOutcome {
    var planned = try plan(allocator, context, request.plan);
    errdefer planned.deinit(allocator);

    // Accumulate owned phase results separately from skipped tool-only phases so
    // failures can still produce a complete history record.
    var phases = std.ArrayList(PhaseRun).empty;
    errdefer {
        for (phases.items) |*item| item.deinit(allocator);
        phases.deinit(allocator);
    }
    var skipped = std.ArrayList(SkippedPhase).empty;
    errdefer {
        for (skipped.items) |*item| item.deinit(allocator);
        skipped.deinit(allocator);
    }

    var ok = true;
    var executed_count: usize = 0;
    const timeout_ms = request.timeout_ms orelse normalizedTimeout(context.timeouts.command_ms);
    for (planned.phases) |phase_item| {
        if (phase_item.kind == .tool_only) {
            try appendSkipped(allocator, &skipped, phase_item.id, "Validation runner executes command phases only; call the named tool separately for read-only evidence.");
            continue;
        }
        const argv = phase_item.argv.?.items;
        executed_count += 1;
        var phase_run = try runPhase(allocator, context, phase_item.id, argv, timeout_ms);
        errdefer phase_run.deinit(allocator);
        if (!phase_run.ok) ok = false;
        try phases.append(allocator, phase_run);
        if (!phase_run.ok and request.stop_on_failure) break;
    }
    // Zero executed commands prove nothing about the workspace, so the run is
    // not a pass and its history record must not read as one.
    const no_evidence = executed_count == 0;
    if (no_evidence) {
        ok = false;
        try appendSkipped(allocator, &skipped, "commands", "No command phases were selected by the validation plan; nothing was validated.");
    }

    const instant = try context.clock_and_ids.now();
    var history_record = try buildHistoryRecord(allocator, instant.unix_ms, planned.plan_id, ok, phases.items, skipped.items);
    errdefer history_record.deinit(allocator);
    // One read serves the preimage identity and the append, so the bytes that
    // are hashed are the bytes that are kept.
    var existing = try readHistoryFile(allocator, context, request.output);
    defer existing.deinit(allocator);
    var preimage = try preimageOf(allocator, existing);
    errdefer preimage.deinit(allocator);

    var rotation: ?HistoryRotation = null;
    errdefer if (rotation) |*rotated| rotated.deinit(allocator);
    var output_elided = false;
    if (request.apply) {
        switch (try appendHistory(allocator, context, request.output, existing, instant.unix_ms, history_record, phases.items, skipped.items)) {
            .written => |written| {
                rotation = written.rotation;
                output_elided = written.output_elided;
            },
            .failed => |failure| {
                // This early return returns a typed failure (not an error), so the
                // errdefers above will not fire; free everything accumulated so far
                // by hand before returning the RunFailure.
                preimage.deinit(allocator);
                history_record.deinit(allocator);
                for (phases.items) |*item| item.deinit(allocator);
                phases.deinit(allocator);
                for (skipped.items) |*item| item.deinit(allocator);
                skipped.deinit(allocator);
                planned.deinit(allocator);
                return .{ .err = failure };
            },
        }
    }

    const phase_runs = try phases.toOwnedSlice(allocator);
    errdefer {
        for (phase_runs) |*phase| phase.deinit(allocator);
        allocator.free(phase_runs);
    }
    const skipped_runs = try skipped.toOwnedSlice(allocator);
    errdefer {
        for (skipped_runs) |*item| item.deinit(allocator);
        allocator.free(skipped_runs);
    }
    const history_path = try allocator.dupe(u8, request.output);
    errdefer allocator.free(history_path);

    return .{ .ok = .{
        .ok = ok,
        .no_evidence = no_evidence,
        .plan = planned,
        .phases = phase_runs,
        .skipped_phases = skipped_runs,
        .history_record = history_record,
        .history_path = history_path,
        .history_applied = request.apply,
        .requires_apply_for_history = !request.apply,
        .preimage_identity = preimage,
        .history_rotation = rotation,
        .history_output_elided = output_elided,
    } };
}

/// Loads validation history from inline text or the history file (a missing file
/// is reported as history_available=false, not an error; other read failures
/// return a typed err), returns the newest `limit` runs in file order, and
/// derives failure groups from them for the requested view. A line that is not
/// a JSON object is skipped and counted in `malformed_records`. Returns an
/// allocator-owned HistoryOutcome to deinit.
pub fn history(allocator: std.mem.Allocator, context: app_context.ValidationContext, request: HistoryRequest) !HistoryOutcome {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const limit = @max(@as(usize, 1), request.limit);
    var text: ?[]const u8 = request.history_text;
    var owned_text: ?[]const u8 = null;
    defer if (owned_text) |bytes| allocator.free(bytes);

    var unavailable = false;
    if (text == null) {
        const read_result = context.workspace_store.read(allocator, .{
            .path = request.path,
            .max_bytes = history_max_bytes,
            .provenance = "zigars_validation_history read",
        }) catch |err| {
            switch (err) {
                error.FileNotFound, error.NotFound => {
                    unavailable = true;
                    text = "";
                },
                else => return .{ .err = .{
                    .error_info = app_errors.toolFailure(
                        "validation_workflow",
                        "read_history",
                        "validation_history_read_failed",
                        @errorName(err),
                        "Pass inline history records or choose a readable validation history path.",
                    ),
                    .err = err,
                    .path = request.path,
                } },
            }
            return .{ .ok = .{
                .view = request.view,
                .history_available = !unavailable,
                .runs = try allocator.alloc(HistoryRun, 0),
                .last_run_index = null,
                .last_good_index = null,
                .failure_groups = try allocator.alloc(FailureGroup, 0),
            } };
        };
        if (read_result.owns_bytes) {
            owned_text = read_result.bytes;
            text = read_result.bytes;
        } else {
            owned_text = try allocator.dupe(u8, read_result.bytes);
            text = owned_text;
        }
    }

    const parsed = try parseHistoryRuns(allocator, text orelse "", limit);
    const runs = parsed.runs;
    errdefer deinitHistoryRuns(allocator, runs);
    const groups = try buildFailureGroups(allocator, runs);
    errdefer deinitFailureGroups(allocator, groups);
    return .{
        .ok = .{
            .view = request.view,
            .history_available = !unavailable,
            .runs = runs,
            // `runs` ends with the newest record of the source.
            .last_run_index = if (runs.len == 0) null else runs.len - 1,
            .last_good_index = lastGoodIndex(runs),
            .failure_groups = groups,
            .total_runs = parsed.total,
            .malformed_records = parsed.malformed,
        },
    };
}

test "validation workflow private classifiers serializers and cleanup helpers cover edge cases" {
    const allocator = std.testing.allocator;

    const invalid_single = [_]u8{ 0xff, 'x' };
    var lossy_single = try safeTextAlloc(allocator, invalid_single[0..]);
    defer lossy_single.deinit(allocator);
    try std.testing.expect(lossy_single.invalid_utf8);
    try std.testing.expectEqualStrings("utf-8-lossy", lossy_single.encoding);

    const invalid_truncated = [_]u8{ 0xe2, 0x82 };
    var lossy_truncated = try safeTextAlloc(allocator, invalid_truncated[0..]);
    defer lossy_truncated.deinit(allocator);
    try std.testing.expect(lossy_truncated.invalid_utf8);
    try std.testing.expect(std.mem.indexOf(u8, lossy_truncated.text, &std.unicode.replacement_character_utf8) != null);

    try std.testing.expectEqualStrings("compiler_error", classifyEventLine("error: root cause"));
    try std.testing.expectEqualStrings("compiler_warning", classifyEventLine("src/main.zig:2:1: warning: style"));
    // Test events follow the Zig test runner's grammar, not substrings.
    try std.testing.expectEqualStrings("test_failure", classifyEventLine("3/6 mixed.test.returns error...FAIL (Boom)"));
    try std.testing.expectEqualStrings("test_failure", classifyEventLine("error: 'mixed.test.mismatch' failed:"));
    try std.testing.expectEqualStrings("test_pass", classifyEventLine("1/6 mixed.test.passes...OK"));
    try std.testing.expectEqualStrings("test_pass", classifyEventLine("1/2 main.test.FAIL token is parsed...OK"));
    try std.testing.expectEqualStrings("test_summary", classifyEventLine("All 6 tests passed."));
    try std.testing.expectEqualStrings("output", classifyEventLine("failed command: ./.zig-cache/o/abc/test --listen=-"));
    try std.testing.expectEqualStrings("output", classifyEventLine("FAIL test.case"));
    try std.testing.expectEqualStrings("output", classifyEventLine("passed 12 tests"));
    try std.testing.expectEqualStrings("build_step", classifyEventLine("Step 1/2"));
    try std.testing.expectEqualStrings("output", classifyEventLine("plain output"));

    try std.testing.expect(buildSourceDeclaresStep("const s = b.step(\"docs-check\", \"Check docs\");", "docs-check"));
    try std.testing.expect(buildSourceDeclaresStep("const s = b.step(\n    \"docs-check\",\n    \"Check docs\",\n);", "docs-check"));
    try std.testing.expect(!buildSourceDeclaresStep("const s = b.step(\"docs-check-all\", \"x\");", "docs-check"));
    try std.testing.expect(!buildSourceDeclaresStep("// const s = b.step(\"docs-check\", \"x\");", "docs-check"));
    try std.testing.expect(!buildSourceDeclaresStep("const s = b.step(\"test\", \"Run tests\");", "docs-check"));

    try std.testing.expectEqualStrings("timeout", commandErrorKind(error.RequestTimeout));
    try std.testing.expectEqualStrings("output_limit", commandErrorKind(error.OutputLimitExceeded));
    try std.testing.expectEqualStrings("executable_not_found", commandErrorKind(error.NotFound));
    try std.testing.expectEqualStrings("permission", commandErrorKind(error.AccessDenied));
    try std.testing.expectEqualStrings("execution", commandErrorKind(error.UnexpectedCall));
    try std.testing.expect(isOutputLimitError(error.StreamTooLong));
    try std.testing.expect(isTimeoutError(error.Timeout));
    try std.testing.expectEqual(@as(i64, std.math.maxInt(i64)), saturatingI64(std.math.maxInt(u64)));
    try std.testing.expect(phaseByName(&.{}, "missing") == null);

    var escaped: std.ArrayList(u8) = .empty;
    defer escaped.deinit(allocator);
    try serializeJsonString(allocator, &escaped, "\"\\\n\r\t\x08\x0c\x01");
    try std.testing.expectEqualStrings("\"\\\"\\\\\\n\\r\\t\\b\\f\\u0001\"", escaped.items);

    const number_json = try serializeJsonValueAlloc(allocator, .{ .number_string = "1e3" });
    defer allocator.free(number_json);
    try std.testing.expectEqualStrings("1e3", number_json);

    const float_json = try serializeJsonValueAlloc(allocator, .{ .float = 1.25 });
    defer allocator.free(float_json);
    try std.testing.expect(std.mem.startsWith(u8, float_json, "1.25"));

    const null_json = try serializeJsonValueAlloc(allocator, .null);
    defer allocator.free(null_json);
    try std.testing.expectEqualStrings("null", null_json);

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, "{\"a\":[null,true,1,\"x\"]}", .{});
    defer parsed.deinit();
    const object_json = try serializeJsonValueAlloc(allocator, parsed.value);
    defer allocator.free(object_json);
    try std.testing.expect(std.mem.indexOf(u8, object_json, "\"a\"") != null);

    var failure_records = try allocator.alloc(FailureRecord, 1);
    failure_records[0] = .{
        .phase = try allocator.dupe(u8, "fmt"),
        .fingerprint = try allocator.dupe(u8, "phase:fmt"),
    };
    deinitFailureRecords(allocator, failure_records);

    var slow_phases = try allocator.alloc(SlowPhase, 1);
    slow_phases[0] = .{
        .phase = try allocator.dupe(u8, "build"),
        .duration_ms = 1200,
    };
    deinitSlowPhases(allocator, slow_phases);

    var history_failures = try allocator.alloc(HistoryFailure, 1);
    history_failures[0] = .{
        .fingerprint = try allocator.dupe(u8, "fingerprint"),
        .sample_json = try allocator.dupe(u8, "{}"),
    };
    var history_runs = try allocator.alloc(HistoryRun, 1);
    history_runs[0] = .{
        .raw_json = try allocator.dupe(u8, "{}"),
        .ok = false,
        .failures = history_failures,
    };
    deinitHistoryRuns(allocator, history_runs);

    var groups = try allocator.alloc(FailureGroup, 1);
    groups[0] = .{
        .fingerprint = try allocator.dupe(u8, "group"),
        .count = 1,
        .sample_json = try allocator.dupe(u8, "{}"),
    };
    deinitFailureGroups(allocator, groups);

    const strings = try allocator.alloc([]const u8, 2);
    strings[0] = try allocator.dupe(u8, "one");
    strings[1] = try allocator.dupe(u8, "two");
    freeStringItems(allocator, strings);
    allocator.free(strings);
}

test "validation workflow consumes owned workspace reads" {
    const fakes = @import("../../../testing/fakes/root.zig");
    const allocator = std.testing.allocator;

    var command = fakes.FakeCommandRunner.init(allocator);
    defer command.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(allocator);
    defer clock.deinit();
    const context = app_context.ValidationContext{
        .workspace = .{ .root = "/repo", .cache_root = "/repo/.zigars-cache" },
        .tool_paths = .{ .zig = "zig" },
        .timeouts = .{ .command_ms = 30_000, .zls_ms = 30_000 },
        .command_runner = command.port(),
        .workspace_store = workspace.port(),
        .clock_and_ids = clock.port(),
    };

    try workspace.expectRead(.{
        .path = "history.jsonl",
        .max_bytes = history_max_bytes,
        .provenance = "zigars_validation_history read",
    }, "{\"ok\":true,\"failures\":[]}\n");
    var from_file = try history(allocator, context, .{ .view = .runs, .path = "history.jsonl" });
    defer from_file.deinit(allocator);
    try std.testing.expect(from_file.ok.history_available);
    try std.testing.expectEqual(@as(?usize, 0), from_file.ok.last_good_index);

    try workspace.expectRead(.{
        .path = "history.jsonl",
        .max_bytes = history_max_bytes,
        .provenance = "zigars_validation_run history preimage",
    }, "old\n");
    var existing = try readHistoryFile(allocator, context, "history.jsonl");
    defer existing.deinit(allocator);
    try std.testing.expectEqualStrings("old\n", existing.bytes());
    var preimage = try preimageOf(allocator, existing);
    defer preimage.deinit(allocator);
    try std.testing.expect(preimage.exists);
    try std.testing.expectEqual(@as(usize, 4), preimage.bytes);
    try std.testing.expect(preimage.read_error == null);

    // A file that is there but cannot be read has an unknown identity; it is
    // not reported as absent.
    try workspace.expectReadError(.{
        .path = "history.jsonl",
        .max_bytes = history_max_bytes,
        .provenance = "zigars_validation_run history preimage",
    }, error.StreamTooLong);
    var oversized = try readHistoryFile(allocator, context, "history.jsonl");
    defer oversized.deinit(allocator);
    var oversized_preimage = try preimageOf(allocator, oversized);
    defer oversized_preimage.deinit(allocator);
    try std.testing.expect(oversized_preimage.exists);
    try std.testing.expectEqualStrings("StreamTooLong", oversized_preimage.read_error.?);
    try std.testing.expect(oversized_preimage.sha256 == null);

    try workspace.verify();
    try command.verify();
    try clock.verify();
}

test "plan embeds the workspace-resolved changed path in source-phase argv" {
    const fakes = @import("../../../testing/fakes/root.zig");
    const allocator = std.testing.allocator;

    var command = fakes.FakeCommandRunner.init(allocator);
    defer command.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(allocator);
    defer workspace.deinit();
    var clock = fakes.FakeClockAndIds.init(allocator);
    defer clock.deinit();

    // The probe accepts the raw caller path; resolve returns a different value to
    // prove the resolved path (not the raw input) is what lands in the argv.
    try workspace.expectRead(.{
        .path = "src/main.zig",
        .max_bytes = 0,
        .provenance = "zigars_validation_plan path probe",
    }, "");
    try workspace.expectResolve(.{
        .path = "src/main.zig",
        .provenance = "zigars_validation_plan source phase",
    }, "resolved/main.zig");

    const context = app_context.ValidationContext{
        .workspace = .{ .root = "/repo", .cache_root = "/repo/.zigars-cache" },
        .tool_paths = .{ .zig = "zig" },
        .timeouts = .{ .command_ms = 30_000, .zls_ms = 30_000 },
        .command_runner = command.port(),
        .workspace_store = workspace.port(),
        .clock_and_ids = clock.port(),
    };

    var result = try plan(allocator, context, .{
        .mode = "quick",
        .changed_paths = &.{"src/main.zig"},
        .include_semantic = false,
    });
    defer result.deinit(allocator);

    var saw_format = false;
    var saw_ast = false;
    for (result.phases) |phase| {
        const argv = phase.argv orelse continue;
        if (std.mem.eql(u8, phase.id, "format_check")) {
            saw_format = true;
            try std.testing.expectEqual(@as(usize, 4), argv.items.len);
            try std.testing.expectEqualStrings("resolved/main.zig", argv.items[3]);
        } else if (std.mem.eql(u8, phase.id, "ast_check")) {
            saw_ast = true;
            try std.testing.expectEqual(@as(usize, 3), argv.items.len);
            try std.testing.expectEqualStrings("resolved/main.zig", argv.items[2]);
        }
    }
    try std.testing.expect(saw_format);
    try std.testing.expect(saw_ast);

    try workspace.verify();
}

test "validation workflow cleans partial allocations across planning running and history helpers" {
    const fakes = @import("../../../testing/fakes/root.zig");
    var fail_index: usize = 0;
    while (fail_index < 192) : (fail_index += 1) {
        {
            var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer backing.deinit();
            var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
            const allocator = failing.allocator();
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
            const context = app_context.ValidationContext{
                .workspace = .{ .root = "/repo", .cache_root = "/repo/.zigars-cache" },
                .tool_paths = .{ .zig = "zig" },
                .timeouts = .{ .command_ms = 30_000, .zls_ms = 30_000 },
                .command_runner = command.port(),
                .workspace_store = workspace.port(),
                .clock_and_ids = clock.port(),
            };
            if (plan(allocator, context, .{
                .mode = "standard",
                .goal = "release",
                .changed_paths = &.{ "src/main.zig", "build.zig.zon", "README.md" },
                .include_semantic = true,
            })) |result| {
                var owned = result;
                owned.deinit(allocator);
            } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        }

        {
            var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer backing.deinit();
            var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            var command = fakes.FakeCommandRunner.init(std.testing.allocator);
            defer command.deinit();
            var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
            defer workspace.deinit();
            var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
            defer clock.deinit();
            const context = app_context.ValidationContext{
                .workspace = .{ .root = "/repo", .cache_root = "/repo/.zigars-cache" },
                .tool_paths = .{ .zig = "zig" },
                .timeouts = .{ .command_ms = 30_000, .zls_ms = 30_000 },
                .command_runner = command.port(),
                .workspace_store = workspace.port(),
                .clock_and_ids = clock.port(),
            };
            if (history(allocator, context, .{
                .view = .runs,
                .history_text = "{\"ok\":false,\"failures\":[{\"fingerprint\":\"fmt\"}]}\n",
            })) |outcome| {
                var owned = outcome;
                owned.deinit(allocator);
            } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        }

        {
            var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer backing.deinit();
            var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            var command = fakes.FakeCommandRunner.init(std.testing.allocator);
            defer command.deinit();
            var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
            defer workspace.deinit();
            var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
            defer clock.deinit();
            try clock.pushInstant(.{ .unix_ms = 1_700_000_001_000, .monotonic_ms = 10 });
            try workspace.expectRead(.{
                .path = "src/main.zig",
                .max_bytes = 0,
                .provenance = "zigars_validation_plan path probe",
            }, "");
            try workspace.expectResolve(.{
                .path = "src/main.zig",
                .provenance = "zigars_validation_plan source phase",
            }, "src/main.zig");
            try workspace.expectRead(.{
                .path = "history.jsonl",
                .max_bytes = history_max_bytes,
                .provenance = "zigars_validation_run history preimage",
            }, "old\n");
            try command.expectRun(.{
                .argv = &.{ "zig", "fmt", "--check", "src/main.zig" },
                .cwd = "/repo",
                .timeout_ms = 10,
                .max_stdout_bytes = command_output_limit,
                .max_stderr_bytes = command_output_limit,
                .provenance = "zigars_validation_run phase",
            }, .{ .stdout = "PASS fmt\n", .stderr = "", .duration_ms = 2 });
            try command.expectRun(.{
                .argv = &.{ "zig", "ast-check", "src/main.zig" },
                .cwd = "/repo",
                .timeout_ms = 10,
                .max_stdout_bytes = command_output_limit,
                .max_stderr_bytes = command_output_limit,
                .provenance = "zigars_validation_run phase",
            }, .{ .stdout = "", .stderr = "src/main.zig:1:1: warning: note\n", .duration_ms = 1201 });
            const context = app_context.ValidationContext{
                .workspace = .{ .root = "/repo", .cache_root = "/repo/.zigars-cache" },
                .tool_paths = .{ .zig = "zig" },
                .timeouts = .{ .command_ms = 30_000, .zls_ms = 30_000 },
                .command_runner = command.port(),
                .workspace_store = workspace.port(),
                .clock_and_ids = clock.port(),
            };
            if (run(allocator, context, .{
                .plan = .{ .mode = "quick", .changed_paths = &.{"src/main.zig"}, .include_semantic = false },
                .output = "history.jsonl",
                .apply = false,
                .timeout_ms = 10,
            })) |outcome| {
                var owned = outcome;
                owned.deinit(allocator);
            } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        }

        {
            var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer backing.deinit();
            var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            var phases = std.ArrayList(Phase).empty;
            defer {
                for (phases.items) |*phase| phase.deinit(allocator);
                phases.deinit(allocator);
            }
            if (appendPhase(allocator, &phases, .{
                .id = "phase",
                .kind = .command,
                .tool = "tool",
                .argv = &.{ "zig", "build", "test" },
                .reason = "reason",
                .required = true,
                .risk = "risk",
            })) |_| {} else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        }

        {
            var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer backing.deinit();
            var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            var skipped = std.ArrayList(SkippedPhase).empty;
            defer {
                for (skipped.items) |*item| item.deinit(allocator);
                skipped.deinit(allocator);
            }
            if (appendSkipped(allocator, &skipped, "phase", "reason")) |_| {} else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        }

        {
            var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer backing.deinit();
            var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            var values = std.ArrayList([]const u8).empty;
            defer {
                freeStringItems(allocator, values.items);
                values.deinit(allocator);
            }
            if (appendOwnedString(allocator, &values, "value")) |_| {} else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        }

        {
            var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer backing.deinit();
            var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            var command = fakes.FakeCommandRunner.init(std.testing.allocator);
            defer command.deinit();
            var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
            defer workspace.deinit();
            var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
            defer clock.deinit();
            try command.expectRun(.{
                .argv = &.{ "zig", "build", "test" },
                .cwd = "/repo",
                .timeout_ms = 5,
                .max_stdout_bytes = command_output_limit,
                .max_stderr_bytes = command_output_limit,
                .provenance = "zigars_validation_run phase",
            }, .{ .stdout = "PASS\n", .stderr = "warning: x\n", .duration_ms = 1500 });
            const context = app_context.ValidationContext{
                .workspace = .{ .root = "/repo", .cache_root = "/repo/.zigars-cache" },
                .tool_paths = .{ .zig = "zig" },
                .timeouts = .{ .command_ms = 30_000, .zls_ms = 30_000 },
                .command_runner = command.port(),
                .workspace_store = workspace.port(),
                .clock_and_ids = clock.port(),
            };
            if (runPhase(allocator, context, "build_test", &.{ "zig", "build", "test" }, 5)) |phase_run| {
                var owned = phase_run;
                owned.deinit(allocator);
            } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        }

        const sample_phase = PhaseRun{
            .name = "fmt",
            .ok = false,
            .argv = .{ .items = &.{ "zig", "fmt" } },
            .cwd = "/repo",
            .timeout_ms = 10,
            .outcome = .{ .result = .{
                .exit_code = 1,
                .term = .{ .exited = 1 },
                .stdout = "FAIL case\n",
                .stderr = "src/main.zig:1:1: error: bad\n",
                .duration_ms = 1501,
                .timed_out = false,
                .stdout_truncated = false,
                .stderr_truncated = false,
            } },
        };
        const skipped_phase = SkippedPhase{ .name = "tool", .reason = "skip" };

        {
            var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer backing.deinit();
            var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            if (buildHistoryRecord(allocator, 1, "plan", false, &.{sample_phase}, &.{skipped_phase})) |record| {
                var owned = record;
                owned.deinit(allocator);
            } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        }

        {
            var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer backing.deinit();
            var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            if (parseHistoryRuns(allocator, "[{\"ok\":false,\"failures\":[{\"fingerprint\":\"a\"}]},{\"ok\":true,\"failures\":[]}]", 4)) |parsed| {
                deinitHistoryRuns(allocator, parsed.runs);
            } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        }

        {
            var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer backing.deinit();
            var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            if (parseHistoryRuns(allocator,
                \\{"ok":false,"failures":[{"phase":"fmt"}]}
                \\{"ok":true,"failures":[]}
                \\
            , 4)) |parsed| {
                deinitHistoryRuns(allocator, parsed.runs);
            } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        }

        {
            var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer backing.deinit();
            var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            const failure = HistoryFailure{ .fingerprint = "fmt", .sample_json = "{\"phase\":\"fmt\"}" };
            var failures = [_]HistoryFailure{failure};
            const run_item = HistoryRun{ .raw_json = "{}", .ok = false, .failures = failures[0..] };
            if (buildFailureGroups(allocator, &.{run_item})) |groups| {
                deinitFailureGroups(allocator, groups);
            } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        }

        {
            var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer backing.deinit();
            var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            const failure = FailureRecord{ .phase = "fmt", .fingerprint = "phase:fmt" };
            const slow = SlowPhase{ .phase = "fmt", .duration_ms = 1501 };
            var failures = [_]FailureRecord{failure};
            var slow_phases = [_]SlowPhase{slow};
            const record = HistoryRecord{
                .recorded_unix_ms = 1,
                .ok = false,
                .plan_id = "plan",
                .phase_count = 1,
                .skipped_count = 1,
                .failures = failures[0..],
                .slow_phases = slow_phases[0..],
            };
            if (historyLineForRun(allocator, record, &.{sample_phase}, &.{skipped_phase}, .full)) |line| {
                allocator.free(line);
            } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        }

        {
            var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer backing.deinit();
            var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            var no_failures = [_]FailureRecord{};
            var no_slow_phases = [_]SlowPhase{};
            const record = HistoryRecord{
                .recorded_unix_ms = 1,
                .ok = false,
                .plan_id = "plan",
                .phase_count = 1,
                .skipped_count = 1,
                .failures = no_failures[0..],
                .slow_phases = no_slow_phases[0..],
            };
            if (historyLineForRun(allocator, record, &.{sample_phase}, &.{skipped_phase}, .elided)) |line| {
                allocator.free(line);
            } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        }

        {
            var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer backing.deinit();
            var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            if (safeTextAlloc(allocator, &.{ 0xff, 0xe2, 0x82, 'x' })) |safe| {
                var owned = safe;
                owned.deinit(allocator);
            } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        }

        {
            var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer backing.deinit();
            var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            if (serializeJsonValueAlloc(allocator, .{ .string = "value" })) |json| {
                allocator.free(json);
            } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        }

        {
            var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer backing.deinit();
            var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            if (cloneArgv(allocator, &.{ "zig", "build", "test" })) |argv| {
                var owned = argv;
                owned.deinit(allocator);
            } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }
}
