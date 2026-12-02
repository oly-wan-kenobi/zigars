//! Tool definitions for the `formatting_and_edits` group: zig fmt, fmt check,
//! content-patch preview, and ZLS-backed rename/code-action tools. Source-mutating
//! tools require apply=true. ZLS-backed tools carry mutates_lsp_state risk because
//! they synchronize a document into the ZLS session before making the request.
const types = @import("../types.zig");

const schema = types.schema;
const schemaWithHints = types.schemaWithHints;
const tool = types.tool;
const fieldHint = types.fieldHint;

/// Format a Zig file or caller-supplied buffer; writes source only when apply=true.
pub const zig_format = tool(.{
    .title = "Format Zig Source",
    .description = "Format a Zig file or supplied buffer. Returns preview by default; writes the source file only with apply=true.",
    .input_schema = schema(&.{ .{ "file", "string", true }, .{ "apply", "boolean", false }, .{ "content", "string", false }, .{ "timeout_ms", "integer", false } }),
    .read_only = false,
    .group = .formatting_and_edits,
    .risk = .{ .writes_source = true, .writes_artifacts = true, .writes_require_apply = true, .preview_by_default = true, .executes_backend = true },
    .idempotent = true,
    .plan = .{ .apply_gated_mutation = "Preview-first workspace mutation; writes only when apply=true and reports risk metadata before changes." },
});
/// Run `zig fmt --check` on a workspace file or directory.
pub const zig_format_check = tool(.{
    .title = "Check Zig Formatting",
    .description = "Run `zig fmt --check` on a workspace file or directory.",
    .input_schema = schema(&.{ .{ "path", "string", true }, .{ "timeout_ms", "integer", false } }),
    .read_only = true,
    .group = .formatting_and_edits,
    .risk = .{ .executes_backend = true },
    .plan = .{ .exact_command = .{ .required_path = &.{ "fmt", "--check" } } },
});
/// Preview a replacement-content patch with hashes and unified diff; writes only with apply=true.
pub const zig_patch_preview = tool(.{
    .title = "Preview File Replacement",
    .description = "Preview a replacement-content patch with hashes and unified diff; writes only with apply=true.",
    .input_schema = schema(&.{ .{ "file", "string", true }, .{ "content", "string", true }, .{ "apply", "boolean", false } }),
    .read_only = false,
    .group = .formatting_and_edits,
    .risk = .{ .writes_source = true, .writes_require_apply = true, .preview_by_default = true },
    // Writes the complete supplied content, so a repeat leaves the same file.
    .idempotent = true,
    .plan = .{ .apply_gated_mutation = "Preview-first workspace mutation; writes only when apply=true and reports risk metadata before changes." },
});
/// Preview a ZLS workspace edit for a symbol rename.
pub const zig_rename = tool(.{
    .title = "Preview Rename",
    .description = "Preview the ZLS workspace edit for a symbol rename. Does not write source files.",
    .input_schema = types.schemaWithHints(&.{ .{ "file", "string", true }, .{ "content", "string", false }, .{ "line", "integer", true }, .{ "character", "integer", true }, .{ "new_name", "string", true } }, &.{
        types.fieldHint("new_name", .{ .description = "New identifier for the symbol at line and character." }),
    }),
    .read_only = true,
    .group = .formatting_and_edits,
    .risk = .{ .mutates_lsp_state = true, .executes_backend = true },
    .plan = .{ .zls_request = .{ .method = "textDocument/rename", .requires_document_sync = true, .required_capability = "renameProvider" } },
});
/// Get ZLS code actions for a range.
pub const zig_code_actions = tool(.{
    .title = "Code Actions",
    .description = "Get ZLS code actions for a range.",
    .input_schema = schema(&.{ .{ "file", "string", true }, .{ "content", "string", false }, .{ "start_line", "integer", true }, .{ "start_char", "integer", true }, .{ "end_line", "integer", true }, .{ "end_char", "integer", true } }),
    .read_only = true,
    .group = .formatting_and_edits,
    .risk = .{ .mutates_lsp_state = true, .executes_backend = true },
    .plan = .{ .zls_request = .{ .method = "textDocument/codeAction", .requires_document_sync = true, .required_capability = "codeActionProvider" } },
});
/// Preview one ZLS code action by index; never writes source files.
pub const zig_code_action_preview = tool(.{
    .title = "Preview Code Action",
    .description = "Preview one ZLS code action by index. Does not write source files.",
    .input_schema = types.schemaWithHints(&.{ .{ "file", "string", true }, .{ "content", "string", false }, .{ "start_line", "integer", true }, .{ "start_char", "integer", true }, .{ "end_line", "integer", true }, .{ "end_char", "integer", true }, .{ "action_index", "integer", true } }, &.{
        types.fieldHint("action_index", .{ .description = "Zero-based index of the code action to preview, from zig_code_actions.", .minimum = 0, .maximum = 1000 }),
    }),
    .read_only = true,
    .group = .formatting_and_edits,
    .risk = .{ .mutates_lsp_state = true, .executes_backend = true },
    .plan = .{ .zls_request = .{ .method = "textDocument/codeAction", .requires_document_sync = true, .required_capability = "codeActionProvider" } },
});
