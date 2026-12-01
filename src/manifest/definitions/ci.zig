//! Tool definitions for the `ci_artifacts` group: CI annotation conversion,
//! JUnit XML generation, and multi-binary matrix checks.
//! All three tools execute backend commands and therefore carry executes_backend
//! risk. zig_matrix_check runs `zig build test` once per Zig toolchain; it runs
//! only toolchains configured at server startup (`--zig-path` and
//! `--extra-zig-path`) and keeps its conservative executes_user_command flag.
const types = @import("../types.zig");

const schema = types.schema;
const schemaWithHints = types.schemaWithHints;
const tool = types.tool;
const fieldHint = types.fieldHint;

/// Convert diagnostics/check output into CI annotation records.
pub const zig_ci_annotations = tool(.{
    .description = "Convert diagnostics/check output into CI annotation records.",
    .input_schema = schema(&.{ .{ "file", "string", true }, .{ "timeout_ms", "integer", false } }),
    .read_only = true,
    .group = .ci_artifacts,
    .risk = .{ .executes_backend = true },
    .plan = .{ .dynamic_command = "Backend-backed workflow whose exact argv depends on runtime arguments, workspace state, or configured helper paths." },
});
/// Run Zig tests and return a command-level JUnit XML artifact with raw output metadata.
pub const zig_junit = tool(.{
    .description = "Run Zig tests and return a command-level JUnit XML artifact with raw output metadata.",
    .input_schema = types.schemaWithHints(&.{ .{ "file", "string", false }, .{ "filter", "string", false }, .{ "args", "string", false }, .{ "timeout_ms", "integer", false } }, &.{
        types.fieldHint("filter", .{ .description = "file only: test name filter passed as --test-filter." }),
    }),
    .read_only = true,
    .group = .ci_artifacts,
    .risk = .{ .writes_artifacts = true, .executes_project_code = true, .executes_backend = true, .open_world = true },
    // Runs project or caller code whose effects zigars cannot bound.
    .idempotent = false,
    .plan = .{ .dynamic_command = "Backend-backed workflow whose exact argv depends on runtime arguments, workspace state, or configured helper paths." },
});
/// Run build/test checks across configured Zig binaries with direct per-entry status fields.
pub const zig_matrix_check = tool(.{
    .description = "Run `zig build test` with each Zig toolchain configured at server startup (--zig-path and --extra-zig-path) and return per-entry status fields.",
    .input_schema = schemaWithHints(&.{ .{ "zig_paths", "string", false }, .{ "args", "string", false }, .{ "timeout_ms", "integer", false } }, &.{
        fieldHint("zig_paths", .{ .description = "Optional comma or space separated subset of the configured toolchains (--zig-path or an --extra-zig-path value). Other paths are refused. Omit to run every configured toolchain." }),
    }),
    .read_only = false,
    .group = .ci_artifacts,
    .risk = .{ .writes_artifacts = true, .executes_project_code = true, .executes_user_command = true, .executes_backend = true, .open_world = true },
    // Runs project or caller code whose effects zigars cannot bound.
    .idempotent = false,
    .plan = .{ .dynamic_command = "Backend-backed workflow whose exact argv depends on runtime arguments, workspace state, or configured helper paths." },
});
