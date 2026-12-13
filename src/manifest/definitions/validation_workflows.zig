//! Tool definitions for the `agent_workflows` and `static_analysis` groups'
//! validation sub-family: semantic impact analysis, validation planning and
//! execution, build/test event parsing, history triage, session handoff, and
//! project memory tools. Execution tools require allow-listed Zig subcommands;
//! history write requires apply=true.
const types = @import("../types.zig");

const schema = types.schema;
const schemaWithHints = types.schemaWithHints;
const tool = types.tool;
const fieldHint = types.fieldHint;

// Shared plan strings for the three validation tool families.
// Planning tools return explicit runnable and skipped phases without executing.
const validation_plan = "Risk-aware validation planning that inspects supplied diff/file facts and returns explicit runnable and skipped phases.";
// Execution tools run bounded Zig commands; history artifact writes require apply=true.
const validation_run = "Executes allow-listed Zig validation command phases without a shell and optionally writes history only when apply=true.";
// Output parsing tools accept pre-captured text or run a bounded Zig command.
const validation_parse = "Parses captured or executed Zig build/test output into structured event, failure, and timing evidence.";
// State reader tools read workspace-local records without asserting run status.
const workflow_state = "Reads or packages workspace-local workflow state without claiming unrun validation passed.";
// Decision record and project notes tools; apply=true triggers the disk write.
const project_memory = "Preview-first workspace-local project memory; writes only when apply=true.";

// Shared catalog hints for validation and command tools.
const mode_hint = fieldHint("mode", .{ .description = "Validation depth.", .default_string = "standard", .enum_values = &.{ "quick", "standard", "full" } });
const validation_command_hint = fieldHint("command", .{ .description = "Bounded Zig command to run when text is omitted.", .enum_values = &.{ "build", "build-test", "test", "check", "fmt-check" } });

/// Plan risk-aware validation phases from changed files, diff text, goal, mode, and semantic impact needs without mutating the environment.
pub const zigars_validation_plan = tool(.{
    .title = "Validation Plan",
    .description = "Plan risk-aware validation phases from changed files, diff text, goal, mode, and semantic impact needs without mutating the environment.",
    .input_schema = schemaWithHints(&.{ .{ "changed_files", "array", false }, .{ "diff", "string", false }, .{ "goal", "string", false }, .{ "mode", "string", false }, .{ "include_semantic", "boolean", false } }, &.{
        mode_hint,
        types.fieldHint("goal", .{ .description = "Short statement of the change being validated; recorded with the plan." }),
        types.fieldHint("include_semantic", .{ .description = "Add the semantic impact phase to the plan.", .default_bool = true }),
    }),
    .read_only = true,
    .group = .agent_workflows,
    .plan = .{ .pure_analysis = validation_plan },
});

/// Execute a validation plan's allow-listed Zig command phases and return phase results, events, skipped reasons, history preview, and next action.
pub const zigars_validation_run = tool(.{
    .title = "Run Validation",
    .description = "Execute a validation plan's allow-listed Zig command phases and return phase results, events, skipped reasons, history preview, and next action.",
    .input_schema = schemaWithHints(&.{ .{ "changed_files", "array", false }, .{ "diff", "string", false }, .{ "goal", "string", false }, .{ "mode", "string", false }, .{ "include_semantic", "boolean", false }, .{ "stop_on_failure", "boolean", false }, .{ "apply", "boolean", false }, .{ "output", "string", false }, .{ "timeout_ms", "integer", false } }, &.{
        mode_hint,
        types.fieldHint("goal", .{ .description = "Short statement of the change being validated; recorded with the plan." }),
        types.fieldHint("include_semantic", .{ .description = "Add the semantic impact phase to the plan.", .default_bool = true }),
    }),
    .read_only = false,
    .group = .agent_workflows,
    .risk = .{ .writes_artifacts = true, .writes_require_apply = true, .preview_by_default = true, .executes_project_code = true, .executes_backend = true, .overwrites_files = true, .open_world = true },
    // Runs project or caller code whose effects zigars cannot bound.
    .idempotent = false,
    .plan = .{ .dynamic_command = validation_run },
});

/// Parse captured Zig build output or run a bounded Zig build command and return structured build/test/diagnostic event records.
/// With command=build and step names in args, Zig 0.17+ builds run over the
/// build server protocol (src/app/usecases/validation/build_protocol_events.zig).
pub const zig_build_events = tool(.{
    .title = "Build Events",
    .description = "Parse captured Zig build output or run a bounded Zig build command and return structured build/test/diagnostic event records. With command=build and step names in args, a Zig 0.17+ project builds over the build server protocol: per-step events, compile errors from error bundles, and a progress notification per finished step; other runs parse stderr.",
    .input_schema = schemaWithHints(&.{ .{ "text", "string", false }, .{ "command", "string", false }, .{ "file", "string", false }, .{ "args", "string", false }, .{ "timeout_ms", "integer", false } }, &.{
        validation_command_hint,
        types.fieldHint("text", .{ .description = "Captured zig build output to parse instead of running the build." }),
        types.fieldHint("args", .{ .description = "Extra whitespace-split argv fragments; zigars does not invoke a shell. With command=build, step names and -D options use the Zig 0.17 build server protocol and any other flag keeps stderr parsing." }),
    }),
    .read_only = false,
    .group = .agent_workflows,
    .risk = .{ .executes_project_code = true, .executes_backend = true, .open_world = true },
    // Runs project or caller code whose effects zigars cannot bound.
    .idempotent = false,
    .plan = .{ .dynamic_command = validation_parse },
});

/// Parse captured Zig test output or run a bounded Zig test command and return structured test, failure, diagnostic, and timing records.
pub const zig_test_events = tool(.{
    .title = "Test Events",
    .description = "Parse captured Zig test output or run a bounded Zig test command and return structured test, failure, diagnostic, and timing records.",
    // Without text or a command it runs `zig test <file>`, so one of the three
    // is needed: say so in the schema rather than fail a schema-valid `{}`.
    .input_schema = types.tooling.withRequireAny(schemaWithHints(&.{ .{ "text", "string", false }, .{ "command", "string", false }, .{ "file", "string", false }, .{ "filter", "string", false }, .{ "args", "string", false }, .{ "timeout_ms", "integer", false } }, &.{
        validation_command_hint,
        types.fieldHint("text", .{ .description = "Captured zig test output to parse instead of running the tests." }),
        types.fieldHint("filter", .{ .description = "Test name filter for the test run." }),
    }), &.{&.{ "text", "command", "file" }}),
    .read_only = false,
    .group = .agent_workflows,
    .risk = .{ .executes_project_code = true, .executes_backend = true, .open_world = true },
    // Runs project or caller code whose effects zigars cannot bound.
    .idempotent = false,
    .plan = .{ .dynamic_command = validation_parse },
});

/// Extract best-effort test timing records from captured Zig test output.
pub const zig_test_timing = tool(.{
    .title = "Test Timing",
    .description = "Extract best-effort test timing records from captured Zig test output.",
    .input_schema = types.schemaWithHints(&.{.{ "text", "string", true }}, &.{
        types.fieldHint("text", .{ .description = "Captured test output with per-test timing lines to summarize." }),
    }),
    .read_only = true,
    .group = .agent_workflows,
    .plan = .{ .pure_analysis = validation_parse },
});

/// Read retained validation history records (supplied text or workspace JSONL)
/// and summarize them as one of three views: runs, recurring failures, or
/// flake candidates.
pub const zigars_validation_history = tool(.{
    .title = "Validation History",
    .description = "Read retained validation history records (history text or the workspace JSONL file) and summarize them. view=runs (default): last run, last good run, runs, and a failure summary; view=failures: recurring failure fingerprints grouped for triage; view=flakes: recurring test/failure fingerprints as flake candidates with explicit confidence limits.",
    .input_schema = schemaWithHints(&.{ .{ "view", "string", false }, .{ "history", "array", false }, .{ "path", "string", false }, .{ "limit", "integer", false } }, &.{
        fieldHint("history", .{ .description = "Inline validation run records (zigars_validation_run results) to summarize instead of reading path.", .items = .{ .type = "object" }, .list_encoding = .json_text }),
        fieldHint("view", .{ .description = "Summary: \"runs\" (default) last/last-good runs and failure summary; \"failures\" recurring failure groups; \"flakes\" recurrence-based flake candidates with confidence.", .default_string = "runs", .enum_values = &.{ "runs", "failures", "flakes" } }),
    }),
    .read_only = true,
    .group = .agent_workflows,
    .plan = .{ .pure_analysis = workflow_state },
});

/// Capture current goal, changed files, validation status, profile state,
/// workspace metadata, and recommended next action; handoff=true wraps the
/// snapshot in a portable handoff pack with recommended next workflow steps.
pub const zigars_session_snapshot = tool(.{
    .title = "Session Snapshot",
    .description = "Capture current goal, changed files, validation status, profile state, workspace metadata, and recommended next action. handoff=true wraps the snapshot in a portable handoff pack with recommended next zigars workflow steps and limitations.",
    .input_schema = schemaWithHints(&.{ .{ "goal", "string", false }, .{ "changed_files", "array", false }, .{ "diff", "string", false }, .{ "validation", "string", false }, .{ "last_error", "string", false }, .{ "handoff", "boolean", false } }, &.{
        fieldHint("handoff", .{ .description = "Return a portable handoff pack: the snapshot under `snapshot` plus recommended next steps.", .default_bool = false }),
        types.fieldHint("goal", .{ .description = "Current task goal to record in the snapshot." }),
        types.fieldHint("diff", .{ .description = "Unified diff of the work in progress; changed files are taken from its file headers." }),
        types.fieldHint("validation", .{ .description = "Latest validation evidence, such as a zigars_validation_run result." }),
        types.fieldHint("last_error", .{ .description = "Most recent error text to carry into the snapshot." }),
    }),
    .read_only = true,
    .group = .agent_workflows,
    .plan = .{ .pure_analysis = workflow_state },
});

/// Preview or append a workspace-local structured decision record for project memory under an explicit apply gate.
pub const zigars_decision_record = tool(.{
    .title = "Record Decision",
    .description = "Preview or append a workspace-local structured decision record for project memory under an explicit apply gate.",
    .input_schema = types.schemaWithHints(&.{ .{ "title", "string", true }, .{ "decision", "string", true }, .{ "rationale", "string", false }, .{ "category", "string", false }, .{ "path", "string", false }, .{ "apply", "boolean", false } }, &.{
        types.fieldHint("title", .{ .description = "Short decision title." }),
        types.fieldHint("decision", .{ .description = "The decision that was made." }),
        types.fieldHint("rationale", .{ .description = "Why the decision was made." }),
        types.fieldHint("category", .{ .description = "Free-form category label, such as architecture or testing.", .default_string = "architecture" }),
    }),
    .read_only = false,
    .group = .agent_workflows,
    .risk = .{ .writes_artifacts = true, .writes_require_apply = true, .preview_by_default = true },
    // Every apply appends another record line.
    .idempotent = false,
    .plan = .{ .workspace_artifact = project_memory },
});

/// Read workspace-local structured project notes with optional query/category
/// filtering, plus (by default) the built-in zigars project policies.
pub const zigars_project_memory = tool(.{
    .title = "Project Memory",
    .description = "Read workspace-local structured project notes (decision records) with optional query/category filtering, plus built-in zigars project policies such as generated-path, validation, and apply-gate rules. include_builtins=false returns the notes only.",
    .input_schema = schemaWithHints(&.{ .{ "content", "string", false }, .{ "path", "string", false }, .{ "query", "string", false }, .{ "category", "string", false }, .{ "limit", "integer", false }, .{ "include_builtins", "boolean", false } }, &.{
        fieldHint("include_builtins", .{ .description = "Also return the built-in zigars project policies under built_in_project_policies.", .default_bool = true }),
        types.fieldHint("query", .{ .description = "Text to match against recorded decisions and notes; omit to list recent entries." }),
        types.fieldHint("category", .{ .description = "Only return entries with this category label." }),
    }),
    .read_only = true,
    .group = .agent_workflows,
    .plan = .{ .pure_analysis = workflow_state },
});
