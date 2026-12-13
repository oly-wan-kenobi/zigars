//! MCP adapters for ZLS/editor workflows, including formatting, document sync,
//! LSP position requests, and static-source fallbacks.
const std = @import("std");
const command_timeouts = @import("../../../domain/command_timeouts.zig");
const mcp = @import("mcp");

const app_context = @import("../../../app/context.zig");
const ports = @import("../../../app/ports.zig");
const editing_workflows = @import("../../../app/usecases/editing/workflows.zig");
const code_intel = @import("../../../app/usecases/zls/code_intel.zig");
const source_summary_usecase = @import("../../../app/usecases/static_analysis/source_summary.zig");
const zls_workflows = @import("../../../app/usecases/zls/workflows.zig");
const zls_fallback = @import("zls_fallback.zig");
const mcp_errors = @import("../errors.zig");
const mcp_result = @import("../result.zig");

/// Formats a workspace Zig file and optionally applies the rewritten contents.
pub fn zigFormat(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    const file = argString(args, "file") orelse return mcp_errors.missingArgument(allocator, "zig_format", "file", "string");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const value = editing_workflows.formatValue(scratch, context.coreCommands() catch |err| return contextError(allocator, "zig_format", "editing_format_context", err), file, argString(args, "content"), argBool(args, "apply", false), toolTimeout(context, args)) catch |err| return formatError(allocator, file, err);
    return mcp_result.structured(allocator, value);
}

/// Checks formatting for a workspace path without modifying files.
pub fn zigFormatCheck(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    const path = argString(args, "path") orelse return mcp_errors.missingArgument(allocator, "zig_format_check", "path", "string");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const value = editing_workflows.formatCheckValue(scratch, context.coreCommands() catch |err| return contextError(allocator, "zig_format_check", "editing_format_context", err), path, toolTimeout(context, args)) catch |err| return workflowError(allocator, "zig_format_check", "format_check", path, err);
    return mcp_result.structured(allocator, value);
}

/// Previews or applies caller-supplied replacement content through editing policy.
pub fn zigPatchPreview(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const file = argString(args, "file") orelse return mcp_errors.missingArgument(allocator, "zig_patch_preview", "file", "string");
    const content = argString(args, "content") orelse return mcp_errors.missingArgument(allocator, "zig_patch_preview", "content", "string");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const value = editing_workflows.patchPreviewValue(scratch, context.coreCommands() catch |err| return contextError(allocator, "zig_patch_preview", "editing_patch_context", err), file, content, argBool(args, "apply", false)) catch |err| return workflowError(allocator, "zig_patch_preview", "patch_preview", file, err);
    return mcp_result.structured(allocator, value);
}

/// Opens/syncs a document snapshot for downstream ZLS requests.
pub fn zigDocumentOpen(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    return documentSync(allocator, context, args, "zig_document_open", "textDocument/didOpen");
}

/// Replaces/syncs a document snapshot for downstream ZLS requests.
pub fn zigDocumentChange(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    return documentSync(allocator, context, args, "zig_document_change", "textDocument/didChange");
}

/// Closes a document in the ZLS session: drops its tracked state and retained
/// unsaved text and sends didClose when ZLS is running.
pub fn zigDocumentClose(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const tool_name = "zig_document_close";
    const method = "textDocument/didClose";
    const file = argString(args, "file") orelse return mcp_errors.missingArgument(allocator, tool_name, "file", "string");
    const zls_ctx = context.zls() catch |err| return contextError(allocator, tool_name, "zls_context", err);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const value = zls_workflows.documentCloseValue(scratch, zls_ctx, tool_name, file) catch |err| return zlsPortError(allocator, context, tool_name, method, file, err);
    return mcp_result.structured(allocator, value);
}

/// Returns what the ZLS session tracks for a document (open, version, dirty,
/// hash) without opening or syncing it.
pub fn zigDocumentStatus(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    const tool_name = "zig_document_status";
    const file = argString(args, "file") orelse return mcp_errors.missingArgument(allocator, tool_name, "file", "string");
    const zls_ctx = context.zls() catch |err| return contextError(allocator, tool_name, "zls_context", err);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const value = zls_workflows.documentStatusValue(scratch, zls_ctx, file) catch |err| return zlsPortError(allocator, context, tool_name, "document_status", file, err);
    return mcp_result.structured(allocator, value);
}

/// Handles MCP `zig_hover` requests by delegating to app logic and shaping owned results/errors.
pub fn zigHover(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    return positionTool(allocator, context, args, "zig_hover", "textDocument/hover");
}

/// Handles MCP `zig_definition` requests by delegating to app logic and shaping owned results/errors.
pub fn zigDefinition(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    return positionTool(allocator, context, args, "zig_definition", "textDocument/definition");
}

/// Handles MCP `zig_references` requests by delegating to app logic and shaping owned results/errors.
pub fn zigReferences(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    return positionTool(allocator, context, args, "zig_references", "textDocument/references");
}

/// Handles MCP `zig_completion` requests by delegating to app logic and shaping owned results/errors.
pub fn zigCompletion(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    return positionTool(allocator, context, args, "zig_completion", "textDocument/completion");
}

/// Handles MCP `zig_signature_help` requests by delegating to app logic and shaping owned results/errors.
pub fn zigSignatureHelp(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    return positionTool(allocator, context, args, "zig_signature_help", "textDocument/signatureHelp");
}

/// Returns document symbols from ZLS. When ZLS is unavailable, lacks the
/// capability, fails the request, or answers with an LSP error, it answers
/// from the parser-based declaration summary instead, marked `degraded: true`
/// with a `fallback` object (see zls_fallback.zig). Argument and sandbox
/// errors, and a valid (even empty) ZLS answer, are returned as-is.
pub fn zigDocumentSymbols(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    const tool_name = "zig_document_symbols";
    const method = "textDocument/documentSymbol";
    const zls_ctx = context.zls() catch |err| return contextError(allocator, tool_name, "zls_context", err);
    var outcome = code_intel.fileOnly(allocator, zls_ctx, .{
        .method = method,
        .file = argString(args, "file"),
        .content = argString(args, "content"),
    }) catch return error.OutOfMemory;
    defer outcome.deinit(allocator);
    const reason = switch (outcome) {
        .ok => |response| if (try lspAnswerFailed(allocator, response.payload)) "zls_error_response" else return lspStructuredTool(allocator, response.method, response.payload),
        .err => |failure| fallbackReason(failure, context.zls_state.running) orelse return zlsFailureResult(allocator, context, tool_name, method, argString(args, "file"), failure),
    };
    const static_ctx = context.staticAnalysis() catch |err| return contextError(allocator, tool_name, "static_analysis_context", err);
    return zls_fallback.documentSymbols(allocator, static_ctx, args, .{ .tool = tool_name, .method = method, .reason = reason });
}

/// Searches ZLS workspace symbols. When ZLS cannot answer (the same cases as
/// `zig_document_symbols`), it answers from the heuristic workspace
/// declaration scan instead, marked `degraded: true` with a `fallback` object.
pub fn zigWorkspaceSymbols(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    const tool_name = "zig_workspace_symbols";
    const method = "workspace/symbol";
    const query = argString(args, "query") orelse return mcp_errors.missingArgument(allocator, tool_name, "query", "string");
    const zls_ctx = context.zls() catch |err| return contextError(allocator, tool_name, "zls_context", err);
    var outcome = code_intel.workspaceSymbols(allocator, zls_ctx, .{ .query = query }) catch return error.OutOfMemory;
    defer outcome.deinit(allocator);
    const reason = switch (outcome) {
        .ok => |response| if (try lspAnswerFailed(allocator, response.payload)) "zls_error_response" else return lspStructuredTool(allocator, response.method, response.payload),
        .err => |failure| fallbackReason(failure, context.zls_state.running) orelse return zlsFailureResult(allocator, context, tool_name, method, null, failure),
    };
    const static_ctx = context.staticAnalysis() catch |err| return contextError(allocator, tool_name, "static_analysis_context", err);
    return zls_fallback.workspaceSymbols(allocator, static_ctx, args, .{ .tool = tool_name, .method = method, .reason = reason });
}

/// Machine-readable reason a ZLS failure is answered by a fallback, or null
/// when the failure is the caller's (missing argument, a path outside the
/// workspace, an oversized document) and is reported as-is. `zls_running` is
/// whether the session was up when the call began: if it was not, a failed
/// sync is the gateway's failed restart (a missing ZLS binary surfaces as
/// FileNotFound), so the reason is `zls_unavailable`.
fn fallbackReason(failure: code_intel.Failure, zls_running: bool) ?[]const u8 {
    return switch (failure) {
        .unavailable => "zls_unavailable",
        .unsupported_capability => "zls_unsupported_capability",
        .invalid_response => "zls_invalid_response",
        .missing_file, .invalid_action_index => null,
        .sync_failed, .request_failed => |port_failure| if (callerPortError(port_failure.err))
            null
        else if (port_failure.err == error.Unavailable or !zls_running)
            "zls_unavailable"
        else
            "zls_request_failed",
    };
}

/// True for gateway errors caused by the request's file or content (sandbox
/// rejections and document/retention limits), by memory exhaustion, or by the
/// client cancelling the call, rather than by ZLS itself. A cancelled call
/// gets no fallback: it is answered as cancelled.
fn callerPortError(err: anyerror) bool {
    return err == error.OutOfMemory or err == error.Cancelled or err == error.PathOutsideWorkspace or err == error.PathTooLong or err == error.EmptyPath or err == error.UnsafeWindowsPath or
        err == error.DocumentTooLarge or err == error.OpenDocumentLimitExceeded or err == error.RetainedContentLimitExceeded;
}

/// True when a raw ZLS response is not a usable answer: unparseable JSON, a
/// non-object payload, or a JSON-RPC `error` member. A `result` of null or an
/// empty array is a valid answer.
fn lspAnswerFailed(allocator: std.mem.Allocator, payload: []const u8) error{OutOfMemory}!bool {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, payload, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return true,
    };
    defer parsed.deinit();
    return switch (parsed.value) {
        .object => |object| object.get("error") != null,
        else => true,
    };
}

/// Handles MCP `zig_code_actions` requests by delegating to app logic and shaping owned results/errors.
pub fn zigCodeActions(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    return rangeTool(allocator, context, args, "zig_code_actions");
}

/// Handles MCP `zig_code_action_preview` requests by delegating to app logic and shaping owned results/errors.
pub fn zigCodeActionPreview(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    // This tool is preview-only and does not register an `apply` argument, so it
    // never writes source. Central validation rejects an `apply` argument before
    // the handler runs, so no apply-gate guard is needed here.
    const file = argString(args, "file") orelse return mcp_errors.missingArgument(allocator, "zig_code_action_preview", "file", "string");
    const start_line = argIntRequired(args, "start_line") orelse return mcp_errors.missingArgument(allocator, "zig_code_action_preview", "start_line", "integer");
    const start_char = argIntRequired(args, "start_char") orelse return mcp_errors.missingArgument(allocator, "zig_code_action_preview", "start_char", "integer");
    const end_line = argIntRequired(args, "end_line") orelse return mcp_errors.missingArgument(allocator, "zig_code_action_preview", "end_line", "integer");
    const end_char = argIntRequired(args, "end_char") orelse return mcp_errors.missingArgument(allocator, "zig_code_action_preview", "end_char", "integer");
    const action_index = argIntRequired(args, "action_index") orelse return mcp_errors.missingArgument(allocator, "zig_code_action_preview", "action_index", "integer");
    const zls_ctx = context.zls() catch |err| return contextError(allocator, "zig_code_action_preview", "zls_context", err);
    var outcome = code_intel.codeActionSelection(allocator, zls_ctx, .{
        .file = file,
        .content = argString(args, "content"),
        .start_line = start_line,
        .start_character = start_char,
        .end_line = end_line,
        .end_character = end_char,
        .action_index = action_index,
    }) catch return error.OutOfMemory;
    defer outcome.deinit(allocator);
    return switch (outcome) {
        .ok => |response| lspStructuredTool(allocator, response.method, response.payload),
        .err => |failure| zlsFailureResult(allocator, context, "zig_code_action_preview", "textDocument/codeAction", file, failure),
    };
}

/// Handles MCP `zig_rename` requests by delegating to app logic and shaping owned results/errors.
pub fn zigRename(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    // This tool is preview-only and does not register an `apply` argument, so it
    // never writes source. Central validation rejects an `apply` argument before
    // the handler runs, so no apply-gate guard is needed here.
    const file = argString(args, "file") orelse return mcp_errors.missingArgument(allocator, "zig_rename", "file", "string");
    const line = argIntRequired(args, "line") orelse return mcp_errors.missingArgument(allocator, "zig_rename", "line", "integer");
    const character = argIntRequired(args, "character") orelse return mcp_errors.missingArgument(allocator, "zig_rename", "character", "integer");
    const new_name = argString(args, "new_name") orelse return mcp_errors.missingArgument(allocator, "zig_rename", "new_name", "string");
    const zls_ctx = context.zls() catch |err| return contextError(allocator, "zig_rename", "zls_context", err);
    var outcome = code_intel.rename(allocator, zls_ctx, .{
        .file = file,
        .content = argString(args, "content"),
        .line = line,
        .character = character,
        .new_name = new_name,
    }) catch return error.OutOfMemory;
    defer outcome.deinit(allocator);
    return switch (outcome) {
        .ok => |response| lspStructuredTool(allocator, response.method, response.payload),
        .err => |failure| zlsFailureResult(allocator, context, "zig_rename", "textDocument/rename", file, failure),
    };
}

/// Returns diagnostics from ZLS: the answer to a pull `textDocument/diagnostic`
/// request when ZLS advertises `diagnosticProvider`, else (ZLS 0.16 and 0.17)
/// the `textDocument/publishDiagnostics` notification ZLS pushes for the file
/// after the sync, as `result.items` with `delivery: "push"`. When ZLS cannot
/// answer (the same cases as `zig_document_symbols`), it runs `zig ast-check`
/// on the saved file instead, marked `degraded: true` with a `fallback` object
/// (see zls_fallback.zig). Inline `content` gets no fallback, because
/// ast-check would check the saved file rather than the text sent. Argument
/// and sandbox errors, and a valid ZLS answer, are returned as-is.
pub fn zigDiagnostics(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    const tool_name = "zig_diagnostics";
    const method = code_intel.pull_diagnostics_method;
    const file = argString(args, "file") orelse return mcp_errors.missingArgument(allocator, tool_name, "file", "string");
    const content = argString(args, "content");
    const zls_ctx = context.zls() catch |err| return contextError(allocator, tool_name, "zls_context", err);
    var outcome = code_intel.diagnostics(allocator, zls_ctx, .{ .file = file, .content = content }) catch return error.OutOfMemory;
    defer outcome.deinit(allocator);
    const reason: []const u8 = switch (outcome) {
        .ok => |response| reason: {
            if (std.mem.eql(u8, response.method, code_intel.pushed_diagnostics_method)) {
                if (try pushedDiagnosticsResult(allocator, response.payload)) |result| return result;
                if (content != null) return invalidZlsResponse(allocator, tool_name, response.method, "publishDiagnostics notification without a diagnostics array");
                break :reason "zls_invalid_response";
            }
            if (content == null and try lspAnswerFailed(allocator, response.payload)) break :reason "zls_error_response";
            return lspStructuredTool(allocator, response.method, response.payload);
        },
        .err => |failure| (if (content == null) fallbackReason(failure, context.zls_state.running) else null) orelse return zlsFailureResult(allocator, context, tool_name, method, file, failure),
    };
    const core_ctx = context.coreCommands() catch |err| return contextError(allocator, tool_name, "core_context", err);
    return zls_fallback.diagnostics(allocator, core_ctx, args, .{ .tool = tool_name, .method = method, .reason = reason });
}

/// Shapes a pushed `textDocument/publishDiagnostics` notification like a pull
/// answer: `result` is `{kind: "full", items}` with the pushed diagnostics, and
/// `delivery: "push"` says where they came from. Null when the notification
/// has no `params.diagnostics` array.
fn pushedDiagnosticsResult(allocator: std.mem.Allocator, payload: []const u8) mcp.tools.ToolError!?mcp.tools.ToolResult {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, payload, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    const params = switch (parsed.value) {
        .object => |object| object.get("params") orelse return null,
        else => return null,
    };
    const items = switch (params) {
        .object => |object| object.get("diagnostics") orelse return null,
        else => return null,
    };
    if (items != .array) return null;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var report: std.json.ObjectMap = .empty;
    try report.put(scratch, "kind", .{ .string = "full" });
    try report.put(scratch, "items", items);
    var obj: std.json.ObjectMap = .empty;
    try obj.put(scratch, "method", .{ .string = code_intel.pushed_diagnostics_method });
    try obj.put(scratch, "ok", .{ .bool = true });
    try obj.put(scratch, "delivery", .{ .string = "push" });
    try obj.put(scratch, "result", .{ .object = report });
    return try mcp_result.structured(allocator, .{ .object = obj });
}

/// Handles MCP `zig_diagnostics_workspace` requests by delegating to app logic and shaping owned results/errors.
pub fn zigDiagnosticsWorkspace(allocator: std.mem.Allocator, context: app_context.Context, _: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (!context.zls_state.running) return structuredText(allocator, "zig_diagnostics_workspace", "ZLS session is unavailable; no workspace diagnostics cache exists.");
    const zls_ctx = context.zls() catch |err| return contextError(allocator, "zig_diagnostics_workspace", "zls_context", err);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const value = zls_workflows.workspaceDiagnosticsValue(scratch, zls_ctx) catch |err| return zlsPortError(allocator, context, "zig_diagnostics_workspace", "textDocument/publishDiagnostics", "", err);
    return mcp_result.structured(allocator, value);
}

/// Validates document sync arguments and forwards them to the ZLS workflow.
fn documentSync(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value, tool_name: []const u8, method: []const u8) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const file = argString(args, "file") orelse return mcp_errors.missingArgument(allocator, tool_name, "file", "string");
    const content = argString(args, "content") orelse return mcp_errors.missingArgument(allocator, tool_name, "content", "string");
    const zls_ctx = context.zls() catch |err| return contextError(allocator, tool_name, "zls_context", err);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const value = zls_workflows.documentSyncValue(scratch, zls_ctx, tool_name, file, content) catch |err| return zlsPortError(allocator, context, tool_name, method, file, err);
    return mcp_result.structured(allocator, value);
}

/// Validates file/position arguments and invokes a positional ZLS request.
fn positionTool(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value, tool_name: []const u8, method: []const u8) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const file = argString(args, "file") orelse return mcp_errors.missingArgument(allocator, tool_name, "file", "string");
    const line = argIntRequired(args, "line") orelse return mcp_errors.missingArgument(allocator, tool_name, "line", "integer");
    const character = argIntRequired(args, "character") orelse return mcp_errors.missingArgument(allocator, tool_name, "character", "integer");
    const zls_ctx = context.zls() catch |err| return contextError(allocator, tool_name, "zls_context", err);
    var outcome = code_intel.position(allocator, zls_ctx, .{
        .method = method,
        .file = file,
        .content = argString(args, "content"),
        .line = line,
        .character = character,
        .include_declaration = argBool(args, "include_declaration", true),
    }) catch return error.OutOfMemory;
    defer outcome.deinit(allocator);
    return switch (outcome) {
        .ok => |response| lspStructuredTool(allocator, response.method, response.payload),
        .err => |failure| zlsFailureResult(allocator, context, tool_name, method, argString(args, "file"), failure),
    };
}

/// Validates the file/range arguments and invokes a range-scoped ZLS request.
fn rangeTool(allocator: std.mem.Allocator, context: app_context.Context, args: ?std.json.Value, tool_name: []const u8) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const file = argString(args, "file") orelse return mcp_errors.missingArgument(allocator, tool_name, "file", "string");
    const start_line = argIntRequired(args, "start_line") orelse return mcp_errors.missingArgument(allocator, tool_name, "start_line", "integer");
    const start_char = argIntRequired(args, "start_char") orelse return mcp_errors.missingArgument(allocator, tool_name, "start_char", "integer");
    const end_line = argIntRequired(args, "end_line") orelse return mcp_errors.missingArgument(allocator, tool_name, "end_line", "integer");
    const end_char = argIntRequired(args, "end_char") orelse return mcp_errors.missingArgument(allocator, tool_name, "end_char", "integer");
    const zls_ctx = context.zls() catch |err| return contextError(allocator, tool_name, "zls_context", err);
    var outcome = code_intel.range(allocator, zls_ctx, .{
        .method = "textDocument/codeAction",
        .file = file,
        .content = argString(args, "content"),
        .start_line = start_line,
        .start_character = start_char,
        .end_line = end_line,
        .end_character = end_char,
    }) catch return error.OutOfMemory;
    defer outcome.deinit(allocator);
    return switch (outcome) {
        .ok => |response| lspStructuredTool(allocator, response.method, response.payload),
        .err => |failure| zlsFailureResult(allocator, context, tool_name, "textDocument/codeAction", file, failure),
    };
}

/// Maps a typed ZLS code-intel failure to the matching structured MCP result:
/// unavailable backend, unsupported LSP capability, missing-file argument,
/// out-of-range action index, malformed payload, or a sync/request port error.
/// Keeping this exhaustive over the Failure union forces every new failure mode
/// to get an explicit client-facing shape.
fn zlsFailureResult(allocator: std.mem.Allocator, context: app_context.Context, tool_name: []const u8, method: []const u8, file: ?[]const u8, failure: code_intel.Failure) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return switch (failure) {
        .unavailable => zlsUnavailable(allocator, context),
        .unsupported_capability => |capability| unsupportedCapability(allocator, method, capability),
        .missing_file => mcp_errors.missingArgument(allocator, tool_name, "file", "string"),
        .invalid_action_index => |selection| invalidCodeActionIndex(allocator, selection.index, selection.count),
        .invalid_response => |message| invalidZlsResponse(allocator, tool_name, method, message),
        .sync_failed => |port_failure| zlsPortError(allocator, context, tool_name, method, file orelse port_failure.file orelse "", port_failure.err),
        .request_failed => |port_failure| zlsPortError(allocator, context, tool_name, method, file orelse port_failure.file orelse "", port_failure.err),
    };
}

/// Maps ZLS gateway port failures to user-facing MCP tool errors. Sandbox path
/// rejections are reported through the workspace-path error shape; document
/// and retention limits get their own `document_state_limit` error (the path
/// is fine, the session's document budget is not); a document zigars could
/// not read gets `zls_document_unreadable`; everything else becomes a generic
/// zls_request_failed error.
fn zlsPortError(allocator: std.mem.Allocator, context: app_context.Context, tool_name: []const u8, method: []const u8, file: []const u8, err: anyerror) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Preserve a single error-shaping path so callers receive consistent metadata.
    if (err == error.Unavailable) return zlsUnavailable(allocator, context);
    if (err == error.PathOutsideWorkspace or err == error.PathTooLong or err == error.EmptyPath or err == error.UnsafeWindowsPath) {
        return mcp_errors.workspacePath(allocator, tool_name, file, context.workspace.root, err);
    }
    if (err == error.DocumentTooLarge or err == error.OpenDocumentLimitExceeded or err == error.RetainedContentLimitExceeded) {
        return documentLimitError(allocator, tool_name, method, file, err);
    }
    if (unreadableDocument(err, context.zls_state.running)) return mcp_errors.fromError(allocator, .{
        .tool = tool_name,
        .operation = method,
        .phase = "read_document",
        .code = "zls_document_unreadable",
        .category = "zls",
        .resolution = "Confirm `file` names an existing regular Zig source file inside the workspace that zigars can read, then retry.",
    }, err);
    return mcp_errors.fromError(allocator, .{
        .tool = tool_name,
        .operation = method,
        .phase = "zls_gateway",
        .code = "zls_request_failed",
        .category = "zls",
        .resolution = "Check the ZLS session status and retry; command-backed Zig tools remain available without ZLS.",
    }, err);
}

/// True when a gateway error says the request's document could not be read:
/// not a regular file (a FIFO, directory, or device: InvalidRequest), or,
/// while ZLS was running when the call began, missing or denied. Before
/// ZLS runs, those same errors come from starting the ZLS binary itself.
fn unreadableDocument(err: anyerror, zls_running: bool) bool {
    if (err == error.InvalidRequest) return true;
    return zls_running and (err == error.FileNotFound or err == error.AccessDenied or err == error.PermissionDenied);
}

/// Structured error for a document the session cannot take: one over the
/// per-document byte limit, one that would exceed the retained unsaved-text
/// budget, or one more than the open-document limit when every open document
/// holds unsaved text (clean documents are evicted automatically).
fn documentLimitError(allocator: std.mem.Allocator, tool_name: []const u8, method: []const u8, file: []const u8, err: anyerror) mcp.tools.ToolError!mcp.tools.ToolResult {
    const resolution = if (err == error.DocumentTooLarge)
        "The document is larger than the 10 MiB per-document limit of the ZLS session; use command-backed tools such as zig_check for this file."
    else if (err == error.RetainedContentLimitExceeded)
        "The session's budget for retained unsaved text is full; close documents that no longer need unsaved state with zig_document_close, then retry."
    else
        "Every open ZLS document holds unsaved text, so none can be evicted; close documents that no longer need unsaved state with zig_document_close, then retry.";
    return mcp_errors.fromError(allocator, .{
        .tool = tool_name,
        .operation = method,
        .phase = "document_sync",
        .code = "document_state_limit",
        .category = "zls",
        .resolution = resolution,
        .details = &.{.{ .key = "path", .value = .{ .string = file } }},
    }, err);
}

/// Normalizes a raw LSP JSON-RPC response into the stable MCP envelope
/// `{method, ok, result|error}`. Unparseable text becomes a structured
/// malformed-response error; a JSON-RPC `error` member sets ok=false; a
/// non-object payload is passed through under `raw` with ok=false rather than
/// being dropped, so unexpected backend shapes stay inspectable.
fn lspStructuredTool(allocator: std.mem.Allocator, method: []const u8, response: []const u8) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, response, .{}) catch |err| return mcp_errors.fromError(allocator, .{
        .tool = method,
        .operation = method,
        .phase = "parse_response",
        .code = "malformed_backend_response",
        .category = "lsp",
        .resolution = "Retry after checking the ZLS session; the backend response could not be parsed as structured JSON.",
    }, err);
    defer parsed.deinit();
    var obj = std.json.ObjectMap.empty;
    defer obj.deinit(allocator);
    try obj.put(allocator, "method", .{ .string = method });
    const response_obj = switch (parsed.value) {
        .object => |object| object,
        else => {
            try obj.put(allocator, "ok", .{ .bool = false });
            try obj.put(allocator, "raw", parsed.value);
            return mcp_result.structured(allocator, .{ .object = obj });
        },
    };
    if (response_obj.get("error")) |err_value| {
        try obj.put(allocator, "ok", .{ .bool = false });
        try obj.put(allocator, "error", err_value);
    } else {
        try obj.put(allocator, "ok", .{ .bool = true });
        try obj.put(allocator, "result", response_obj.get("result") orelse .null);
    }
    return mcp_result.structured(allocator, .{ .object = obj });
}

/// Returns a structured result for a ZLS capability the server does not expose.
fn unsupportedCapability(allocator: std.mem.Allocator, method: []const u8, capability: []const u8) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    defer obj.deinit(allocator);
    try obj.put(allocator, "ok", .{ .bool = false });
    try obj.put(allocator, "kind", .{ .string = "zls_unsupported_capability" });
    try obj.put(allocator, "backend", .{ .string = "zls" });
    try obj.put(allocator, "method", .{ .string = method });
    try obj.put(allocator, "capability", .{ .string = capability });
    try obj.put(allocator, "category", .{ .string = "lsp_capability" });
    try obj.put(allocator, "error", .{ .string = "ZLS did not advertise this capability" });
    try obj.put(allocator, "resolution", .{ .string = "Upgrade or reconfigure ZLS, or choose a tool that does not require this LSP capability." });
    return mcp_result.structured(allocator, .{ .object = obj });
}

/// Returns a structured result for an out-of-range code-action selection.
fn invalidCodeActionIndex(allocator: std.mem.Allocator, index: i64, count: usize) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    defer obj.deinit(allocator);
    try obj.put(allocator, "ok", .{ .bool = false });
    try obj.put(allocator, "kind", .{ .string = "zls_invalid_code_action_index" });
    try obj.put(allocator, "action_index", .{ .integer = index });
    try obj.put(allocator, "available_actions", .{ .integer = @intCast(count) });
    try obj.put(allocator, "error", .{ .string = "Requested code action index is outside the ZLS result array." });
    try obj.put(allocator, "resolution", .{ .string = "Call zig_code_actions again and choose an index from the returned result array." });
    return mcp_result.structured(allocator, .{ .object = obj });
}

/// Returns a structured result for a malformed ZLS payload.
fn invalidZlsResponse(allocator: std.mem.Allocator, tool_name: []const u8, method: []const u8, message: []const u8) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return mcp_errors.fromError(allocator, .{
        .tool = tool_name,
        .operation = method,
        .phase = "parse_response",
        .code = "malformed_backend_response",
        .category = "lsp",
        .resolution = message,
    }, error.InvalidRequest);
}

/// Returns a structured result describing the configured ZLS backend status.
fn zlsUnavailable(allocator: std.mem.Allocator, context: app_context.Context) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    defer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "backend_error" });
    try obj.put(allocator, "ok", .{ .bool = false });
    try obj.put(allocator, "backend", .{ .string = "zls" });
    try obj.put(allocator, "operation", .{ .string = "lsp_session" });
    try obj.put(allocator, "error", .{ .string = "Unavailable" });
    try obj.put(allocator, "error_kind", .{ .string = "unavailable" });
    try obj.put(allocator, "configured_path", .{ .string = context.tool_paths.zls });
    // The live session state, so a restart this call attempted is reflected;
    // the context snapshot was taken before the call began.
    const live: ?ports.ZlsSessionStatus = if (context.zls()) |zls_ctx| zls_ctx.zls_gateway.sessionStatus() else |_| null;
    const status = if (live) |session| session.status else context.zls_state.status;
    const restart_attempts = if (live) |session| session.restart_attempts else context.zls_state.restart_attempts;
    const last_failure = if (live) |session| session.last_failure else context.zls_state.last_failure;
    try obj.put(allocator, "status", .{ .string = status });
    try obj.put(allocator, "restart_attempts", .{ .integer = @intCast(restart_attempts) });
    try obj.put(allocator, "last_failure", if (last_failure) |failure| .{ .string = failure } else .null);
    try obj.put(allocator, "resolution", .{ .string = "confirm --zls-path points to a ZLS build compatible with the configured Zig version, then restart the MCP client" });
    return mcp_result.structured(allocator, .{ .object = obj });
}

/// Wraps plain text output with a `kind` discriminator for structured tools.
fn structuredText(allocator: std.mem.Allocator, kind: []const u8, text: []const u8) mcp.tools.ToolError!mcp.tools.ToolResult {
    var obj = std.json.ObjectMap.empty;
    defer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = kind });
    try obj.put(allocator, "text", .{ .string = text });
    return mcp_result.structured(allocator, .{ .object = obj });
}

/// Maps workflow failures to structured MCP tool errors.
fn workflowError(allocator: std.mem.Allocator, tool_name: []const u8, operation: []const u8, path: []const u8, err: anyerror) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Preserve a single error-shaping path so callers receive consistent metadata.
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (err == error.PathOutsideWorkspace or err == error.PathTooLong or err == error.EmptyPath) return mcp_errors.workspacePath(allocator, tool_name, path, "", err);
    return mcp_errors.fromError(allocator, .{
        .tool = tool_name,
        .operation = operation,
        .phase = "run_workflow",
        .code = "editing_workflow_failed",
        .category = "editing",
        .resolution = "Inspect the path, backend availability, and workspace permissions, then retry.",
    }, err);
}

/// Maps format workflow failures to structured MCP tool errors.
fn formatError(allocator: std.mem.Allocator, file: []const u8, err: anyerror) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Preserve a single error-shaping path so callers receive consistent metadata.
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (err == error.PathOutsideWorkspace or err == error.PathTooLong or err == error.EmptyPath) return mcp_errors.workspacePath(allocator, "zig_format", file, "", err);
    return mcp_errors.fromError(allocator, .{
        .tool = "zig_format",
        .operation = "format_preview",
        .phase = if (err == error.FileNotFound or err == error.NotFound) "read_source" else "run_workflow",
        .code = if (err == error.FileNotFound or err == error.NotFound) "read_failed" else "format_failed",
        .category = if (err == error.FileNotFound or err == error.NotFound) "filesystem" else "editing",
        .resolution = "Confirm the file exists inside the zigars workspace and retry.",
        .details = &.{.{ .key = "file", .value = .{ .string = file } }},
    }, err);
}

/// Maps runtime context construction failures to structured MCP tool errors.
fn contextError(allocator: std.mem.Allocator, tool_name: []const u8, operation: []const u8, err: anyerror) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Derive context values from one source so audit and response metadata do not diverge.
    return mcp_errors.fromError(allocator, .{
        .tool = tool_name,
        .operation = operation,
        .phase = "build_app_context",
        .code = "app_context_unavailable",
        .category = "configuration",
        .resolution = "The migrated MCP handler requires typed app ports from the runtime bridge.",
    }, err);
}

/// Clamps requested tool timeout to the supported command timeout range.
fn toolTimeout(context: app_context.Context, args: ?std.json.Value) i64 {
    return command_timeouts.clampPerCall(argInt(args, "timeout_ms", context.timeouts.command_ms));
}

/// Reads a string argument when it is present with the expected type.
fn argString(args: ?std.json.Value, name: []const u8) ?[]const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const obj = switch (args orelse return null) {
        .object => |o| o,
        else => return null,
    };
    return switch (obj.get(name) orelse .null) {
        .string => |s| s,
        else => null,
    };
}

/// Reads a bool argument when it is present with the expected type.
fn argBool(args: ?std.json.Value, name: []const u8, default: bool) bool {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const obj = switch (args orelse return default) {
        .object => |o| o,
        else => return default,
    };
    return switch (obj.get(name) orelse .null) {
        .bool => |b| b,
        else => default,
    };
}

/// Reads an int argument when it is present with the expected type.
fn argInt(args: ?std.json.Value, name: []const u8, default: i64) i64 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const obj = switch (args orelse return default) {
        .object => |o| o,
        else => return default,
    };
    return switch (obj.get(name) orelse .null) {
        .integer => |i| i,
        else => default,
    };
}

/// Reads an int argument only when present with the expected type.
fn argIntRequired(args: ?std.json.Value, name: []const u8) ?i64 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const obj = switch (args orelse return null) {
        .object => |o| o,
        else => return null,
    };
    return switch (obj.get(name) orelse .null) {
        .integer => |i| i,
        else => null,
    };
}

/// Creates zls adapter test context from the ports required by the adapter.
fn zlsAdapterTestContext(gateway: ports.ZlsGateway) app_context.Context {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return .{
        .workspace = .{ .root = "/repo", .cache_root = "/repo/.zigars-cache", .transport = "test" },
        .tool_paths = .{ .zig = "zig", .zls = "zls-test" },
        .timeouts = .{ .command_ms = 1000, .zls_ms = 1000 },
        .zls_state = .{ .status = "connected", .running = true },
        .ports = .{ .zls_gateway = gateway },
    };
}

/// Asserts capability in adapter tests.
fn expectCapability(gateway: anytype, capability: []const u8, supported: bool) !void {
    try gateway.expectCapability(.{ .capability = capability }, .{
        .capability = capability,
        .supported = supported,
        .basis = "unit",
    });
}

test "zls MCP adapter exercises document workspace and position wrappers" {
    const fakes = @import("../../../testing/fakes/root.zig");
    const allocator = std.testing.allocator;
    var gateway = fakes.FakeZlsGateway.init(allocator);
    defer gateway.deinit();
    const context = zlsAdapterTestContext(gateway.port());

    try gateway.expectSync(.{
        .file = "src/main.zig",
        .content = "pub fn main() void {}",
        .provenance = "zig_document_open",
    }, .{ .uri = "file:///repo/src/main.zig", .basis = "content" });
    const open_args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"file\":\"src/main.zig\",\"content\":\"pub fn main() void {}\"}", .{});
    defer open_args.deinit();
    const opened = try zigDocumentOpen(allocator, context, open_args.value);
    defer mcp_result.deinitToolResult(allocator, opened);
    try std.testing.expect(opened.structuredContent.?.object.get("open").?.bool);

    try gateway.expectSync(.{
        .file = "src/main.zig",
        .content = "pub fn main() void { return; }",
        .provenance = "zig_document_change",
    }, .{ .uri = "file:///repo/src/main.zig", .basis = "content" });
    const change_args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"file\":\"src/main.zig\",\"content\":\"pub fn main() void { return; }\"}", .{});
    defer change_args.deinit();
    const changed = try zigDocumentChange(allocator, context, change_args.value);
    defer mcp_result.deinitToolResult(allocator, changed);
    try std.testing.expect(changed.structuredContent.?.object.get("open").?.bool);

    try expectCapability(&gateway, "documentSymbolProvider", true);
    try gateway.expectSync(.{
        .file = "src/main.zig",
        .content = null,
        .provenance = code_intel.provenance,
    }, .{ .uri = "file:///repo/src/main.zig", .basis = "workspace" });
    try gateway.expectRequest(.{
        .method = "textDocument/documentSymbol",
        .uri = "file:///repo/src/main.zig",
        .payload = "{\"textDocument\":{\"uri\":\"file:///repo/src/main.zig\"}}",
    }, .{ .method = "textDocument/documentSymbol", .payload = "{\"result\":[{\"name\":\"main\"}]}" });
    const file_args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"file\":\"src/main.zig\",\"line\":0,\"character\":0}", .{});
    defer file_args.deinit();
    const symbols = try zigDocumentSymbols(allocator, context, file_args.value);
    defer mcp_result.deinitToolResult(allocator, symbols);
    try std.testing.expect(symbols.structuredContent.?.object.get("ok").?.bool);

    try expectCapability(&gateway, "workspaceSymbolProvider", true);
    try gateway.expectRequest(.{
        .method = "workspace/symbol",
        .payload = "{\"query\":\"main\"}",
    }, .{ .method = "workspace/symbol", .payload = "{\"result\":[]}" });
    const workspace_args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"query\":\"main\"}", .{});
    defer workspace_args.deinit();
    const workspace_symbols = try zigWorkspaceSymbols(allocator, context, workspace_args.value);
    defer mcp_result.deinitToolResult(allocator, workspace_symbols);
    try std.testing.expect(workspace_symbols.structuredContent.?.object.get("ok").?.bool);

    try expectCapability(&gateway, "hoverProvider", true);
    try gateway.expectSync(.{
        .file = "src/main.zig",
        .content = null,
        .provenance = code_intel.provenance,
    }, .{ .uri = "file:///repo/src/main.zig", .basis = "workspace" });
    try gateway.expectRequest(.{
        .method = "textDocument/hover",
        .uri = "file:///repo/src/main.zig",
        .payload = "{\"textDocument\":{\"uri\":\"file:///repo/src/main.zig\"},\"position\":{\"line\":1,\"character\":2}}",
    }, .{ .method = "textDocument/hover", .payload = "{\"result\":{\"contents\":\"ok\"}}" });
    const hover_args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"file\":\"src/main.zig\",\"line\":1,\"character\":2}", .{});
    defer hover_args.deinit();
    const hover = try zigHover(allocator, context, hover_args.value);
    defer mcp_result.deinitToolResult(allocator, hover);
    try std.testing.expect(hover.structuredContent.?.object.get("ok").?.bool);

    const missing_file = try zigHover(allocator, context, null);
    defer mcp_result.deinitToolResult(allocator, missing_file);
    try std.testing.expect(missing_file.is_error);

    try expectCapability(&gateway, "codeActionProvider", false);
    const code_action_args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"file\":\"src/main.zig\",\"start_line\":1,\"start_char\":0,\"end_line\":1,\"end_char\":4,\"action_index\":0}", .{});
    defer code_action_args.deinit();
    const code_actions = try zigCodeActionPreview(allocator, context, code_action_args.value);
    defer mcp_result.deinitToolResult(allocator, code_actions);
    try std.testing.expect(!code_actions.structuredContent.?.object.get("ok").?.bool);

    try gateway.verify();
}

test "zls MCP adapter maps failures malformed payloads and diagnostics summaries" {
    const fakes = @import("../../../testing/fakes/root.zig");
    const allocator = std.testing.allocator;
    var gateway = fakes.FakeZlsGateway.init(allocator);
    defer gateway.deinit();
    const context = zlsAdapterTestContext(gateway.port());

    try expectCapability(&gateway, "hoverProvider", true);
    try gateway.expectSync(.{
        .file = "src/main.zig",
        .content = null,
        .provenance = code_intel.provenance,
    }, .{ .uri = "file:///repo/src/main.zig", .basis = "workspace" });
    try gateway.expectRequestError(.{
        .method = "textDocument/hover",
        .uri = "file:///repo/src/main.zig",
        .payload = "{\"textDocument\":{\"uri\":\"file:///repo/src/main.zig\"},\"position\":{\"line\":0,\"character\":0}}",
    }, error.Timeout);
    const file_args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"file\":\"src/main.zig\",\"line\":0,\"character\":0}", .{});
    defer file_args.deinit();
    const timed_out = try zigHover(allocator, context, file_args.value);
    defer mcp_result.deinitToolResult(allocator, timed_out);
    try std.testing.expect(timed_out.is_error);

    try expectCapability(&gateway, "documentSymbolProvider", true);
    try gateway.expectSyncError(.{
        .file = "../escape.zig",
        .content = null,
        .provenance = code_intel.provenance,
    }, error.PathOutsideWorkspace);
    const escape_args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"file\":\"../escape.zig\"}", .{});
    defer escape_args.deinit();
    const escaped = try zigDocumentSymbols(allocator, context, escape_args.value);
    defer mcp_result.deinitToolResult(allocator, escaped);
    try std.testing.expect(!escaped.structuredContent.?.object.get("ok").?.bool);

    try gateway.setDiagnosticsMessages(&.{
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"file:///repo/src/main.zig\",\"diagnostics\":[{\"severity\":1},{\"severity\":2},{\"message\":\"missing severity\"}]}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"file:///repo/invalid.zig\",\"diagnostics\":\"not an array\"}}",
    });
    const diagnostics = try zigDiagnosticsWorkspace(allocator, context, null);
    defer mcp_result.deinitToolResult(allocator, diagnostics);
    const diagnostics_obj = diagnostics.structuredContent.?.object;
    try std.testing.expectEqual(@as(i64, 3), diagnostics_obj.get("total").?.integer);
    try std.testing.expectEqual(@as(i64, 1), diagnostics_obj.get("errors").?.integer);
    try std.testing.expectEqual(@as(i64, 1), diagnostics_obj.get("warnings").?.integer);
    try std.testing.expectEqual(@as(i64, 1), diagnostics_obj.get("unknown").?.integer);
    try std.testing.expectEqual(@as(i64, 1), diagnostics_obj.get("malformed_notifications").?.integer);
    try std.testing.expectEqual(@as(usize, 1), diagnostics_obj.get("files").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), gateway.diagnosticsCalls());

    const malformed = try lspStructuredTool(allocator, "textDocument/hover", "{not json");
    defer mcp_result.deinitToolResult(allocator, malformed);
    try std.testing.expect(malformed.is_error);
    const scalar = try lspStructuredTool(allocator, "textDocument/hover", "42");
    defer mcp_result.deinitToolResult(allocator, scalar);
    try std.testing.expect(!scalar.structuredContent.?.object.get("ok").?.bool);
    const error_payload = try lspStructuredTool(allocator, "textDocument/hover", "{\"error\":{\"code\":-1}}");
    defer mcp_result.deinitToolResult(allocator, error_payload);
    try std.testing.expect(!error_payload.structuredContent.?.object.get("ok").?.bool);

    // Errors about the document itself say so; before ZLS runs, a missing or
    // denied file is ZLS failing to start, so it stays a ZLS failure.
    const doc_cases = .{
        .{ error.InvalidRequest, false, "zls_document_unreadable" },
        .{ error.FileNotFound, true, "zls_document_unreadable" },
        .{ error.AccessDenied, true, "zls_document_unreadable" },
        .{ error.FileNotFound, false, "zls_request_failed" },
        .{ error.UnsafeWindowsPath, true, "unsafe_windows_path" },
    };
    inline for (doc_cases) |case| {
        var case_context = context;
        case_context.zls_state.running = case[1];
        const rendered = try zlsPortError(allocator, case_context, "zig_document_status", "document_status", "src/fifo.zig", case[0]);
        defer mcp_result.deinitToolResult(allocator, rendered);
        try std.testing.expect(rendered.is_error);
        try std.testing.expectEqualStrings(case[2], rendered.structuredContent.?.object.get("code").?.string);
    }

    try std.testing.expectError(error.OutOfMemory, workflowError(allocator, "tool", "op", "file.zig", error.OutOfMemory));
    const workflow_path = try workflowError(allocator, "tool", "op", "../escape.zig", error.PathOutsideWorkspace);
    defer mcp_result.deinitToolResult(allocator, workflow_path);
    try std.testing.expect(workflow_path.is_error);
    const workflow_generic = try workflowError(allocator, "tool", "op", "file.zig", error.FileNotFound);
    defer mcp_result.deinitToolResult(allocator, workflow_generic);
    try std.testing.expect(workflow_generic.is_error);
    const context_failure = try contextError(allocator, "tool", "context", error.MissingPort);
    defer mcp_result.deinitToolResult(allocator, context_failure);
    try std.testing.expect(context_failure.is_error);

    try gateway.verify();
}

/// zls adapter test context that also binds the workspace ports the parser
/// fallbacks read through.
fn zlsFallbackTestContext(gateway: ports.ZlsGateway, store: ports.WorkspaceStore, scanner: ports.WorkspaceScanner) app_context.Context {
    var context = zlsAdapterTestContext(gateway);
    context.zls_state = .{ .status = "unavailable", .running = false };
    context.ports.workspace = store;
    context.ports.workspace_scanner = scanner;
    return context;
}

/// Read expectation for the fallback's sandboxed source read of `path`.
fn sourceRead(path: []const u8) ports.WorkspaceReadRequest {
    return .{ .path = path, .max_bytes = source_summary_usecase.default_source_read_limit, .provenance = source_summary_usecase.provenance };
}

/// build.zig.zon read the toolchain stamp makes; absent in these fixtures.
const build_zon_read: ports.WorkspaceReadRequest = .{ .path = "build.zig.zon", .max_bytes = 256 * 1024, .provenance = "static_analysis.toolchain_minimum" };

test "zig_document_symbols falls back to the parser when ZLS cannot answer" {
    const fakes = @import("../../../testing/fakes/root.zig");
    const allocator = std.testing.allocator;
    var gateway = fakes.FakeZlsGateway.init(allocator);
    defer gateway.deinit();
    var store = fakes.FakeWorkspaceStore.init(allocator);
    defer store.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(allocator);
    defer scanner.deinit();
    const context = zlsFallbackTestContext(gateway.port(), store.port(), scanner.port());
    const source = "pub const Thing = struct {};\nfn helper() void {}\n";

    // ZLS unavailable: the file is read through the sandbox and parsed.
    try gateway.expectCapabilityError(.{ .capability = "documentSymbolProvider" }, error.Unavailable);
    try store.expectRead(sourceRead("src/main.zig"), source);
    try store.expectReadError(build_zon_read, error.FileNotFound);
    const file_args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"file\":\"src/main.zig\"}", .{});
    defer file_args.deinit();
    const unavailable = try zigDocumentSymbols(allocator, context, file_args.value);
    defer mcp_result.deinitToolResult(allocator, unavailable);
    const obj = unavailable.structuredContent.?.object;
    try std.testing.expect(!unavailable.is_error);
    try std.testing.expectEqualStrings("zig_document_symbols", obj.get("kind").?.string);
    try std.testing.expect(obj.get("ok").?.bool);
    try std.testing.expect(obj.get("degraded").?.bool);
    const fallback = obj.get("fallback").?.object;
    try std.testing.expectEqualStrings("zls_unavailable", fallback.get("reason").?.string);
    try std.testing.expectEqualStrings("textDocument/documentSymbol", fallback.get("method").?.string);
    try std.testing.expectEqualStrings("zig_decl_summary", fallback.get("source_tool").?.string);
    try std.testing.expectEqualStrings("parser_backed", obj.get("capability_tier").?.string);
    try std.testing.expectEqual(@as(usize, 2), obj.get("declarations").?.array.items.len);

    // Unsupported capability with inline content: the path is resolved under
    // the sandbox, the unsaved content is parsed, and nothing is read.
    try gateway.expectCapability(.{ .capability = "documentSymbolProvider" }, .{ .capability = "documentSymbolProvider", .supported = false, .basis = "unit" });
    try store.expectResolve(.{ .path = "src/new.zig", .provenance = source_summary_usecase.provenance }, "/repo/src/new.zig");
    try store.expectReadError(build_zon_read, error.FileNotFound);
    const content_args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"file\":\"src/new.zig\",\"content\":\"pub fn unsaved() void {}\\n\"}", .{});
    defer content_args.deinit();
    const unsupported = try zigDocumentSymbols(allocator, context, content_args.value);
    defer mcp_result.deinitToolResult(allocator, unsupported);
    const unsupported_obj = unsupported.structuredContent.?.object;
    try std.testing.expectEqualStrings("zls_unsupported_capability", unsupported_obj.get("fallback").?.object.get("reason").?.string);
    const decls = unsupported_obj.get("declarations").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), decls.len);
    try std.testing.expectEqualStrings("unsaved", decls[0].object.get("name").?.string);

    // An LSP error answer also falls back.
    try expectCapability(&gateway, "documentSymbolProvider", true);
    try gateway.expectSync(.{ .file = "src/main.zig", .content = null, .provenance = code_intel.provenance }, .{ .uri = "file:///repo/src/main.zig", .basis = "workspace" });
    try gateway.expectRequest(.{
        .method = "textDocument/documentSymbol",
        .uri = "file:///repo/src/main.zig",
        .payload = "{\"textDocument\":{\"uri\":\"file:///repo/src/main.zig\"}}",
    }, .{ .method = "textDocument/documentSymbol", .payload = "{\"error\":{\"code\":-32603,\"message\":\"internal\"}}" });
    try store.expectRead(sourceRead("src/main.zig"), source);
    try store.expectReadError(build_zon_read, error.FileNotFound);
    const errored = try zigDocumentSymbols(allocator, context, file_args.value);
    defer mcp_result.deinitToolResult(allocator, errored);
    try std.testing.expectEqualStrings("zls_error_response", errored.structuredContent.?.object.get("fallback").?.object.get("reason").?.string);

    // A valid empty ZLS answer is returned as-is, without a fallback.
    try expectCapability(&gateway, "documentSymbolProvider", true);
    try gateway.expectSync(.{ .file = "src/main.zig", .content = null, .provenance = code_intel.provenance }, .{ .uri = "file:///repo/src/main.zig", .basis = "workspace" });
    try gateway.expectRequest(.{
        .method = "textDocument/documentSymbol",
        .uri = "file:///repo/src/main.zig",
        .payload = "{\"textDocument\":{\"uri\":\"file:///repo/src/main.zig\"}}",
    }, .{ .method = "textDocument/documentSymbol", .payload = "{\"result\":[]}" });
    const empty = try zigDocumentSymbols(allocator, context, file_args.value);
    defer mcp_result.deinitToolResult(allocator, empty);
    const empty_obj = empty.structuredContent.?.object;
    try std.testing.expect(empty_obj.get("ok").?.bool);
    try std.testing.expect(empty_obj.get("degraded") == null);
    try std.testing.expectEqual(@as(usize, 0), empty_obj.get("result").?.array.items.len);

    // A path outside the workspace is the caller's error, not a ZLS failure.
    try expectCapability(&gateway, "documentSymbolProvider", true);
    try gateway.expectSyncError(.{ .file = "../escape.zig", .content = null, .provenance = code_intel.provenance }, error.PathOutsideWorkspace);
    const escape_args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"file\":\"../escape.zig\"}", .{});
    defer escape_args.deinit();
    const escaped = try zigDocumentSymbols(allocator, context, escape_args.value);
    defer mcp_result.deinitToolResult(allocator, escaped);
    try std.testing.expect(escaped.is_error);
    try std.testing.expect(escaped.structuredContent.?.object.get("degraded") == null);

    // A call the client cancelled stops: no parser fallback, nothing read.
    try expectCapability(&gateway, "documentSymbolProvider", true);
    try gateway.expectSyncError(.{ .file = "src/main.zig", .content = null, .provenance = code_intel.provenance }, error.Cancelled);
    const cancelled = try zigDocumentSymbols(allocator, context, file_args.value);
    defer mcp_result.deinitToolResult(allocator, cancelled);
    try std.testing.expect(cancelled.is_error);
    try std.testing.expectEqualStrings("cancelled", cancelled.structuredContent.?.object.get("kind").?.string);
    try std.testing.expect(cancelled.structuredContent.?.object.get("degraded") == null);

    try gateway.verify();
    try store.verify();
}

test "zig_workspace_symbols falls back to the heuristic workspace scan when ZLS is unavailable" {
    const fakes = @import("../../../testing/fakes/root.zig");
    const allocator = std.testing.allocator;
    var gateway = fakes.FakeZlsGateway.init(allocator);
    defer gateway.deinit();
    var store = fakes.FakeWorkspaceStore.init(allocator);
    defer store.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(allocator);
    defer scanner.deinit();
    const context = zlsFallbackTestContext(gateway.port(), store.port(), scanner.port());

    try gateway.expectCapabilityError(.{ .capability = "workspaceSymbolProvider" }, error.Unavailable);
    try scanner.expectScan(.{ .max_files = zls_fallback.workspace_scan_limit, .provenance = "static_analysis.workspace_symbol_cache" }, &.{ "src/main.zig", "src/util.zig" });
    const scan_read = "static_analysis.workspace_symbol_cache";
    try store.expectRead(.{ .path = "src/main.zig", .max_bytes = source_summary_usecase.default_source_read_limit, .provenance = scan_read }, "pub fn main() void {}\nfn mainHelper() void {}\n");
    try store.expectRead(.{ .path = "src/util.zig", .max_bytes = source_summary_usecase.default_source_read_limit, .provenance = scan_read }, "pub fn other() void {}\n");
    const args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"query\":\"MAIN\",\"limit\":1}", .{});
    defer args.deinit();
    const result = try zigWorkspaceSymbols(allocator, context, args.value);
    defer mcp_result.deinitToolResult(allocator, result);
    const obj = result.structuredContent.?.object;
    try std.testing.expectEqualStrings("zig_workspace_symbols", obj.get("kind").?.string);
    try std.testing.expect(obj.get("degraded").?.bool);
    const fallback = obj.get("fallback").?.object;
    try std.testing.expectEqualStrings("zls_unavailable", fallback.get("reason").?.string);
    try std.testing.expectEqualStrings("workspace/symbol", fallback.get("method").?.string);
    try std.testing.expectEqualStrings("heuristic", fallback.get("engine").?.string);
    // Two declarations match "main" case-insensitively; limit keeps one.
    try std.testing.expectEqual(@as(i64, 1), obj.get("match_count").?.integer);
    try std.testing.expect(obj.get("truncated").?.bool);
    try std.testing.expectEqual(@as(i64, 2), obj.get("file_count").?.integer);
    try std.testing.expectEqualStrings("advisory_orientation", obj.get("capability_tier").?.string);

    try gateway.verify();
    try store.verify();
    try scanner.verify();
}

/// Fake ports for the zig_diagnostics tests: a ZLS gateway, workspace store and
/// scanner (bound through zlsFallbackTestContext), and a command runner for the
/// ast-check fallback. Generic over the fakes module, which only test blocks import.
fn DiagnosticsFixture(comptime fakes: type) type {
    return struct {
        gateway: fakes.FakeZlsGateway,
        store: fakes.FakeWorkspaceStore,
        scanner: fakes.FakeWorkspaceScanner,
        commands: fakes.FakeCommandRunner,

        const Self = @This();
        const sync: ports.ZlsSyncRequest = .{ .file = "src/main.zig", .content = null, .provenance = code_intel.provenance };
        const pull: ports.ZlsRequest = .{
            .method = "textDocument/diagnostic",
            .uri = "file:///repo/src/main.zig",
            .payload = "{\"textDocument\":{\"uri\":\"file:///repo/src/main.zig\"}}",
        };
        const check_resolve: ports.WorkspaceResolveRequest = .{ .path = "src/main.zig", .provenance = "zig_check source file" };
        const ast_check: ports.CommandRequest = .{
            .argv = &.{ "zig", "ast-check", "/repo/src/main.zig" },
            .cwd = "/repo",
            .timeout_ms = 1000,
            .max_stdout_bytes = @import("../../../app/usecases/core/zig_commands.zig").command_output_limit,
            .max_stderr_bytes = @import("../../../app/usecases/core/zig_commands.zig").command_output_limit,
            .provenance = "zig ast-check",
        };

        fn init(self: *Self, allocator: std.mem.Allocator) void {
            self.* = .{
                .gateway = fakes.FakeZlsGateway.init(allocator),
                .store = fakes.FakeWorkspaceStore.init(allocator),
                .scanner = fakes.FakeWorkspaceScanner.init(allocator),
                .commands = fakes.FakeCommandRunner.init(allocator),
            };
        }

        fn deinit(self: *Self) void {
            self.commands.deinit();
            self.scanner.deinit();
            self.store.deinit();
            self.gateway.deinit();
        }

        fn context(self: *Self) app_context.Context {
            var ctx = zlsFallbackTestContext(self.gateway.port(), self.store.port(), self.scanner.port());
            ctx.ports.command_runner = self.commands.port();
            return ctx;
        }

        /// Queues the ast-check fallback run with `result`.
        fn expectAstCheck(self: *Self, result: ports.CommandResult) !void {
            try self.store.expectResolve(check_resolve, "/repo/src/main.zig");
            try self.commands.expectRun(ast_check, result);
        }

        fn verify(self: *Self) !void {
            try self.gateway.verify();
            try self.store.verify();
            try self.commands.verify();
        }
    };
}

test "zig_diagnostics answers from ZLS pull diagnostics or from the diagnostics ZLS pushes" {
    const allocator = std.testing.allocator;
    const Fixture = DiagnosticsFixture(@import("../../../testing/fakes/root.zig"));
    var fixture: Fixture = undefined;
    fixture.init(allocator);
    defer fixture.deinit();
    const context = fixture.context();
    const file_args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"file\":\"src/main.zig\"}", .{});
    defer file_args.deinit();

    // A ZLS that advertises diagnosticProvider answers the pull request; a
    // valid answer is returned as-is and nothing is spawned.
    try expectCapability(&fixture.gateway, "diagnosticProvider", true);
    try fixture.gateway.expectSync(Fixture.sync, .{ .uri = "file:///repo/src/main.zig", .basis = "workspace" });
    try fixture.gateway.expectRequest(Fixture.pull, .{ .method = "textDocument/diagnostic", .payload = "{\"result\":{\"kind\":\"full\",\"items\":[]}}" });
    const pulled = try zigDiagnostics(allocator, context, file_args.value);
    defer mcp_result.deinitToolResult(allocator, pulled);
    const pulled_obj = pulled.structuredContent.?.object;
    try std.testing.expectEqualStrings("textDocument/diagnostic", pulled_obj.get("method").?.string);
    try std.testing.expect(pulled_obj.get("ok").?.bool);
    try std.testing.expect(pulled_obj.get("degraded") == null);
    try std.testing.expect(pulled_obj.get("delivery") == null);

    // Without diagnosticProvider (ZLS 0.16/0.17), the pushed notification is
    // the answer, shaped like a pull report.
    try expectCapability(&fixture.gateway, "diagnosticProvider", false);
    try fixture.gateway.expectPublishedDiagnostics(Fixture.sync,
        \\{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"file:///repo/src/main.zig","diagnostics":[{"severity":1,"message":"expected ';' after statement"}]}}
    );
    const pushed = try zigDiagnostics(allocator, context, file_args.value);
    defer mcp_result.deinitToolResult(allocator, pushed);
    try std.testing.expect(!pushed.is_error);
    const pushed_obj = pushed.structuredContent.?.object;
    try std.testing.expectEqualStrings("textDocument/publishDiagnostics", pushed_obj.get("method").?.string);
    try std.testing.expectEqualStrings("push", pushed_obj.get("delivery").?.string);
    try std.testing.expect(pushed_obj.get("ok").?.bool);
    try std.testing.expect(pushed_obj.get("degraded") == null);
    const report = pushed_obj.get("result").?.object;
    try std.testing.expectEqualStrings("full", report.get("kind").?.string);
    const items = report.get("items").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("expected ';' after statement", items[0].object.get("message").?.string);

    // Inline content is synced and its pushed diagnostics are the answer.
    try expectCapability(&fixture.gateway, "diagnosticProvider", false);
    try fixture.gateway.expectPublishedDiagnostics(.{ .file = "src/main.zig", .content = "pub fn unsaved() void {}\n", .provenance = code_intel.provenance },
        \\{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"file:///repo/src/main.zig","diagnostics":[]}}
    );
    const content_args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"file\":\"src/main.zig\",\"content\":\"pub fn unsaved() void {}\\n\"}", .{});
    defer content_args.deinit();
    const unsaved = try zigDiagnostics(allocator, context, content_args.value);
    defer mcp_result.deinitToolResult(allocator, unsaved);
    try std.testing.expectEqual(@as(usize, 0), unsaved.structuredContent.?.object.get("result").?.object.get("items").?.array.items.len);

    // A pushed notification without a diagnostics array is not an answer.
    try expectCapability(&fixture.gateway, "diagnosticProvider", false);
    try fixture.gateway.expectPublishedDiagnostics(Fixture.sync, "{\"method\":\"textDocument/publishDiagnostics\",\"params\":{}}");
    try fixture.expectAstCheck(.{});
    const malformed = try zigDiagnostics(allocator, context, file_args.value);
    defer mcp_result.deinitToolResult(allocator, malformed);
    try std.testing.expectEqualStrings("zls_invalid_response", malformed.structuredContent.?.object.get("fallback").?.object.get("reason").?.string);

    try fixture.verify();
}

test "zig_diagnostics falls back to zig ast-check when ZLS cannot answer" {
    const allocator = std.testing.allocator;
    const Fixture = DiagnosticsFixture(@import("../../../testing/fakes/root.zig"));
    var fixture: Fixture = undefined;
    fixture.init(allocator);
    defer fixture.deinit();
    const context = fixture.context();
    const file_args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"file\":\"src/main.zig\"}", .{});
    defer file_args.deinit();

    // ZLS unavailable: ast-check runs on the saved file, and its errors are
    // the answer. `ok` is the check's verdict, not the fallback's.
    try fixture.gateway.expectCapabilityError(.{ .capability = "diagnosticProvider" }, error.Unavailable);
    try fixture.expectAstCheck(.{ .exit_code = 1, .stderr = "src/main.zig:1:5: error: expected ';' after declaration\n" });
    const unavailable = try zigDiagnostics(allocator, context, file_args.value);
    defer mcp_result.deinitToolResult(allocator, unavailable);
    try std.testing.expect(!unavailable.is_error);
    const obj = unavailable.structuredContent.?.object;
    try std.testing.expectEqualStrings("zig_diagnostics", obj.get("kind").?.string);
    try std.testing.expectEqualStrings("zig ast-check", obj.get("title").?.string);
    try std.testing.expect(!obj.get("ok").?.bool);
    try std.testing.expect(obj.get("degraded").?.bool);
    const fallback = obj.get("fallback").?.object;
    try std.testing.expectEqualStrings("zls_unavailable", fallback.get("reason").?.string);
    try std.testing.expectEqualStrings("textDocument/diagnostic", fallback.get("method").?.string);
    try std.testing.expectEqualStrings("zig_check", fallback.get("source_tool").?.string);
    try std.testing.expectEqualStrings("ast_check", fallback.get("engine").?.string);
    try std.testing.expectEqual(@as(i64, 1), obj.get("diagnostics").?.object.get("error_count").?.integer);

    // A session that was down when the call began fails with its restart
    // error (a missing ZLS binary is FileNotFound): still zls_unavailable. The
    // same error from a running session is a failed request.
    inline for (.{ .{ false, "zls_unavailable" }, .{ true, "zls_request_failed" } }) |case| {
        var session_context = context;
        session_context.zls_state.running = case[0];
        try expectCapability(&fixture.gateway, "diagnosticProvider", false);
        try fixture.gateway.expectPublishedDiagnosticsError(Fixture.sync, error.FileNotFound);
        try fixture.expectAstCheck(.{});
        const restart_failed = try zigDiagnostics(allocator, session_context, file_args.value);
        defer mcp_result.deinitToolResult(allocator, restart_failed);
        try std.testing.expectEqualStrings(case[1], restart_failed.structuredContent.?.object.get("fallback").?.object.get("reason").?.string);
    }

    // ZLS publishing nothing in time also falls back.
    try expectCapability(&fixture.gateway, "diagnosticProvider", false);
    try fixture.gateway.expectPublishedDiagnosticsError(Fixture.sync, error.RequestTimeout);
    try fixture.expectAstCheck(.{});
    const silent = try zigDiagnostics(allocator, context, file_args.value);
    defer mcp_result.deinitToolResult(allocator, silent);
    try std.testing.expect(silent.structuredContent.?.object.get("degraded").?.bool);

    // An LSP error answer to a pull request falls back; a clean check reports ok.
    try expectCapability(&fixture.gateway, "diagnosticProvider", true);
    try fixture.gateway.expectSync(Fixture.sync, .{ .uri = "file:///repo/src/main.zig", .basis = "workspace" });
    try fixture.gateway.expectRequest(Fixture.pull, .{ .method = "textDocument/diagnostic", .payload = "{\"error\":{\"code\":-32601,\"message\":\"unsupported\"}}" });
    try fixture.expectAstCheck(.{});
    const errored = try zigDiagnostics(allocator, context, file_args.value);
    defer mcp_result.deinitToolResult(allocator, errored);
    const errored_obj = errored.structuredContent.?.object;
    try std.testing.expect(errored_obj.get("ok").?.bool);
    try std.testing.expectEqualStrings("zls_error_response", errored_obj.get("fallback").?.object.get("reason").?.string);

    // Inline content gets no fallback: ast-check would check the saved file.
    try fixture.gateway.expectCapabilityError(.{ .capability = "diagnosticProvider" }, error.Unavailable);
    const content_args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"file\":\"src/main.zig\",\"content\":\"pub fn unsaved() void {}\\n\"}", .{});
    defer content_args.deinit();
    const unsaved = try zigDiagnostics(allocator, context, content_args.value);
    defer mcp_result.deinitToolResult(allocator, unsaved);
    try std.testing.expectEqualStrings("backend_error", unsaved.structuredContent.?.object.get("kind").?.string);
    try std.testing.expect(unsaved.structuredContent.?.object.get("degraded") == null);

    // A path outside the workspace is the caller's error, not a ZLS failure.
    try expectCapability(&fixture.gateway, "diagnosticProvider", false);
    try fixture.gateway.expectPublishedDiagnosticsError(.{ .file = "../escape.zig", .content = null, .provenance = code_intel.provenance }, error.PathOutsideWorkspace);
    const escape_args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"file\":\"../escape.zig\"}", .{});
    defer escape_args.deinit();
    const escaped = try zigDiagnostics(allocator, context, escape_args.value);
    defer mcp_result.deinitToolResult(allocator, escaped);
    try std.testing.expect(escaped.is_error);
    try std.testing.expect(escaped.structuredContent.?.object.get("degraded") == null);

    // When zig itself cannot run, the plain zig_check command error is returned.
    try fixture.gateway.expectCapabilityError(.{ .capability = "diagnosticProvider" }, error.Unavailable);
    try fixture.store.expectResolve(Fixture.check_resolve, "/repo/src/main.zig");
    try fixture.commands.expectRunError(Fixture.ast_check, error.FileNotFound);
    const no_zig = try zigDiagnostics(allocator, context, file_args.value);
    defer mcp_result.deinitToolResult(allocator, no_zig);
    try std.testing.expectEqualStrings("command_error", no_zig.structuredContent.?.object.get("kind").?.string);
    try std.testing.expect(no_zig.structuredContent.?.object.get("degraded") == null);

    try fixture.verify();
}

test "zig_document_status and zig_document_close report tracked document state" {
    const fakes = @import("../../../testing/fakes/root.zig");
    const allocator = std.testing.allocator;
    var gateway = fakes.FakeZlsGateway.init(allocator);
    defer gateway.deinit();
    const context = zlsAdapterTestContext(gateway.port());
    const args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"file\":\"src/main.zig\"}", .{});
    defer args.deinit();

    // A file that is not open reports that, with no invented version.
    gateway.document_status = .{
        .uri = "file:///repo/src/main.zig",
        .open_documents = 2,
        .max_open_documents = 256,
        .session_running = true,
    };
    const not_open = try zigDocumentStatus(allocator, context, args.value);
    defer mcp_result.deinitToolResult(allocator, not_open);
    const not_open_obj = not_open.structuredContent.?.object;
    try std.testing.expect(!not_open_obj.get("open").?.bool);
    try std.testing.expect(not_open_obj.get("version").? == .null);
    try std.testing.expect(not_open_obj.get("content_hash").? == .null);
    try std.testing.expectEqual(@as(i64, 2), not_open_obj.get("open_documents").?.integer);
    try std.testing.expectEqual(@as(i64, 256), not_open_obj.get("max_open_documents").?.integer);

    // An open document reports the version and unsaved state the session tracks.
    gateway.document_status = .{
        .uri = "file:///repo/src/main.zig",
        .open = true,
        .version = 3,
        .dirty = true,
        .content_hash = 0xabc,
        .retained_bytes = 21,
        .open_documents = 3,
        .max_open_documents = 256,
        .session_running = true,
    };
    const open = try zigDocumentStatus(allocator, context, args.value);
    defer mcp_result.deinitToolResult(allocator, open);
    const open_obj = open.structuredContent.?.object;
    try std.testing.expectEqualStrings("file:///repo/src/main.zig", open_obj.get("uri").?.string);
    try std.testing.expect(open_obj.get("open").?.bool);
    try std.testing.expectEqual(@as(i64, 3), open_obj.get("version").?.integer);
    try std.testing.expect(open_obj.get("dirty").?.bool);
    try std.testing.expectEqualStrings("0000000000000abc", open_obj.get("content_hash").?.string);
    try std.testing.expectEqual(@as(i64, 21), open_obj.get("retained_bytes").?.integer);
    try std.testing.expect(open_obj.get("zls_running").?.bool);

    gateway.close_result = .{ .uri = "file:///repo/src/main.zig", .was_open = true, .notified = true };
    const closed = try zigDocumentClose(allocator, context, args.value);
    defer mcp_result.deinitToolResult(allocator, closed);
    const closed_obj = closed.structuredContent.?.object;
    try std.testing.expect(!closed_obj.get("open").?.bool);
    try std.testing.expect(closed_obj.get("was_open").?.bool);
    try std.testing.expect(closed_obj.get("zls_notified").?.bool);
    try std.testing.expectEqual(@as(usize, 1), gateway.close_records.items.len);
    try std.testing.expectEqualStrings("src/main.zig", gateway.close_records.items[0]);
    try std.testing.expectEqual(@as(usize, 2), gateway.document_status_records.items.len);
    // Neither tool syncs the document or asks ZLS for anything.
    try std.testing.expectEqual(@as(usize, 0), gateway.syncCalls().len);
    try std.testing.expectEqual(@as(usize, 0), gateway.requestCalls().len);

    const close_without_file = try zigDocumentClose(allocator, context, null);
    defer mcp_result.deinitToolResult(allocator, close_without_file);
    try std.testing.expect(close_without_file.is_error);
    const status_without_file = try zigDocumentStatus(allocator, context, null);
    defer mcp_result.deinitToolResult(allocator, status_without_file);
    try std.testing.expect(status_without_file.is_error);
}

test "a ZLS call the client cancelled is reported as cancelled, not as a ZLS failure" {
    const fakes = @import("../../../testing/fakes/root.zig");
    const allocator = std.testing.allocator;
    var gateway = fakes.FakeZlsGateway.init(allocator);
    defer gateway.deinit();
    const context = zlsAdapterTestContext(gateway.port());

    // Cancelled while syncing the document, and while waiting for the answer.
    try gateway.expectSyncError(.{
        .file = "src/main.zig",
        .content = "const a = 1;",
        .provenance = "zig_document_open",
    }, error.Cancelled);
    const open_args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"file\":\"src/main.zig\",\"content\":\"const a = 1;\"}", .{});
    defer open_args.deinit();
    const open = try zigDocumentOpen(allocator, context, open_args.value);
    defer mcp_result.deinitToolResult(allocator, open);

    try expectCapability(&gateway, "hoverProvider", true);
    try gateway.expectSync(.{
        .file = "src/main.zig",
        .content = null,
        .provenance = code_intel.provenance,
    }, .{ .uri = "file:///repo/src/main.zig", .basis = "workspace" });
    try gateway.expectRequestError(.{
        .method = "textDocument/hover",
        .uri = "file:///repo/src/main.zig",
        .payload = "{\"textDocument\":{\"uri\":\"file:///repo/src/main.zig\"},\"position\":{\"line\":0,\"character\":0}}",
    }, error.Cancelled);
    const hover_args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"file\":\"src/main.zig\",\"line\":0,\"character\":0}", .{});
    defer hover_args.deinit();
    const hover = try zigHover(allocator, context, hover_args.value);
    defer mcp_result.deinitToolResult(allocator, hover);

    for ([_]mcp.tools.ToolResult{ open, hover }, [_][]const u8{ "zig_document_open", "zig_hover" }) |result, tool_name| {
        try std.testing.expect(result.is_error);
        const obj = result.structuredContent.?.object;
        try std.testing.expectEqualStrings("cancelled", obj.get("kind").?.string);
        try std.testing.expect(obj.get("cancelled").?.bool);
        try std.testing.expectEqualStrings("cancelled", obj.get("error_kind").?.string);
        try std.testing.expectEqualStrings(tool_name, obj.get("tool").?.string);
        // No advice to check or restart ZLS.
        try std.testing.expect(std.mem.indexOf(u8, obj.get("resolution").?.string, "ZLS") == null);
        try std.testing.expect(obj.get("code") == null);
    }
    try gateway.verify();
}

test "document limits are reported as document_state_limit and not as a path error" {
    const fakes = @import("../../../testing/fakes/root.zig");
    const allocator = std.testing.allocator;
    var gateway = fakes.FakeZlsGateway.init(allocator);
    defer gateway.deinit();
    const context = zlsAdapterTestContext(gateway.port());

    try gateway.expectSyncError(.{
        .file = "src/main.zig",
        .content = "const a = 1;",
        .provenance = "zig_document_open",
    }, error.OpenDocumentLimitExceeded);
    const open_args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"file\":\"src/main.zig\",\"content\":\"const a = 1;\"}", .{});
    defer open_args.deinit();
    const limited = try zigDocumentOpen(allocator, context, open_args.value);
    defer mcp_result.deinitToolResult(allocator, limited);
    try std.testing.expect(limited.is_error);
    const limited_obj = limited.structuredContent.?.object;
    try std.testing.expectEqualStrings("document_state_limit", limited_obj.get("code").?.string);
    try std.testing.expectEqualStrings("document_state_limit", limited_obj.get("error_kind").?.string);
    try std.testing.expectEqualStrings("OpenDocumentLimitExceeded", limited_obj.get("error").?.string);
    try std.testing.expectEqualStrings("zls", limited_obj.get("category").?.string);
    try std.testing.expectEqualStrings("src/main.zig", limited_obj.get("path").?.string);
    try std.testing.expect(std.mem.indexOf(u8, limited_obj.get("resolution").?.string, "zig_document_close") != null);

    // A path the sandbox rejects keeps the workspace-path shape.
    try gateway.expectSyncError(.{
        .file = "../escape.zig",
        .content = "const a = 1;",
        .provenance = "zig_document_open",
    }, error.PathOutsideWorkspace);
    const escape_args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"file\":\"../escape.zig\",\"content\":\"const a = 1;\"}", .{});
    defer escape_args.deinit();
    const escaped = try zigDocumentOpen(allocator, context, escape_args.value);
    defer mcp_result.deinitToolResult(allocator, escaped);
    try std.testing.expectEqualStrings("workspace_path", escaped.structuredContent.?.object.get("category").?.string);

    // Close and status without a session report the backend, not the path.
    const file_args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"file\":\"src/main.zig\"}", .{});
    defer file_args.deinit();
    const close_unavailable = try zigDocumentClose(allocator, context, file_args.value);
    defer mcp_result.deinitToolResult(allocator, close_unavailable);
    try std.testing.expectEqualStrings("backend_error", close_unavailable.structuredContent.?.object.get("kind").?.string);
    const status_unavailable = try zigDocumentStatus(allocator, context, file_args.value);
    defer mcp_result.deinitToolResult(allocator, status_unavailable);
    try std.testing.expectEqualStrings("unavailable", status_unavailable.structuredContent.?.object.get("error_kind").?.string);

    try gateway.verify();
}
