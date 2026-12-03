//! Stand-ins for ZLS answers. When ZLS is unavailable, does not advertise the
//! capability, fails the request, or answers with an LSP error,
//! `zig_document_symbols` answers from the in-process `std.zig.Ast`
//! declaration summary, `zig_workspace_symbols` from the heuristic workspace
//! declaration scan, and `zig_diagnostics` from `zig ast-check`, instead of a
//! `backend_error`. Every such result carries `degraded: true` and a
//! `fallback` object (backend, LSP method, reason, and the zigars engine that
//! answered), so a caller can tell it apart from a live ZLS answer, which has
//! neither field.
const std = @import("std");
const mcp = @import("mcp");

const analysis_contract = @import("../../../domain/zig/static_analysis_contracts.zig");
const result_limits = @import("../../../domain/result_limits.zig");
const app_context = @import("../../../app/context.zig");
const project_values = @import("../../../app/usecases/static_analysis/project_values.zig");
const source_summary_usecase = @import("../../../app/usecases/static_analysis/source_summary.zig");
const toolchain_awareness = @import("../../../app/usecases/static_analysis/toolchain_awareness.zig");
const core_adapter = @import("core.zig");
const static_source = @import("static_source_summary.zig");
const mcp_errors = @import("../errors.zig");
const mcp_result = @import("../result.zig");

/// Why a ZLS-backed tool answered without ZLS.
pub const Reason = struct {
    /// Tool the caller invoked; reported as the result `kind`.
    tool: []const u8,
    /// LSP method ZLS did not answer.
    method: []const u8,
    /// Machine-readable cause, such as `zls_unavailable`.
    reason: []const u8,
};

/// Workspace files the heuristic symbol scan reads at most, the same bound
/// `zig_semantic_index_build` engine=heuristic uses by default.
pub const workspace_scan_limit: usize = 500;
/// Matches returned when `zig_workspace_symbols` omits `limit`.
pub const default_match_limit: i64 = 100;

/// `zig_document_symbols` without ZLS: the parser-backed declaration list of
/// `file` (the `zig_decl_summary` engine=ast payload). Inline `content` is
/// parsed when given, after the sandbox resolves `file`; otherwise `file` is
/// read through the workspace sandbox.
pub fn documentSymbols(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, args: ?std.json.Value, why: Reason) mcp.tools.ToolError!mcp.tools.ToolResult {
    const file = argString(args, "file") orelse return mcp_errors.missingArgument(allocator, why.tool, "file", "workspace-relative Zig source path");
    const content = argString(args, "content");
    const source = (if (content) |text|
        source_summary_usecase.sourceFromContent(allocator, context, .{ .file = file, .contents = text })
    else
        source_summary_usecase.readSource(allocator, context, .{ .file = file })) catch |err| return static_source.readSourceArgError(allocator, context, why.tool, args, err);
    defer source.deinit(allocator);
    var summary = source_summary_usecase.parserSummary(allocator, .{ .file = source.file, .contents = source.bytes }) catch |err| return static_source.analysisToolError(allocator, why.tool, "parse_ast_declarations", err);
    defer summary.deinit(allocator);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var value = static_source.astDeclSummaryValue(scratch, source.file, summary, false) catch return error.OutOfMemory;
    putMarker(scratch, &value.object, why, "zig_decl_summary", "ast", "Declarations come from the in-process std.zig.Ast parser, not ZLS: line numbers and depth but no symbol ranges, children, or resolved types.") catch return error.OutOfMemory;
    // Inline content is not on disk, so the project toolchain cannot cross-check it.
    const scope: toolchain_awareness.CrossCheckScope = if (content != null)
        .{ .skip = "inline content is not on disk" }
    else
        .{ .file = .{ .path = source.file, .parser_ok = summary.parse.status == .ok } };
    toolchain_awareness.stamp(scratch, &value.object, toolchain_awareness.fromStatic(context), scope) catch return error.OutOfMemory;
    return mcp_result.structured(allocator, value);
}

/// `zig_workspace_symbols` without ZLS: declarations whose name contains
/// `query` (case-insensitive), from the heuristic line scan of up to
/// `workspace_scan_limit` workspace Zig files, capped at `limit` matches.
pub fn workspaceSymbols(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, args: ?std.json.Value, why: Reason) mcp.tools.ToolError!mcp.tools.ToolResult {
    const query = argString(args, "query") orelse return mcp_errors.missingArgument(allocator, why.tool, "query", "string");
    const limit: usize = @intCast(std.math.clamp(argInt(args, "limit") orelse default_match_limit, 1, result_limits.max_result_limit));
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const index = project_values.workspaceSymbolIndexValue(scratch, context, workspace_scan_limit) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return mcp_errors.fromError(allocator, .{
            .tool = why.tool,
            .operation = "workspace_symbol_scan",
            .phase = "scan_workspace",
            .code = "workspace_scan_failed",
            .category = "workspace",
            .resolution = "ZLS could not answer and the workspace scan failed; check that the workspace is readable, or configure ZLS with --zls-path.",
        }, err),
    };
    const found = (project_values.symbolCacheMatchesValue(scratch, index, query) catch return error.OutOfMemory).array.items;
    var matches = std.json.Array.init(scratch);
    matches.appendSlice(found[0..@min(found.len, limit)]) catch return error.OutOfMemory;

    var obj: std.json.ObjectMap = .empty;
    analysis_contract.putMetadata(scratch, &obj, "zig_semantic_index_build/heuristic") catch return error.OutOfMemory;
    putMarker(scratch, &obj, why, "zig_semantic_index_build", "heuristic", "Matches come from a line scan of declaration-looking lines, not ZLS: names only, no resolved types or containers.") catch return error.OutOfMemory;
    const fields = [_]struct { []const u8, std.json.Value }{
        .{ "query", .{ .string = query } },
        .{ "matches", .{ .array = matches } },
        .{ "match_count", .{ .integer = @intCast(matches.items.len) } },
        .{ "truncated", .{ .bool = found.len > matches.items.len } },
        .{ "file_count", index.object.get("file_count") orelse .{ .integer = 0 } },
        .{ "skipped_files", index.object.get("skipped_files") orelse .{ .integer = 0 } },
    };
    for (fields) |field| obj.put(scratch, field[0], field[1]) catch return error.OutOfMemory;
    return mcp_result.structured(allocator, .{ .object = obj });
}

/// `zig_diagnostics` without ZLS: `zig ast-check` on the saved `file` (the
/// `zig_check` result, in its command shape). `ok` stays the check's own
/// verdict, false when it found errors. The caller does not fall back for
/// inline `content`, which ast-check cannot see.
pub fn diagnostics(allocator: std.mem.Allocator, context: app_context.CoreCommandContext, args: ?std.json.Value, why: Reason) mcp.tools.ToolError!mcp.tools.ToolResult {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const fallback = fallbackValue(scratch, why, "zig_check", "ast_check", "Diagnostics come from `zig ast-check` on the saved file, not ZLS: syntax and AST-level errors only, with no type checking or semantic analysis.") catch return error.OutOfMemory;
    return core_adapter.zigCheckWithFields(allocator, context, args, &.{
        .{ .name = "kind", .value = .{ .string = why.tool } },
        .{ .name = "degraded", .value = .{ .bool = true } },
        .{ .name = "fallback", .value = fallback },
    });
}

/// Stamps the degraded-answer marker: `kind` is the invoked tool, `ok` is
/// true, `degraded` is true, and `fallback` says which LSP method ZLS did
/// not answer, why, and which zigars engine answered instead.
fn putMarker(allocator: std.mem.Allocator, obj: *std.json.ObjectMap, why: Reason, source_tool: []const u8, engine: []const u8, note: []const u8) error{OutOfMemory}!void {
    try obj.put(allocator, "kind", .{ .string = why.tool });
    try obj.put(allocator, "ok", .{ .bool = true });
    try obj.put(allocator, "degraded", .{ .bool = true });
    try obj.put(allocator, "fallback", try fallbackValue(allocator, why, source_tool, engine, note));
}

/// The `fallback` object: the LSP method ZLS did not answer, why, and the
/// zigars tool and engine that answered instead.
fn fallbackValue(allocator: std.mem.Allocator, why: Reason, source_tool: []const u8, engine: []const u8, note: []const u8) error{OutOfMemory}!std.json.Value {
    var fallback: std.json.ObjectMap = .empty;
    try fallback.put(allocator, "backend", .{ .string = "zls" });
    try fallback.put(allocator, "method", .{ .string = why.method });
    try fallback.put(allocator, "reason", .{ .string = why.reason });
    try fallback.put(allocator, "source_tool", .{ .string = source_tool });
    try fallback.put(allocator, "engine", .{ .string = engine });
    try fallback.put(allocator, "note", .{ .string = note });
    return .{ .object = fallback };
}

/// Reads a string argument when it is present with the expected type.
fn argString(args: ?std.json.Value, name: []const u8) ?[]const u8 {
    return mcp.tools.getString(args, name);
}

/// Reads an integer argument when it is present with the expected type.
fn argInt(args: ?std.json.Value, name: []const u8) ?i64 {
    return mcp.tools.getInteger(args, name);
}
