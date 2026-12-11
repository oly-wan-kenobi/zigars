//! Input-schema and risk vocabulary for the runtime diagnostics tool
//! definitions. Splitting these private building blocks out of
//! `diagnostics.zig` keeps that file a compact, ordered list of public tool
//! declarations (only `pub` tool declarations contribute manifest entries;
//! these helpers are imported back).
//!
//! Each schema declares exactly the arguments its handlers read. Argument
//! validation rejects undeclared arguments, so a field that a handler ignores
//! would be accepted and silently dropped: declare a field here only when the
//! handler uses it, and mark it required (or in a `require_any` group) when
//! the handler cannot run without it.
const types = @import("../types.zig");

const fieldHint = types.fieldHint;
const schemaWithHints = types.schemaWithHints;
const withRequireAny = types.tooling.withRequireAny;

/// Read-only backend probe: runs a backend binary but does not mutate workspace
/// state or write artifacts.
pub const backend_read_risk = types.ToolRisk{ .executes_backend = true };
/// Apply-gated backend execution: preview_by_default keeps the tool read-only
/// until apply=true; runs backend, project code, and user-supplied commands.
pub const backend_apply_risk = types.ToolRisk{ .writes_require_apply = true, .preview_by_default = true, .executes_backend = true, .executes_project_code = true, .executes_user_command = true, .open_world = true };
/// Apply-gated backend run that also writes an artifact: combines
/// backend_apply_risk with writes_artifacts for tools that capture output files.
pub const backend_run_risk = types.ToolRisk{ .writes_artifacts = true, .writes_require_apply = true, .preview_by_default = true, .executes_backend = true, .executes_project_code = true, .executes_user_command = true, .open_world = true };
/// backend_run_risk for tools whose artifact goes to a caller-chosen `output`
/// path, which may replace an existing file.
pub const backend_run_output_risk = types.ToolRisk{ .writes_artifacts = true, .writes_require_apply = true, .preview_by_default = true, .executes_backend = true, .executes_project_code = true, .executes_user_command = true, .overwrites_files = true, .open_world = true };
/// Apply-gated user command run that writes an artifact but does not require a
/// named backend binary (e.g. libFuzzer runs the caller-provided command directly).
pub const command_run_risk = types.ToolRisk{ .writes_artifacts = true, .writes_require_apply = true, .preview_by_default = true, .executes_project_code = true, .executes_user_command = true, .overwrites_files = true, .open_world = true };

// Field hints shared by more than one schema below.
const lldb_binary_hint = fieldHint("binary", .{ .description = "Workspace-relative executable or test binary path.", .path_kind = "input_file" });
const lldb_core_hint = fieldHint("core", .{ .description = "Workspace-relative core dump path.", .path_kind = "input_file" });
const lldb_path_hint = fieldHint("lldb_path", .{ .description = "Optional; must equal the server-configured LLDB (`--backend-path lldb=<path>`, default `lldb` from PATH). Omit to use it." });
const heaptrack_path_hint = fieldHint("heaptrack_path", .{ .description = "Optional; must equal the server-configured heaptrack (`--backend-path heaptrack=<path>`, default `heaptrack` from PATH). Omit to use it." });
const valgrind_path_hint = fieldHint("valgrind_path", .{ .description = "Optional; must equal the server-configured Valgrind (`--backend-path valgrind=<path>`, default `valgrind` from PATH). Omit to use it." });
pub const run_label_hint = fieldHint("target", .{ .description = "Target label recorded with the preview and the run evidence." });
const failure_target_hint = fieldHint("target", .{ .description = "Zig target triple the failure happened on; recorded in the result." });

/// Input schema for zig_debug_plan: the debug target, the recorded repro
/// command, and an optional LLDB availability probe. Nothing is debugged.
pub const debug_plan_schema = schemaWithHints(&.{
    .{ "binary", "string", false },
    .{ "core", "string", false },
    .{ "command", "string", false },
    .{ "target", "string", false },
    .{ "lldb_path", "string", false },
    .{ "timeout_ms", "integer", false },
    .{ "probe_backend", "boolean", false },
}, &.{
    lldb_binary_hint,
    lldb_core_hint,
    lldb_path_hint,
    fieldHint("probe_backend", .{ .description = "Run an LLDB availability probe (`lldb --version`) for this call.", .default_bool = false }),
    fieldHint("command", .{ .description = "Command that reproduces the failure, recorded in the debug plan (never run)." }),
    fieldHint("target", .{ .description = "Zig target triple of the binary; recorded in the plan." }),
});
/// Input schema for the LLDB capture tools (zig_lldb_backtrace and
/// zig_core_inspect); lldb_path must equal the server-configured LLDB (it
/// cannot choose a different executable). Each tool marks its own required
/// field.
pub const lldb_capture_schema = schemaWithHints(&.{
    .{ "binary", "string", false },
    .{ "core", "string", false },
    .{ "target", "string", false },
    .{ "lldb_path", "string", false },
    .{ "apply", "boolean", false },
    .{ "timeout_ms", "integer", false },
    .{ "limit", "integer", false },
}, &.{
    lldb_binary_hint,
    lldb_core_hint,
    lldb_path_hint,
    fieldHint("target", .{ .description = "Zig target triple of the binary; recorded in the preview." }),
    fieldHint("apply", .{ .description = "Must be true to run LLDB; otherwise the tool returns the planned LLDB argv.", .default_bool = false }),
    fieldHint("limit", .{ .description = "Maximum stack frames parsed from the LLDB output.", .default_int = 40, .minimum = 1, .maximum = types.tooling.max_result_limit }),
});
/// Input schema for zig_panic_trace_analyze: the crash evidence (one of text,
/// content, or path) plus the `mode` selector that picks the panic, sanitizer,
/// or frame parser.
pub const crash_evidence_schema = withRequireAny(schemaWithHints(&.{
    .{ "mode", "string", false },
    .{ "text", "string", false },
    .{ "content", "string", false },
    .{ "path", "string", false },
    .{ "command", "string", false },
    .{ "target", "string", false },
    .{ "limit", "integer", false },
}, &.{
    fieldHint("mode", .{ .description = "Evidence parser: \"panic\" (default) Zig panic trace; \"sanitizer\" sanitizer or crash log fusion; \"frames\" debugger or symbolized stack frames.", .default_string = "panic", .enum_values = &.{ "panic", "sanitizer", "frames" } }),
    fieldHint("text", .{ .description = "Inline panic, sanitizer, or debugger output to analyze." }),
    fieldHint("command", .{ .description = "Command that reproduces the failure; recorded, never run." }),
    failure_target_hint,
}), &.{&.{ "text", "content", "path" }});
/// Input schema for zig_crash_repro_plan: optional crash evidence plus the
/// command and target recorded in the plan.
pub const crash_repro_schema = schemaWithHints(&.{
    .{ "text", "string", false },
    .{ "content", "string", false },
    .{ "path", "string", false },
    .{ "command", "string", false },
    .{ "target", "string", false },
}, &.{
    fieldHint("text", .{ .description = "Inline crash, sanitizer, or panic output the plan is built from." }),
    fieldHint("command", .{ .description = "Command that reproduces the failure; recorded in the result, never run." }),
    failure_target_hint,
});
/// Input schema for zig_heaptrack_run; heaptrack_path must equal the
/// server-configured heaptrack executable.
pub const heaptrack_run_schema = schemaWithHints(&.{
    .{ "command", "string", true },
    .{ "output", "string", false },
    .{ "target", "string", false },
    .{ "apply", "boolean", false },
    .{ "timeout_ms", "integer", false },
    .{ "heaptrack_path", "string", false },
}, &.{
    heaptrack_path_hint,
    run_label_hint,
    fieldHint("command", .{ .description = "Command to run under heaptrack with apply=true, split into argv without a shell." }),
    fieldHint("output", .{ .description = "Workspace-relative path heaptrack writes its capture to (default `.zigars-cache/memory/heaptrack.gz`). The run evidence JSON is written beside it as `<output>.evidence.json`.", .path_kind = "output_path" }),
});
/// Input schema for zig_heaptrack_summary: the heaptrack evidence to parse.
pub const heaptrack_summary_schema = withRequireAny(schemaWithHints(&.{
    .{ "text", "string", false },
    .{ "content", "string", false },
    .{ "path", "string", false },
}, &.{
    fieldHint("text", .{ .description = "Inline heaptrack text or exported JSON to summarize." }),
}), &.{&.{ "text", "content", "path" }});
/// Input schema for zig_valgrind_memcheck; valgrind_path must equal the
/// server-configured Valgrind executable.
pub const valgrind_memcheck_schema = schemaWithHints(&.{
    .{ "command", "string", true },
    .{ "output", "string", false },
    .{ "target", "string", false },
    .{ "apply", "boolean", false },
    .{ "timeout_ms", "integer", false },
    .{ "valgrind_path", "string", false },
}, &.{
    valgrind_path_hint,
    run_label_hint,
    fieldHint("command", .{ .description = "Command to run under Valgrind memcheck with apply=true, split into argv without a shell." }),
    fieldHint("output", .{ .description = "Workspace-relative path of the run evidence JSON (default `.zigars-cache/memory/valgrind-memcheck.json`).", .path_kind = "output_path" }),
});
/// Input schema for zig_callgrind_report: either a callgrind report to
/// summarize (text, content, or path) or a command to run under callgrind.
pub const callgrind_schema = withRequireAny(schemaWithHints(&.{
    .{ "command", "string", false },
    .{ "text", "string", false },
    .{ "content", "string", false },
    .{ "path", "string", false },
    .{ "output", "string", false },
    .{ "target", "string", false },
    .{ "apply", "boolean", false },
    .{ "timeout_ms", "integer", false },
    .{ "valgrind_path", "string", false },
}, &.{
    fieldHint("path", .{ .description = "Workspace-relative callgrind report path.", .path_kind = "input_file" }),
    valgrind_path_hint,
    run_label_hint,
    fieldHint("command", .{ .description = "Command to run under callgrind with apply=true; omit when supplying a report." }),
    fieldHint("text", .{ .description = "Inline callgrind report text to summarize." }),
    fieldHint("output", .{ .description = "Workspace-relative path Valgrind writes the callgrind profile to (default `.zigars-cache/memory/callgrind.out`). The run evidence JSON is written beside it as `<output>.evidence.json`, so the profile stays readable through `path`.", .path_kind = "output_path" }),
}), &.{&.{ "command", "text", "content", "path" }});
