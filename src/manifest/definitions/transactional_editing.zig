//! Tool definitions for patch-session transactional editing, generated-file
//! policy, and heuristic refactor operations. Source-mutating tools require
//! apply=true; revert and apply operations check preimage hashes to guard
//! against clobbering concurrent edits. Every user-provided path resolves
//! under the workspace sandbox before any read or write.
const types = @import("../types.zig");

const schema = types.schema;
const schemaWithHints = types.schemaWithHints;
const outputSchema = types.outputSchema;
const tool = types.tool;
const fieldHint = types.fieldHint;

// Shared plan strings reused across related tool families.
const patch_session = "Preview-first transactional edit session; source writes require apply=true and matching preimage evidence.";
const generated_policy = "Workspace path policy for generated, cache, derived, and vendored files.";
const refactor_preview = "Preview-first refactor mutation; writes only when apply=true and returns per-file diffs and identities.";

// Catalog hints shared by all apply-gated tools in this module.
const apply_hint = fieldHint("apply", .{ .description = "Write changes only when true.", .default_bool = false });
const mode_hint = fieldHint("mode", .{ .description = "Validation depth.", .default_string = "standard", .enum_values = &.{ "quick", "standard", "full" } });
/// Goal of a preview or apply; the apply stores it in the session's history
/// record, so its length is capped (the usecase's `max_goal_len`).
const stored_goal_hint = fieldHint("goal", .{ .description = "Short statement of what the session changes, at most 4096 bytes; it seeds the derived session id." });
/// zig_extract_decl counts lines from 1, unlike the zero-based LSP positions
/// the shared `start_line`/`end_line` default hint describes.
const extract_start_line_hint = fieldHint("start_line", .{ .description = "One-based first line of the range to extract (inclusive).", .minimum = 1 });
const extract_end_line_hint = fieldHint("end_line", .{ .description = "One-based last line of the range to extract (inclusive); at least start_line.", .minimum = 1 });

/// Create a patch-session identity with current file preimages, generated-file policy, and next action guidance.
pub const zigars_patch_session_create = tool(.{
    .title = "Create Patch Session",
    .description = "Create a patch-session identity with current file preimages, generated-file policy, and next action guidance.",
    .input_schema = schemaWithHints(&.{ .{ "goal", "string", false }, .{ "files", "array", false }, .{ "patch", "string", false }, .{ "edits", "array", false } }, &.{
        fieldHint("goal", .{ .description = "Short statement of what the session changes; it seeds the derived session id." }),
        fieldHint("files", .{ .description = "Workspace-relative files the session will edit; their current identity is captured as preimages.", .items = types.tooling.string_items, .list_encoding = .separated_text }),
        fieldHint("patch", .{ .description = "Unified diff whose +++/--- file headers name further files to capture." }),
    }),
    .read_only = true,
    .group = .agent_workflows,
    .plan = .{ .pure_analysis = "Captures workspace file identity and edit policy without writing source or running validation." },
});

/// Preview a multi-file replacement patch session with preimage hashes, generated-file policy, and unified diffs.
pub const zigars_patch_session_preview = tool(.{
    .title = "Preview Patch Session",
    .description = "Preview a multi-file replacement patch session with preimage hashes, generated-file policy, and unified diffs.",
    .input_schema = types.schemaWithHints(&.{ .{ "goal", "string", false }, .{ "session_id", "string", false }, .{ "edits", "array", true } }, &.{
        stored_goal_hint,
        types.fieldHint("session_id", .{ .description = "Session id from zigars_patch_session_create; omit to derive one from goal and edits." }),
    }),
    .output_schema = outputSchema(.patch_session),
    .read_only = true,
    .group = .formatting_and_edits,
    .plan = .{ .pure_analysis = patch_session },
});

/// Apply a previewed multi-file patch session only when expected preimages still match.
pub const zigars_patch_session_apply = tool(.{
    .title = "Apply Patch Session",
    .description = "Apply a previewed multi-file patch session only when expected preimages still match.",
    .input_schema = schemaWithHints(&.{ .{ "goal", "string", false }, .{ "session_id", "string", false }, .{ "edits", "array", true }, .{ "expected_preimages", "array", false }, .{ "apply", "boolean", false } }, &.{
        apply_hint,
        stored_goal_hint,
        types.fieldHint("session_id", .{ .description = "Session id from zigars_patch_session_create; omit to derive one from goal and edits." }),
    }),
    .read_only = false,
    .group = .formatting_and_edits,
    .risk = .{ .writes_source = true, .writes_artifacts = true, .writes_require_apply = true, .preview_by_default = true },
    // The same replacements leave the same file contents; preimage checks block a stale repeat.
    .idempotent = true,
    .plan = .{ .apply_gated_mutation = patch_session },
});

/// Run validation for a patch session or supplied changed files and return explicit skipped/failed phases.
pub const zigars_patch_session_validate = tool(.{
    .title = "Validate Patch Session",
    .description = "Run validation for a patch session or supplied changed files and return explicit skipped/failed phases.",
    .input_schema = schemaWithHints(&.{ .{ "session_id", "string", false }, .{ "changed_files", "array", false }, .{ "diff", "string", false }, .{ "edits", "array", false }, .{ "goal", "string", false }, .{ "mode", "string", false }, .{ "include_semantic", "boolean", false }, .{ "stop_on_failure", "boolean", false }, .{ "apply", "boolean", false }, .{ "output", "string", false }, .{ "timeout_ms", "integer", false } }, &.{
        mode_hint,                                                                                                             apply_hint,
        types.fieldHint("goal", .{ .description = "Short statement of the change being validated; recorded with the plan." }), types.fieldHint("include_semantic", .{ .description = "Add the semantic impact phase to the plan.", .default_bool = true }),
        types.fieldHint("session_id", .{ .description = "Session id whose changes to validate." }),
    }),
    .read_only = false,
    .group = .agent_workflows,
    .risk = .{ .writes_artifacts = true, .writes_require_apply = true, .preview_by_default = true, .executes_project_code = true, .executes_backend = true, .overwrites_files = true, .open_world = true },
    // Runs project or caller code whose effects zigars cannot bound.
    .idempotent = false,
    .plan = .{ .dynamic_command = "Delegates to the validation workflow with session-derived changed files when edits are supplied." },
});

/// Preview or revert a patch session recorded in the server-side history, restoring only files whose current hashes still match the session output.
pub const zigars_patch_session_revert = tool(.{
    .title = "Revert Patch Session",
    .description = "Preview or revert a patch session recorded in the server-side history, restoring only files whose current hashes still match the session output.",
    // Only the history this server wrote is trusted: there is no argument for
    // caller-supplied records or for another history file.
    .input_schema = schemaWithHints(&.{ .{ "session_id", "string", true }, .{ "apply", "boolean", false } }, &.{
        apply_hint,
        fieldHint("session_id", .{ .description = "Id of the applied patch session to revert, as returned by zigars_patch_session_apply. Letters, digits, '.', '_' and '-' only." }),
    }),
    .read_only = false,
    .group = .formatting_and_edits,
    .risk = .{ .writes_source = true, .writes_require_apply = true, .preview_by_default = true },
    .idempotent = true,
    .plan = .{ .apply_gated_mutation = "Rollback reads only server-written session records, re-checks edit policy and archived preimage hashes, and refuses current-hash mismatches." },
});

/// Classify a workspace path as source, generated, cache, artifact, or vendor and explain the evidence.
pub const zig_generated_file_trace = tool(.{
    .description = "Classify a workspace path as source, generated, cache, artifact, or vendor and explain the evidence.",
    .input_schema = schema(&.{.{ "path", "string", true }}),
    .read_only = true,
    .group = .trust_safety,
    .plan = .{ .pure_analysis = generated_policy },
});

/// Check file or patch paths against generated/vendor edit policy before broad edits.
pub const zigars_edit_policy_check = tool(.{
    .description = "Check file or patch paths against generated/vendor edit policy before broad edits.",
    .input_schema = schemaWithHints(&.{ .{ "files", "array", false }, .{ "patch", "string", false } }, &.{
        fieldHint("files", .{ .description = "Workspace-relative paths to check against the generated/vendor edit policy.", .items = types.tooling.string_items, .list_encoding = .separated_text }),
        fieldHint("patch", .{ .description = "Unified diff whose +++/--- file headers name further paths to check." }),
    }),
    .read_only = true,
    .group = .trust_safety,
    .plan = .{ .pure_analysis = generated_policy },
});

/// Route a generated, cache, artifact, or vendored path to likely source files and regeneration commands.
pub const zigars_generated_route = tool(.{
    .description = "Route a generated, cache, artifact, or vendored path to likely source files and regeneration commands.",
    .input_schema = types.schemaWithHints(&.{ .{ "path", "string", true }, .{ "goal", "string", false } }, &.{
        types.fieldHint("goal", .{ .description = "Description of the edit to route to a source file or regeneration step." }),
    }),
    .read_only = true,
    .group = .trust_safety,
    .plan = .{ .pure_analysis = generated_policy },
});

/// Preview or apply a heuristic top-level declaration move between Zig files with per-file diffs.
pub const zig_move_decl = tool(.{
    .title = "Move Declaration",
    .description = "Preview or apply a heuristic top-level declaration move between Zig files with per-file diffs.",
    .input_schema = schemaWithHints(&.{ .{ "source_file", "string", true }, .{ "target_file", "string", true }, .{ "name", "string", true }, .{ "apply", "boolean", false } }, &.{
        apply_hint,
        types.fieldHint("source_file", .{ .description = "Workspace-relative file that currently declares name.", .path_kind = "input_file" }),
        types.fieldHint("target_file", .{ .description = "Workspace-relative file to move the declaration into.", .path_kind = "input_file" }),
        types.fieldHint("name", .{ .description = "Top-level declaration name to move." }),
    }),
    .read_only = false,
    .group = .formatting_and_edits,
    .risk = .{ .writes_source = true, .writes_require_apply = true, .preview_by_default = true },
    // A repeated move finds no declaration left to move.
    .idempotent = true,
    .plan = .{ .apply_gated_mutation = refactor_preview },
});

/// Preview or apply a text-range declaration extraction from one Zig file to another.
pub const zig_extract_decl = tool(.{
    .title = "Extract Declaration",
    .description = "Preview or apply a text-range declaration extraction from one Zig file to another.",
    .input_schema = schemaWithHints(&.{ .{ "file", "string", true }, .{ "target_file", "string", true }, .{ "start_line", "integer", true }, .{ "end_line", "integer", true }, .{ "apply", "boolean", false } }, &.{
        apply_hint,
        types.fieldHint("target_file", .{ .description = "Workspace-relative file to extract the line range into.", .path_kind = "input_file" }),
        extract_start_line_hint,
        extract_end_line_hint,
    }),
    .read_only = false,
    .group = .formatting_and_edits,
    .risk = .{ .writes_source = true, .writes_require_apply = true, .preview_by_default = true },
    // A repeated extract reads whatever now occupies the line range.
    .idempotent = false,
    .plan = .{ .apply_gated_mutation = refactor_preview },
});

/// Preview or apply exact @import path replacements across one or more Zig files.
pub const zig_update_imports = tool(.{
    .title = "Update Imports",
    .description = "Preview or apply exact @import path replacements across one or more Zig files.",
    .input_schema = types.tooling.withRequireAny(schemaWithHints(&.{ .{ "file", "string", false }, .{ "files", "array", false }, .{ "old_import", "string", true }, .{ "new_import", "string", true }, .{ "apply", "boolean", false } }, &.{
        apply_hint,
        fieldHint("file", .{ .description = "One workspace-relative Zig file to update (combined with files).", .path_kind = "input_file" }),
        fieldHint("files", .{ .description = "Workspace-relative Zig files whose @import strings to update.", .items = types.tooling.string_items, .list_encoding = .separated_text }),
        fieldHint("old_import", .{ .description = "Exact @import string to replace, such as \"util.zig\"." }),
        fieldHint("new_import", .{ .description = "Replacement @import string." }),
    }), &.{&.{ "files", "file" }}),
    .read_only = false,
    .group = .formatting_and_edits,
    .risk = .{ .writes_source = true, .writes_require_apply = true, .preview_by_default = true },
    .idempotent = true,
    .plan = .{ .apply_gated_mutation = refactor_preview },
});

/// Preview or apply sorting and deduplication for top-level Zig @import declarations.
pub const zig_organize_imports = tool(.{
    .title = "Organize Imports",
    .description = "Preview or apply sorting and deduplication for top-level Zig @import declarations.",
    .input_schema = schemaWithHints(&.{ .{ "file", "string", true }, .{ "apply", "boolean", false } }, &.{apply_hint}),
    .read_only = false,
    .group = .formatting_and_edits,
    .risk = .{ .writes_source = true, .writes_require_apply = true, .preview_by_default = true },
    .idempotent = true,
    .plan = .{ .apply_gated_mutation = refactor_preview },
});
