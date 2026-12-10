//! Input schemas for the fuzzing, binary-inspection, emulator, cross-target
//! and embedded tool definitions in `diagnostics.zig`, split out of
//! `diagnostics_schemas.zig` so each schema module stays a compact private
//! building block. The same rule applies: each schema declares exactly the
//! arguments its handlers read.
const types = @import("../types.zig");
const diagnostics_schemas = @import("diagnostics_schemas.zig");

const fieldHint = types.fieldHint;
const schemaWithHints = types.schemaWithHints;
const withRequireAny = types.tooling.withRequireAny;
const run_label_hint = diagnostics_schemas.run_label_hint;

const binary_path_hint = fieldHint("path", .{ .description = "Workspace-relative binary artifact path.", .path_kind = "input_file" });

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
