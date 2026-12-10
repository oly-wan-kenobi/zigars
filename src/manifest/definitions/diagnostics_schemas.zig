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
const run_label_hint = fieldHint("target", .{ .description = "Target label recorded with the preview and the run evidence." });
const failure_target_hint = fieldHint("target", .{ .description = "Zig target triple the failure happened on; recorded in the result." });
const binary_path_hint = fieldHint("path", .{ .description = "Workspace-relative binary artifact path.", .path_kind = "input_file" });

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
/// Input schema for zig_fuzz_plan: the label and command recorded in the plan.
pub const fuzz_plan_schema = schemaWithHints(&.{
    .{ "target", "string", false },
    .{ "command", "string", false },
}, &.{
    fieldHint("target", .{ .description = "Fuzz target label recorded in the plan." }),
    fieldHint("command", .{ .description = "Fuzz harness command recorded in the plan; never run." }),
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
    fieldHint("command", .{ .description = "Fuzz target command for afl-fuzz, run with apply=true." }),
    fieldHint("target", .{ .description = "Target label recorded with the run." }),
    fieldHint("output", .{ .description = "Workspace-relative afl-fuzz results directory (default `.zigars-cache/fuzz/afl`). The run evidence JSON is written beside it as `<output>.evidence.json`.", .path_kind = "output_path" }),
});
/// Input schema for libFuzzer runs. libFuzzer takes its corpus/dictionary inside
/// the caller-provided `command`, so the handler reads only the command, output
/// path, target label, apply gate, and timeout (no AFL-specific `corpus`/`afl_path`).
pub const libfuzzer_run_schema = schemaWithHints(&.{
    .{ "command", "string", true },
    .{ "output", "string", false },
    .{ "target", "string", false },
    .{ "apply", "boolean", false },
    .{ "timeout_ms", "integer", false },
}, &.{
    fieldHint("command", .{ .description = "libFuzzer binary command line, including corpus arguments, run with apply=true." }),
    run_label_hint,
});
/// Input schema for zig_fuzz_crash_minimize: optional crash evidence for the
/// crash identity plus the command placed in the minimization plans.
pub const fuzz_minimize_schema = schemaWithHints(&.{
    .{ "text", "string", false },
    .{ "content", "string", false },
    .{ "path", "string", false },
    .{ "command", "string", false },
}, &.{
    fieldHint("text", .{ .description = "Inline crash output the crash identity is derived from." }),
    fieldHint("command", .{ .description = "Fuzz target command placed in the returned minimization argv plans; never run." }),
});
/// Input schema for zig_binary_size: the binary artifact to measure.
pub const binary_size_schema = schemaWithHints(&.{
    .{ "path", "string", true },
}, &.{
    binary_path_hint,
});
/// Input schema for zig_binary_size_diff: the current and baseline binaries.
pub const binary_size_diff_schema = schemaWithHints(&.{
    .{ "path", "string", true },
    .{ "baseline", "string", true },
}, &.{
    fieldHint("path", .{ .description = "Workspace-relative current binary path.", .path_kind = "input_file" }),
    fieldHint("baseline", .{ .description = "Workspace-relative baseline binary path.", .path_kind = "input_file" }),
});
/// Input schema for zig_objdump_summary; objdump_path must equal the
/// server-configured llvm-objdump executable.
pub const objdump_schema = schemaWithHints(&.{
    .{ "path", "string", true },
    .{ "objdump_path", "string", false },
    .{ "target", "string", false },
    .{ "apply", "boolean", false },
    .{ "timeout_ms", "integer", false },
}, &.{
    binary_path_hint,
    run_label_hint,
    fieldHint("objdump_path", .{ .description = "Optional; must equal the server-configured llvm-objdump (`--backend-path llvm-objdump=<path>`, default `llvm-objdump` from PATH). Omit to use it." }),
});
/// Input schema for zig_dwarfdump_check; dwarfdump_path must equal the
/// server-configured llvm-dwarfdump executable.
pub const dwarfdump_schema = schemaWithHints(&.{
    .{ "path", "string", true },
    .{ "dwarfdump_path", "string", false },
    .{ "target", "string", false },
    .{ "apply", "boolean", false },
    .{ "timeout_ms", "integer", false },
}, &.{
    binary_path_hint,
    run_label_hint,
    fieldHint("dwarfdump_path", .{ .description = "Optional; must equal the server-configured llvm-dwarfdump (`--backend-path llvm-dwarfdump=<path>`, default `llvm-dwarfdump` from PATH). Omit to use it." }),
});
/// Input schema for zig_symbolize; symbolizer_path must equal the
/// server-configured llvm-symbolizer executable.
pub const symbolize_schema = schemaWithHints(&.{
    .{ "path", "string", true },
    .{ "addresses", "string", true },
    .{ "symbolizer_path", "string", false },
    .{ "target", "string", false },
    .{ "apply", "boolean", false },
    .{ "timeout_ms", "integer", false },
}, &.{
    binary_path_hint,
    run_label_hint,
    fieldHint("symbolizer_path", .{ .description = "Optional; must equal the server-configured llvm-symbolizer (`--backend-path llvm-symbolizer=<path>`, default `llvm-symbolizer` from PATH). Omit to use it." }),
    fieldHint("addresses", .{ .description = "Addresses to symbolize, separated by spaces or commas: hexadecimal (0x...) or decimal only. Any other token, such as an llvm-symbolizer option or an @response-file, is rejected." }),
});
/// Input schema for zig_qemu_test: one target per run, and a guest command or
/// a workspace binary to run under the QEMU configured for that target.
pub const qemu_test_schema = withRequireAny(schemaWithHints(&.{
    .{ "target", "string", false },
    .{ "command", "string", false },
    .{ "binary", "string", false },
    .{ "qemu_path", "string", false },
    .{ "apply", "boolean", false },
    .{ "timeout_ms", "integer", false },
}, &.{
    fieldHint("binary", .{ .description = "Workspace-relative cross-target executable path, used when command is omitted.", .path_kind = "input_file" }),
    fieldHint("qemu_path", .{ .description = "Optional; must equal the server-configured QEMU for the target (`--backend-path qemu-<arch>=<path>`, default `qemu-<arch>` from PATH). Omit to use it." }),
    fieldHint("target", .{ .description = "Zig target triple to run, such as aarch64-linux-musl; it selects the QEMU backend.", .default_string = "native" }),
    fieldHint("command", .{ .description = "Guest command line to run under QEMU, split into argv without a shell." }),
}), &.{&.{ "command", "binary" }});
/// Input schema for the cross-target planning tools (zig_cross_smoke and
/// zig_target_runtime_plan); nothing is executed.
pub const cross_plan_schema = schemaWithHints(&.{
    .{ "target", "string", false },
    .{ "targets", "string", false },
    .{ "command", "string", false },
}, &.{
    fieldHint("target", .{ .description = "Zig target triple to plan for, such as aarch64-linux-musl.", .default_string = "native" }),
    fieldHint("targets", .{ .description = "Space- or comma-separated target triples; takes precedence over target." }),
    fieldHint("command", .{ .description = "Smoke command recorded for each planned target; never run." }),
});
/// Input schema for zig_embedded_detect: a bound on the reported signals.
pub const embedded_detect_schema = schemaWithHints(&.{
    .{ "limit", "integer", false },
}, &.{
    fieldHint("limit", .{ .description = "Maximum number of embedded-project signals to return.", .default_int = 80, .minimum = 1, .maximum = types.tooling.max_result_limit }),
});
/// Input schema for the board planning tools (zig_microzig_plan and
/// zig_board_profile).
pub const board_plan_schema = schemaWithHints(&.{
    .{ "board", "string", false },
    .{ "target", "string", false },
}, &.{
    fieldHint("board", .{ .description = "Board or chip name, such as rp2040 or stm32f4." }),
    fieldHint("target", .{ .description = "Zig target triple; zig_board_profile infers one from board when omitted." }),
});
/// Input schema for zig_flash_plan: board, firmware image, and the flash
/// backend to plan for (and optionally probe).
pub const flash_plan_schema = schemaWithHints(&.{
    .{ "board", "string", false },
    .{ "target", "string", false },
    .{ "image", "string", false },
    .{ "flash_tool", "string", false },
    .{ "probe_backend", "boolean", false },
    .{ "timeout_ms", "integer", false },
}, &.{
    fieldHint("image", .{ .description = "Workspace-relative firmware image path. With flash_tool=openocd it is brace-quoted as one Tcl word; an image containing braces, backslashes, or control characters is rejected.", .path_kind = "input_file" }),
    fieldHint("flash_tool", .{ .description = "Optional flash backend: probe-rs (default), openocd, pyocd, or picotool, or the server-configured path of one of them (`--backend-path <tool>=<path>`)." }),
    fieldHint("probe_backend", .{ .description = "Run a flash-tool availability probe for this call.", .default_bool = false }),
    fieldHint("board", .{ .description = "Board or chip name, such as rp2040 or stm32f4; it is the probe-rs --chip value." }),
    fieldHint("target", .{ .description = "Zig target triple; recorded in the plan." }),
});
