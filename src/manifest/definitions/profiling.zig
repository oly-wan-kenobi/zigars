//! Tool definitions for the `profiling` group: workflow planning, user-command
//! execution, and zflame/diff-folded SVG rendering. zig_profile_run executes an
//! explicit user-supplied argv without a shell; zig_flamegraph and
//! zig_flamegraph_diff invoke configured optional backends (zflame, diff-folded)
//! and write workspace artifacts — both carry executes_backend risk. All write
//! paths use explicit output paths within the workspace sandbox; without
//! apply=true they must lie under .zigars-cache/ or zig-out/, and source files
//! are refused even with apply=true.
const types = @import("../types.zig");

const schema = types.schema;
const schemaWithHints = types.schemaWithHints;
const tool = types.tool;
const fieldHint = types.fieldHint;
// Format names are sourced from backend_contracts to keep allowed values in sync
// with the zflame backend definition rather than duplicating them here.
const backend_contracts = @import("../../domain/zig/backend_contracts.zig");

/// Shared `apply` hint for the flamegraph artifact writers.
const artifact_apply_hint = fieldHint("apply", .{ .description = "Set true to write outside .zigars-cache/ and zig-out/ or under another extension; the write may replace an existing non-source file. Source files are refused either way.", .default_bool = false });
/// Shared plan text for the flamegraph artifact writers.
const artifact_plan = "Writes the requested artifact under .zigars-cache/ or zig-out/, or elsewhere only with apply=true, using a configured backend; never writes Zig, ZON, or C-family source.";

/// Return structured external-capture plans and zflame rendering next steps without running profilers.
pub const zig_profile_plan = tool(.{
    .description = "Return structured external-capture plans and zflame rendering next steps without running profilers.",
    .input_schema = schemaWithHints(&.{ .{ "binary", "string", false }, .{ "platform", "string", false }, .{ "output_prefix", "string", false } }, &.{
        fieldHint("platform", .{ .description = "Requested platform override; omitted means use zigars' detected host platform." }),
        fieldHint("output_prefix", .{ .description = "Workspace-relative prefix used in suggested capture/render artifact paths.", .path_kind = "output_path" }),
        types.fieldHint("binary", .{ .description = "Workspace-relative executable to profile.", .path_kind = "input_file" }),
    }),
    .read_only = true,
    .group = .profiling,
    .plan = .{ .pure_analysis = "Profiling workflow planner; returns structured external capture suggestions and rendering next steps without running profilers." },
});
/// Run an explicit user-provided profiler command in the workspace after splitting argv without a shell.
/// Apply-gated: without apply=true it previews the resolved argv and env policy
/// instead of executing. The child environment is scrubbed to an allowlist so
/// secrets in the server's environment never reach the agent-chosen command.
pub const zig_profile_run = tool(.{
    .description = "Run an explicit user-provided profiler command in the workspace after splitting argv without a shell. Previews unless apply=true; the child environment is scrubbed to a minimal allowlist.",
    .input_schema = types.schemaWithHints(&.{ .{ "command", "string", true }, .{ "apply", "boolean", false }, .{ "timeout_ms", "integer", false } }, &.{
        types.fieldHint("command", .{ .description = "Profiler command line to run with apply=true, split into argv without a shell." }),
    }),
    .read_only = false,
    .group = .profiling,
    .risk = .{ .writes_artifacts = true, .executes_project_code = true, .executes_user_command = true, .writes_require_apply = true, .preview_by_default = true, .open_world = true },
    // Runs project or caller code whose effects zigars cannot bound.
    .idempotent = false,
    .plan = .{ .apply_gated_mutation = "Runs the explicit user profiler argv only when apply=true; otherwise previews the resolved argv and the environment allowlist without executing." },
});
/// Render captured profiler output to SVG through zflame with explicit format
/// and auditable artifact metadata. Without apply=true the SVG goes only under
/// an artifact root; source files are never written.
pub const zig_flamegraph = tool(.{
    .description = "Render captured profiler output to SVG through zflame with explicit format and auditable artifact metadata. Without apply=true the output must be a .svg under .zigars-cache/ or zig-out/; source files are never overwritten.",
    .input_schema = schemaWithHints(&.{ .{ "format", "string", true }, .{ "input", "string", true }, .{ "output", "string", true }, .{ "title", "string", false }, .{ "subtitle", "string", false }, .{ "colors", "string", false }, .{ "width", "integer", false }, .{ "min_width", "integer", false }, .{ "hash", "boolean", false }, .{ "apply", "boolean", false } }, &.{
        fieldHint("format", .{ .description = "Explicit profiler input format passed to zflame.", .enum_values = backend_contracts.zflame_format_names[0..] }),
        fieldHint("output", .{ .description = "Workspace-relative SVG output path, for example .zigars-cache/profile/flame.svg. Without apply=true it must end in .svg under .zigars-cache/ or zig-out/; Zig, ZON, and C-family sources and .git/ are always refused.", .path_kind = "output_path" }),
        artifact_apply_hint,
        fieldHint("colors", .{ .description = "zflame color palette passed as --colors=<palette>." }),
        fieldHint("width", .{ .description = "SVG width passed as --width=<pixels>.", .minimum = 1 }),
        fieldHint("min_width", .{ .description = "Minimum frame width passed as --min-width=<pixels>.", .minimum = 1 }),
        types.fieldHint("title", .{ .description = "Title rendered at the top of the flamegraph." }),
        types.fieldHint("subtitle", .{ .description = "Subtitle rendered under the title." }),
    }),
    .read_only = false,
    .group = .profiling,
    .risk = .{ .writes_artifacts = true, .executes_backend = true, .overwrites_files = true },
    .idempotent = true,
    .plan = .{ .workspace_artifact = artifact_plan },
});

/// Create an auditable differential folded stack through diff-folded, then
/// render it through zflame recursive. The same artifact-root rule applies to
/// the SVG and to the intermediate folded file.
pub const zig_flamegraph_diff = tool(.{
    .description = "Create an auditable differential folded stack through diff-folded, then render it through zflame recursive. Without apply=true the SVG and the .folded intermediate must stay under .zigars-cache/ or zig-out/; source files are never overwritten.",
    .input_schema = schemaWithHints(&.{ .{ "before", "string", true }, .{ "after", "string", true }, .{ "output", "string", true }, .{ "intermediate", "string", false }, .{ "title", "string", false }, .{ "subtitle", "string", false }, .{ "colors", "string", false }, .{ "width", "integer", false }, .{ "min_width", "integer", false }, .{ "hash", "boolean", false }, .{ "apply", "boolean", false } }, &.{
        fieldHint("output", .{ .description = "Workspace-relative SVG output path, for example .zigars-cache/profile/diff.svg. Without apply=true it must end in .svg under .zigars-cache/ or zig-out/; Zig, ZON, and C-family sources and .git/ are always refused.", .path_kind = "output_path" }),
        fieldHint("intermediate", .{ .description = "Optional workspace-relative folded diff output path; defaults to .zigars-cache/profile/diff-<n>.folded. Without apply=true it must end in .folded under .zigars-cache/ or zig-out/.", .path_kind = "output_path" }),
        artifact_apply_hint,
        fieldHint("colors", .{ .description = "zflame color palette passed as --colors=<palette>." }),
        fieldHint("width", .{ .description = "SVG width passed as --width=<pixels>.", .minimum = 1 }),
        fieldHint("min_width", .{ .description = "Minimum frame width passed as --min-width=<pixels>.", .minimum = 1 }),
        types.fieldHint("title", .{ .description = "Title rendered at the top of the flamegraph." }),
        types.fieldHint("subtitle", .{ .description = "Subtitle rendered under the title." }),
    }),
    .read_only = false,
    .group = .profiling,
    .risk = .{ .writes_artifacts = true, .executes_backend = true, .overwrites_files = true },
    .idempotent = true,
    .plan = .{ .workspace_artifact = artifact_plan },
});
