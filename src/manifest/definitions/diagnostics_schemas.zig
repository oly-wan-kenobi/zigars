//! Shared input-schema and risk vocabulary for the runtime diagnostics tool
//! definitions. Splitting these private building blocks out of
//! `diagnostics.zig` keeps that file a compact, ordered list of public tool
//! declarations while leaving the emitted catalog unchanged (only `pub` tool
//! declarations contribute manifest entries; these helpers are imported back).
const types = @import("../types.zig");

const fieldHint = types.fieldHint;
const schema = types.schema;
const schemaWithHints = types.schemaWithHints;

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

/// Shared input schema for tools that parse caller-supplied diagnostic evidence
/// (text, inline content, workspace path, optional command rerun, target, and a
/// result-count limit). No backend is invoked unless command is also set.
pub const evidence_schema = types.schemaWithHints(&.{
    .{ "text", "string", false },
    .{ "content", "string", false },
    .{ "path", "string", false },
    .{ "command", "string", false },
    .{ "target", "string", false },
    .{ "limit", "integer", false },
}, &.{
    types.fieldHint("text", .{ .description = "Inline diagnostic output (crash, sanitizer, heaptrack, or fuzz) to analyze." }),
    types.fieldHint("command", .{ .description = "Command that reproduces the failure; recorded in the result, never run." }),
    types.fieldHint("target", .{ .description = "Zig target triple the failure happened on." }),
});
/// Input schema for zig_panic_trace_analyze: the shared evidence fields plus
/// the `mode` selector that picks the panic, sanitizer, or frame parser.
pub const crash_evidence_schema = schemaWithHints(&.{
    .{ "mode", "string", false },
    .{ "text", "string", false },
    .{ "content", "string", false },
    .{ "path", "string", false },
    .{ "command", "string", false },
    .{ "target", "string", false },
    .{ "limit", "integer", false },
}, &.{
    fieldHint("mode", .{ .description = "Evidence parser: \"panic\" (default) Zig panic trace; \"sanitizer\" sanitizer or crash log fusion; \"frames\" debugger or symbolized stack frames.", .default_string = "panic", .enum_values = &.{ "panic", "sanitizer", "frames" } }),
    types.fieldHint("text", .{ .description = "Inline panic, sanitizer, or debugger output to analyze." }),
    types.fieldHint("command", .{ .description = "Command that reproduces the failure; recorded, never run." }),
    types.fieldHint("target", .{ .description = "Zig target triple the failure happened on." }),
});
/// Input schema for LLDB-backed debug tools: binary and core identify the debug
/// target; lldb_path must equal the server-configured LLDB (it cannot choose a
/// different executable); probe_backend runs an availability check before planning.
pub const debug_schema = schemaWithHints(&.{
    .{ "binary", "string", false },
    .{ "core", "string", false },
    .{ "command", "string", false },
    .{ "target", "string", false },
    .{ "lldb_path", "string", false },
    .{ "apply", "boolean", false },
    .{ "timeout_ms", "integer", false },
    .{ "probe_backend", "boolean", false },
}, &.{
    fieldHint("binary", .{ .description = "Workspace-relative executable or test binary path.", .path_kind = "input_file" }),
    fieldHint("core", .{ .description = "Workspace-relative core dump path.", .path_kind = "input_file" }),
    fieldHint("lldb_path", .{ .description = "Optional; must equal the server-configured LLDB (`--backend-path lldb=<path>`, default `lldb` from PATH). Omit to use it." }),
    fieldHint("probe_backend", .{ .description = "Run an LLDB availability probe for this call.", .default_bool = false }),
    types.fieldHint("command", .{ .description = "Command that reproduces the failure, recorded in the debug plan (never run)." }),
    types.fieldHint("target", .{ .description = "Zig target triple of the binary." }),
});
/// Input schema for memory-tool runs; backend paths must equal the
/// server-configured heaptrack/Valgrind executables.
pub const memory_run_schema = schemaWithHints(&.{
    .{ "command", "string", true },
    .{ "output", "string", false },
    .{ "apply", "boolean", false },
    .{ "timeout_ms", "integer", false },
    .{ "heaptrack_path", "string", false },
    .{ "valgrind_path", "string", false },
}, &.{
    fieldHint("heaptrack_path", .{ .description = "Optional; must equal the server-configured heaptrack (`--backend-path heaptrack=<path>`, default `heaptrack` from PATH). Omit to use it." }),
    fieldHint("valgrind_path", .{ .description = "Optional; must equal the server-configured Valgrind (`--backend-path valgrind=<path>`, default `valgrind` from PATH). Omit to use it." }),
    types.fieldHint("command", .{ .description = "Command to run under heaptrack or Valgrind with apply=true, split into argv without a shell." }),
});
/// Workspace-relative callgrind report path.
pub const callgrind_schema = schemaWithHints(&.{
    .{ "command", "string", false },
    .{ "text", "string", false },
    .{ "content", "string", false },
    .{ "path", "string", false },
    .{ "output", "string", false },
    .{ "apply", "boolean", false },
    .{ "timeout_ms", "integer", false },
    .{ "valgrind_path", "string", false },
}, &.{
    fieldHint("path", .{ .description = "Workspace-relative callgrind report path.", .path_kind = "input_file" }),
    fieldHint("valgrind_path", .{ .description = "Optional; must equal the server-configured Valgrind (`--backend-path valgrind=<path>`, default `valgrind` from PATH). Omit to use it." }),
    types.fieldHint("command", .{ .description = "Command to run under callgrind with apply=true; omit when supplying a report." }),
    types.fieldHint("text", .{ .description = "Inline callgrind report text to summarize." }),
});
/// Input schema for AFL++ runs: seed corpus, output dir, the afl-fuzz path
/// (must equal the server-configured one), and a target hint.
pub const afl_run_schema = schemaWithHints(&.{
    .{ "command", "string", true },
    .{ "corpus", "string", false },
    .{ "output", "string", false },
    .{ "target", "string", false },
    .{ "apply", "boolean", false },
    .{ "timeout_ms", "integer", false },
    .{ "afl_path", "string", false },
}, &.{
    fieldHint("corpus", .{ .description = "Workspace-relative fuzz corpus directory.", .path_kind = "input_path" }),
    fieldHint("afl_path", .{ .description = "Optional; must equal the server-configured afl-fuzz (`--backend-path afl-fuzz=<path>`, default `afl-fuzz` from PATH). Omit to use it." }),
    types.fieldHint("command", .{ .description = "Fuzz target command for afl-fuzz, run with apply=true." }),
    types.fieldHint("target", .{ .description = "Target label recorded with the run." }),
});
/// Input schema for libFuzzer runs. libFuzzer takes its corpus/dictionary inside
/// the caller-provided `command`, so the handler reads only the command, output
/// path, apply gate, and timeout (no AFL-specific `corpus`/`afl_path`).
pub const libfuzzer_run_schema = types.schemaWithHints(&.{
    .{ "command", "string", true },
    .{ "output", "string", false },
    .{ "apply", "boolean", false },
    .{ "timeout_ms", "integer", false },
}, &.{
    types.fieldHint("command", .{ .description = "libFuzzer binary command line, including corpus arguments, run with apply=true." }),
});
/// Workspace-relative baseline binary path.
pub const binary_schema = schemaWithHints(&.{
    .{ "path", "string", true },
    .{ "baseline", "string", false },
    .{ "objdump_path", "string", false },
    .{ "dwarfdump_path", "string", false },
    .{ "symbolizer_path", "string", false },
    .{ "addresses", "string", false },
    .{ "apply", "boolean", false },
    .{ "timeout_ms", "integer", false },
}, &.{
    fieldHint("baseline", .{ .description = "Workspace-relative baseline binary path.", .path_kind = "input_file" }),
    fieldHint("objdump_path", .{ .description = "Optional; must equal the server-configured llvm-objdump (`--backend-path llvm-objdump=<path>`, default `llvm-objdump` from PATH). Omit to use it." }),
    fieldHint("dwarfdump_path", .{ .description = "Optional; must equal the server-configured llvm-dwarfdump (`--backend-path llvm-dwarfdump=<path>`, default `llvm-dwarfdump` from PATH). Omit to use it." }),
    fieldHint("symbolizer_path", .{ .description = "Optional; must equal the server-configured llvm-symbolizer (`--backend-path llvm-symbolizer=<path>`, default `llvm-symbolizer` from PATH). Omit to use it." }),
    fieldHint("addresses", .{ .description = "Whitespace or comma separated addresses to symbolize." }),
});
/// Workspace-relative cross-target executable path.
pub const cross_schema = schemaWithHints(&.{
    .{ "target", "string", false },
    .{ "targets", "string", false },
    .{ "command", "string", false },
    .{ "binary", "string", false },
    .{ "qemu_path", "string", false },
    .{ "apply", "boolean", false },
    .{ "timeout_ms", "integer", false },
}, &.{
    fieldHint("binary", .{ .description = "Workspace-relative cross-target executable path.", .path_kind = "input_file" }),
    fieldHint("qemu_path", .{ .description = "Optional; must equal the server-configured QEMU for the target (`--backend-path qemu-<arch>=<path>`, default `qemu-<arch>` from PATH). Omit to use it." }),
    types.fieldHint("target", .{ .description = "Zig target triple to run, such as aarch64-linux-musl.", .default_string = "native" }),
    types.fieldHint("targets", .{ .description = "Space- or comma-separated target triples; takes precedence over target." }),
    types.fieldHint("command", .{ .description = "Guest command line to run under QEMU, split into argv without a shell." }),
});
/// Workspace-relative firmware image path.
pub const embedded_schema = schemaWithHints(&.{
    .{ "board", "string", false },
    .{ "target", "string", false },
    .{ "image", "string", false },
    .{ "flash_tool", "string", false },
    .{ "probe_backend", "boolean", false },
    .{ "timeout_ms", "integer", false },
    .{ "limit", "integer", false },
}, &.{
    fieldHint("image", .{ .description = "Workspace-relative firmware image path.", .path_kind = "input_file" }),
    fieldHint("flash_tool", .{ .description = "Optional flash backend: probe-rs (default), openocd, pyocd, or picotool, or the server-configured path of one of them (`--backend-path <tool>=<path>`)." }),
    fieldHint("probe_backend", .{ .description = "Run a flash-tool availability probe for this call.", .default_bool = false }),
    types.fieldHint("board", .{ .description = "Board or chip name, such as rp2040 or stm32f4; it selects the default target and the probe-rs --chip value." }),
    types.fieldHint("target", .{ .description = "Zig target triple; defaults to one inferred from board." }),
});
