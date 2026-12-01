//! Tool definitions for the `agent_workflows` group: context orientation,
//! goal routing, client guidance, patch validation, failure fusion, impact
//! analysis, project profiles, and workspace safety checks.
//! Backend-executing tools (validate_patch, failure_fusion) require apply=true
//! for any source mutations their sub-tools might trigger.
const types = @import("../types.zig");

const schema = types.schema;
const schemaWithHints = types.schemaWithHints;
const tool = types.tool;
const fieldHint = types.fieldHint;

/// Return a compact deterministic Zig project context pack for agent orientation.
pub const zigars_context_pack = tool(.{
    .title = "Context Pack",
    .description = "Return a compact deterministic Zig project context pack for agent orientation.",
    .input_schema = schemaWithHints(&.{ .{ "mode", "string", false }, .{ "token_budget", "integer", false } }, &.{
        fieldHint("mode", .{ .description = "Context-pack depth.", .default_string = "standard", .enum_values = &.{ "tiny", "standard", "deep" } }),
        fieldHint("token_budget", .{ .description = "Approximate output token budget for the pack; the pack clamps it to 500..50000.", .default_int = 4000, .minimum = 500, .maximum = 50_000 }),
    }),
    .read_only = true,
    .group = .agent_workflows,
    .plan = .{ .pure_analysis = "Agent-orientation snapshot; reads workspace files and manifest metadata without executing tools." },
});
/// Route a Zig development goal to zigars tools: keyword-routed next steps
/// (mode=route), ranked manifest capability matches (mode=match), or an
/// ordered tool sequence with stop conditions (mode=sequence).
pub const zigars_next_action = tool(.{
    .title = "Next Action",
    .description = "Route a Zig development goal (task, error, or diff text) to zigars tools without executing them. mode=route (default) returns the next deterministic tool steps from goal keywords, changed_files, and last_error; mode=match ranks registered tools by manifest descriptions, groups, keywords, risk, and confidence (limit); mode=sequence returns an ordered tool sequence with execution-risk markers and a stop condition.",
    .input_schema = schemaWithHints(&.{ .{ "mode", "string", false }, .{ "goal", "string", true }, .{ "changed_files", "array", false }, .{ "last_error", "string", false }, .{ "limit", "integer", false } }, &.{
        fieldHint("mode", .{ .description = "Routing: \"route\" (default) next tool steps; \"match\" ranked tool matches; \"sequence\" ordered tool sequence with stop condition.", .default_string = "route", .enum_values = &.{ "route", "match", "sequence" } }),
        fieldHint("goal", .{ .description = "Task, failure, or diff text to route." }),
        fieldHint("last_error", .{ .description = "mode=route: last error text; it steers routing toward compile-error tools." }),
        fieldHint("limit", .{ .description = "mode=match: maximum ranked matches.", .default_int = 8, .minimum = 1, .maximum = 100 }),
    }),
    .read_only = true,
    .group = .agent_workflows,
    .plan = .{ .pure_analysis = "Goal router over manifest metadata; returns deterministic tool suggestions without executing tools." },
});
/// Return compact client-specific guidance for using zigars: tool rules and
/// aliases (topic=tools), runtime principles and core sequences
/// (topic=runtime), or MCP surface guidance (topic=mcp).
pub const zigars_agent_guide = tool(.{
    .title = "Agent Guide",
    .description = "Return compact Codex/Claude/Gemini/Hermes/generic guidance for using zigars efficiently. topic=tools (default): rules, workflow hints, and tool aliases for the task; topic=runtime: principles, core tool sequences, and next tools for runtime, setup, analysis, and release work; topic=mcp: the MCP surfaces zigars supports (resources, prompts, completion, tasks, roots) with recommended startup calls and runtime notes.",
    .input_schema = schemaWithHints(&.{ .{ "topic", "string", false }, .{ "client", "string", false }, .{ "task", "string", false } }, &.{
        fieldHint("topic", .{ .description = "Guidance: \"tools\" (default) rules, workflow hints, and tool aliases; \"runtime\" principles and core tool sequences; \"mcp\" MCP surfaces, startup calls, and runtime notes.", .default_string = "tools", .enum_values = &.{ "tools", "runtime", "mcp" } }),
        fieldHint("client", .{ .description = "Agent/client profile.", .default_string = "generic", .enum_values = &types.tooling.client_names }),
        types.fieldHint("task", .{ .description = "Free-text description of the task; topic=tools adds API-change hints when it mentions api and profiling hints when it mentions profile." }),
    }),
    .read_only = true,
    .group = .agent_workflows,
    .plan = .{ .pure_analysis = "Client guidance lookup; returns deterministic instructions without executing tools." },
});
/// Run an agent-friendly changed-file validation loop and return structured blockers.
pub const zigars_validate_patch = tool(.{
    .title = "Validate Patch",
    .description = "Run an agent-friendly changed-file validation loop and return structured blockers.",
    .input_schema = schemaWithHints(&.{ .{ "mode", "string", false }, .{ "changed_files", "array", false }, .{ "stop_on_failure", "boolean", false }, .{ "timeout_ms", "integer", false } }, &.{
        fieldHint("mode", .{ .description = "Validation depth.", .default_string = "standard", .enum_values = &.{ "quick", "standard", "full" } }),
    }),
    .read_only = true,
    .group = .agent_workflows,
    .risk = .{ .writes_artifacts = true, .executes_project_code = true, .executes_backend = true, .open_world = true },
    // Runs project or caller code whose effects zigars cannot bound.
    .idempotent = false,
    .plan = .{ .dynamic_command = "Backend-backed workflow whose exact argv depends on runtime arguments, workspace state, or configured helper paths." },
});
/// Fuse compiler/test output, primary failure data, impact hints, and suggested zigars tools.
pub const zigars_failure_fusion = tool(.{
    .title = "Failure Fusion",
    .description = "Fuse compiler/test output, primary failure data, impact hints, and suggested zigars tools.",
    .input_schema = schemaWithHints(&.{ .{ "text", "string", false }, .{ "command", "string", false }, .{ "file", "string", false }, .{ "filter", "string", false }, .{ "args", "string", false }, .{ "timeout_ms", "integer", false }, .{ "summarize", "boolean", false } }, &.{
        fieldHint("command", .{ .description = "Focused Zig command mode.", .enum_values = &.{ "check", "test", "build", "build-test", "fmt-check" } }),
        fieldHint("summarize", .{ .description = "When true and the client supports MCP sampling, request a client-generated summary alongside deterministic evidence.", .default_bool = false }),
        types.fieldHint("text", .{ .description = "Captured compiler or test output to fuse instead of running command." }),
        types.fieldHint("filter", .{ .description = "command=test: test name filter passed as --test-filter." }),
    }),
    .read_only = true,
    .group = .agent_workflows,
    .risk = .{ .writes_artifacts = true, .executes_project_code = true, .executes_backend = true, .open_world = true },
    // Runs project or caller code whose effects zigars cannot bound.
    .idempotent = false,
    .plan = .{ .dynamic_command = "Backend-backed workflow whose exact argv depends on runtime arguments, workspace state, or configured helper paths." },
});
/// Analyze the impact or risk of changed files, symbols, or diff text.
pub const zigars_impact = tool(.{
    .title = "Change Impact",
    .description = "Analyze what a change affects. mode=semantic (default) maps files, symbols, or diff text through the parser-backed semantic index to touched files, importers, declarations, tests, public API, and recommended checks; mode=heuristic is a fast text and import scan of files and symbols; mode=risk ranks the change with import/reference centrality, public API hints, test proximity, and exposed scoring weights.",
    .input_schema = schemaWithHints(&.{ .{ "mode", "string", false }, .{ "files", "array", false }, .{ "symbols", "array", false }, .{ "diff", "string", false }, .{ "limit", "integer", false } }, &.{
        fieldHint("mode", .{ .description = "Analysis: \"semantic\" (default) parser-backed impact; \"heuristic\" text and import scan (files and symbols only); \"risk\" static risk ranking with scoring weights.", .default_string = "semantic", .enum_values = &.{ "semantic", "heuristic", "risk" } }),
        fieldHint("files", .{ .description = "Changed workspace-relative files.", .items = types.tooling.string_items, .list_encoding = .separated_text }),
        fieldHint("symbols", .{ .description = "Changed symbol names.", .items = types.tooling.string_items, .list_encoding = .separated_text }),
        fieldHint("diff", .{ .description = "mode=semantic or risk: unified diff text to mine for changed files and public API signals." }),
    }),
    .output_schema = types.outputSchema(.analysis_result),
    .read_only = true,
    .group = .agent_workflows,
    .risk = .{ .executes_backend = true },
    .plan = .{ .dynamic_command = "Reads parser-backed semantic index evidence (mode=semantic) or scans workspace source (heuristic, risk) and returns advisory impact or risk guidance without running builds or tests." ++ types.parser_toolchain_plan_note },
});
/// Generate (and with apply=true write) the validated project profile v2 at
/// `.zigars/profile.json`, or read a profile file with validation (mode=read).
pub const zigars_project_profile = tool(.{
    .title = "Project Profile",
    .description = "Manage the workspace project profile v2 at .zigars/profile.json. mode=generate (default) previews a deterministic profile generated from the workspace (or from content) with validation findings and preimage identity, and writes it only with apply=true and a valid profile; mode=read reads a profile file (path, default .zigars/profile.json) with validation and preimage identity.",
    .input_schema = schemaWithHints(&.{ .{ "mode", "string", false }, .{ "apply", "boolean", false }, .{ "content", "string", false }, .{ "path", "string", false } }, &.{
        fieldHint("mode", .{ .description = "Action: \"generate\" (default) preview or write the profile; \"read\" read an existing profile file.", .default_string = "generate", .enum_values = &.{ "generate", "read" } }),
        fieldHint("content", .{ .description = "mode=generate: profile v2 JSON to validate and write instead of the generated profile." }),
        fieldHint("path", .{ .description = "mode=read: workspace profile path; defaults to .zigars/profile.json." }),
    }),
    .read_only = false,
    .group = .agent_workflows,
    .risk = .{ .writes_artifacts = true, .writes_require_apply = true, .preview_by_default = true },
    .idempotent = true,
    .plan = .{ .apply_gated_mutation = "Preview-first workspace artifact mutation; mode=generate writes .zigars/profile.json only when apply=true, and mode=read never writes." },
});
/// Validate proposed patch/file paths against zigars workspace and generated-path safety rules.
pub const zigars_patch_guard = tool(.{
    .title = "Patch Guard",
    .description = "Validate proposed patch/file paths against zigars workspace and generated-path safety rules.",
    .input_schema = schemaWithHints(&.{ .{ "files", "array", false }, .{ "patch", "string", false } }, &.{
        fieldHint("files", .{ .description = "Workspace-relative paths the change will touch.", .items = types.tooling.string_items, .list_encoding = .separated_text }),
        fieldHint("patch", .{ .description = "Unified diff whose +++/--- file headers name further paths to check." }),
    }),
    .read_only = true,
    .group = .agent_workflows,
    .plan = .{ .pure_analysis = "Workspace safety check; validates paths and patch text without applying changes." },
});
