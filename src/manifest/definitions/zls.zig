//! Tool definitions for the `zls` group: document lifecycle, diagnostics,
//! hover, definition, references, completion, signature help, and symbol
//! search backed by an optional ZLS subprocess on the project Zig's release
//! line (ZLS 0.17.x for Zig 0.17.x, ZLS 0.16.x for Zig 0.16.x). Tools that send LSP
//! requests carry mutates_lsp_state=true; diagnostics fall back to ast-check
//! when ZLS is unavailable. The session tracks open documents: a file read
//! from disk is re-sent to ZLS whenever it changed on disk, while unsaved text
//! supplied through `content` stays in place until the document is replaced or
//! closed with zig_document_close.
const types = @import("../types.zig");

const schema = types.schema;
const schemaWithHints = types.schemaWithHints;
const tool = types.tool;
const fieldHint = types.fieldHint;

/// Open or replace an in-memory Zig document in the ZLS session.
pub const zig_document_open = tool(.{
    .title = "Open Document in ZLS",
    .description = "Open or replace an in-memory Zig document in the ZLS session.",
    .input_schema = schema(&.{ .{ "file", "string", true }, .{ "content", "string", true } }),
    .read_only = false,
    .group = .zls,
    .risk = .{ .mutates_lsp_state = true, .executes_backend = true },
    .idempotent = true,
    .plan = .{ .zls_request = .{ .method = "textDocument/didOpen", .requires_document_sync = true, .mutates_document_state = true } },
});
/// Replace an already-open in-memory Zig document in the ZLS session.
pub const zig_document_change = tool(.{
    .title = "Change Document in ZLS",
    .description = "Replace an already-open in-memory Zig document in the ZLS session.",
    .input_schema = schema(&.{ .{ "file", "string", true }, .{ "content", "string", true } }),
    .read_only = false,
    .group = .zls,
    .risk = .{ .mutates_lsp_state = true, .executes_backend = true },
    .idempotent = true,
    .plan = .{ .zls_request = .{ .method = "textDocument/didChange", .requires_document_sync = true, .mutates_document_state = true } },
});
/// Close a Zig document in the ZLS session and drop its retained unsaved text.
pub const zig_document_close = tool(.{
    .title = "Close Document",
    .description = "Close a Zig document in the ZLS session: drops its tracked state and any unsaved text retained from zig_document_open, zig_document_change, or a content argument, and sends textDocument/didClose when ZLS is running. Later requests for the file read it from disk again. Closing a document that is not open succeeds with was_open=false.",
    .input_schema = schema(&.{.{ "file", "string", true }}),
    .read_only = false,
    .group = .zls,
    .risk = .{ .mutates_lsp_state = true, .executes_backend = true },
    .idempotent = true,
    .plan = .{ .zls_request = .{ .method = "textDocument/didClose", .mutates_document_state = true } },
});
/// Return tracked ZLS document open/version/hash/dirty metadata.
pub const zig_document_status = tool(.{
    .title = "Document Status",
    .description = "Return what the ZLS session tracks for a file: whether it is open, the LSP version last sent, whether it holds unsaved text (dirty), the content hash, retained bytes, and the open-document count and limit. Reads tracked state only; it does not open or sync the file.",
    .input_schema = schema(&.{.{ "file", "string", true }}),
    .read_only = true,
    .group = .zls,
    .plan = .{ .pure_analysis = "Reads process-local ZLS document state without sending backend requests." },
});
/// Open a Zig file in ZLS and return the latest publishDiagnostics notification when available, with ast-check fallback.
pub const zig_diagnostics = tool(.{
    .title = "File Diagnostics",
    .description = "Open a Zig file in ZLS and return the latest publishDiagnostics notification when available, with ast-check fallback.",
    .input_schema = schema(&.{ .{ "file", "string", true }, .{ "content", "string", false } }),
    .read_only = true,
    .group = .zls,
    .risk = .{ .mutates_lsp_state = true, .executes_backend = true },
    .plan = .{ .zls_request = .{ .method = "textDocument/diagnostic", .requires_document_sync = true } },
});
/// Return cached workspace diagnostics grouped by file and severity.
pub const zig_diagnostics_workspace = tool(.{
    .title = "Workspace Diagnostics",
    .description = "Return cached workspace diagnostics grouped by file and severity.",
    .input_schema = schema(&.{}),
    .read_only = true,
    .group = .zls,
    .plan = .{ .pure_analysis = "Reads cached workspace diagnostics collected from the active ZLS session." },
});
/// Get ZLS hover information for a Zig symbol.
pub const zig_hover = tool(.{
    .title = "Hover Info",
    .description = "Get ZLS hover information for a Zig symbol.",
    .input_schema = schema(&.{ .{ "file", "string", true }, .{ "content", "string", false }, .{ "line", "integer", true }, .{ "character", "integer", true } }),
    .read_only = true,
    .group = .zls,
    .risk = .{ .mutates_lsp_state = true, .executes_backend = true },
    .plan = .{ .zls_request = .{ .method = "textDocument/hover", .requires_document_sync = true, .required_capability = "hoverProvider" } },
});
/// Get ZLS definition location for a Zig symbol.
pub const zig_definition = tool(.{
    .title = "Go to Definition",
    .description = "Get ZLS definition location for a Zig symbol.",
    .input_schema = schema(&.{ .{ "file", "string", true }, .{ "content", "string", false }, .{ "line", "integer", true }, .{ "character", "integer", true } }),
    .read_only = true,
    .group = .zls,
    .risk = .{ .mutates_lsp_state = true, .executes_backend = true },
    .plan = .{ .zls_request = .{ .method = "textDocument/definition", .requires_document_sync = true, .required_capability = "definitionProvider" } },
});
/// Find ZLS references for a Zig symbol.
pub const zig_references = tool(.{
    .title = "Find References",
    .description = "Find ZLS references for a Zig symbol.",
    .input_schema = schema(&.{ .{ "file", "string", true }, .{ "content", "string", false }, .{ "line", "integer", true }, .{ "character", "integer", true }, .{ "include_declaration", "boolean", false } }),
    .read_only = true,
    .group = .zls,
    .risk = .{ .mutates_lsp_state = true, .executes_backend = true },
    .plan = .{ .zls_request = .{ .method = "textDocument/references", .requires_document_sync = true, .required_capability = "referencesProvider" } },
});
/// Get ZLS completions at a Zig source position.
pub const zig_completion = tool(.{
    .title = "Code Completion",
    .description = "Get ZLS completions at a Zig source position.",
    .input_schema = schema(&.{ .{ "file", "string", true }, .{ "content", "string", false }, .{ "line", "integer", true }, .{ "character", "integer", true } }),
    .read_only = true,
    .group = .zls,
    .risk = .{ .mutates_lsp_state = true, .executes_backend = true },
    .plan = .{ .zls_request = .{ .method = "textDocument/completion", .requires_document_sync = true, .required_capability = "completionProvider" } },
});
/// Get ZLS signature help at a Zig source position.
pub const zig_signature_help = tool(.{
    .title = "Signature Help",
    .description = "Get ZLS signature help at a Zig source position.",
    .input_schema = schema(&.{ .{ "file", "string", true }, .{ "content", "string", false }, .{ "line", "integer", true }, .{ "character", "integer", true } }),
    .read_only = true,
    .group = .zls,
    .risk = .{ .mutates_lsp_state = true, .executes_backend = true },
    .plan = .{ .zls_request = .{ .method = "textDocument/signatureHelp", .requires_document_sync = true, .required_capability = "signatureHelpProvider" } },
});
/// List ZLS document symbols for a Zig source file.
pub const zig_document_symbols = tool(.{
    .title = "Document Symbols",
    .description = "List ZLS document symbols for a Zig source file. When ZLS cannot answer, returns the parser-backed declarations instead, marked degraded=true with a fallback reason.",
    .input_schema = schema(&.{ .{ "file", "string", true }, .{ "content", "string", false } }),
    .read_only = true,
    .group = .zls,
    .risk = .{ .mutates_lsp_state = true, .executes_backend = true },
    .plan = .{ .zls_request = .{ .method = "textDocument/documentSymbol", .requires_document_sync = true, .required_capability = "documentSymbolProvider" } },
});
/// Search ZLS workspace symbols matching a query.
pub const zig_workspace_symbols = tool(.{
    .title = "Workspace Symbols",
    .description = "Search ZLS workspace symbols matching a query. When ZLS cannot answer, returns heuristic workspace declaration matches instead, marked degraded=true with a fallback reason.",
    .input_schema = types.schemaWithHints(&.{ .{ "query", "string", true }, .{ "limit", "integer", false } }, &.{
        types.fieldHint("query", .{ .description = "Symbol name or prefix to search across the workspace." }),
    }),
    .read_only = true,
    .group = .zls,
    .risk = .{ .executes_backend = true },
    .plan = .{ .zls_request = .{ .method = "workspace/symbol", .required_capability = "workspaceSymbolProvider" } },
});
