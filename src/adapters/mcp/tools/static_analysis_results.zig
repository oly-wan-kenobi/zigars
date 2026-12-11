//! Result projection and error shaping for the static-analysis MCP tools:
//! semantic-index, static-value, selector, lint, zwanzig, graph, and
//! code-index export results, plus the structured tool errors those tools
//! return for workspace, semantic, lint, and argument failures. Extracted
//! from static_analysis.zig so the handler module stays focused on argument
//! dispatch. Leaf layer: it never calls the handlers.
const std = @import("std");
const mcp = @import("mcp");

const app_context = @import("../../../app/context.zig");
const analysis_contracts = @import("../../../domain/zig/static_analysis_contracts.zig");
const backend_contracts = @import("../../../domain/zig/backend_contracts.zig");
const lint_intelligence = @import("../../../app/usecases/static_analysis/lint_intelligence.zig");
const semantic_index = @import("../../../app/usecases/static_analysis/semantic_index.zig");
const toolchain_awareness = @import("../../../app/usecases/static_analysis/toolchain_awareness.zig");
const workspace_scans = @import("../../../app/usecases/static_analysis/workspace_scans.zig");
const mcp_errors = @import("../errors.zig");
const mcp_result = @import("../result.zig");

// Adapter support helpers extracted to static_analysis_support.zig.
const sa_support = @import("static_analysis_support.zig");
const argBool = sa_support.argBool;
const argInt = sa_support.argInt;
const argString = sa_support.argString;
const objectString = sa_support.objectString;
const ownedString = sa_support.ownedString;
const putMetadata = sa_support.putMetadata;
const semanticCacheStatusValue = sa_support.semanticCacheStatusValue;
const semanticErrorCategory = sa_support.semanticErrorCategory;
const semanticErrorCode = sa_support.semanticErrorCode;
const semanticErrorResolution = sa_support.semanticErrorResolution;
const semanticErrorRetryable = sa_support.semanticErrorRetryable;
const splitArgs = sa_support.splitArgs;
const timeoutMs = sa_support.timeoutMs;

/// Output format of the backend lint tools (`zig_zlint`, `zig_zwanzig`).
const LintFormat = backend_contracts.ZwanzigLintFormat;

/// Parses the lint `format` selector; json when absent, null when unknown.
pub fn lintFormat(args: ?std.json.Value) ?LintFormat {
    const raw = argString(args, "format") orelse return .json;
    return std.meta.stringToEnum(LintFormat, raw);
}

/// Structured invalid-argument error for an unknown lint `format`.
pub fn invalidLintFormat(allocator: std.mem.Allocator, comptime tool_name: []const u8, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    return mcp_errors.invalidArgument(allocator, tool_name, "format", "one of json, sarif", argString(args, "format") orelse "", "Set format to json (default) or sarif, or omit it.");
}

/// Evidence-contract key for a lint result: the tool id for JSON output,
/// `<tool id>/sarif` for SARIF output.
fn lintContractKey(comptime tool_name: []const u8, format: LintFormat) []const u8 {
    return switch (format) {
        .json => tool_name,
        .sarif => tool_name ++ "/sarif",
    };
}

/// Records the selected `format` on an object result that does not set one.
fn putLintFormat(scratch: std.mem.Allocator, value: *std.json.Value, format: LintFormat) mcp.tools.ToolError!void {
    switch (value.*) {
        .object => |*obj| if (obj.get("format") == null) try obj.put(scratch, "format", .{ .string = format.name() }),
        else => {},
    }
}

/// Returns the MCP tool result for the parser-backed (engine=ast) semantic index.
pub fn semanticIndexResult(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
    tool_name: []const u8,
    force_refresh: bool,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const index = semantic_index.buildIndex(scratch, context, .{
        .limit = argInt(args, "limit") orelse semantic_index.default_limit,
        .refresh = force_refresh,
        .tool_name = tool_name,
    }) catch |err| return semanticToolError(allocator, tool_name, "semantic_index", "build_or_read", err);

    var value = index.value;
    switch (value) {
        .object => |*obj| {
            try putMetadata(scratch, obj, tool_name);
            try obj.put(scratch, "cache", try semanticCacheStatusValue(scratch, index.cache));
            try obj.put(scratch, "engine", .{ .string = "ast" });
        },
        else => {},
    }
    try stampParserToolchain(scratch, context, tool_name, &value);
    return mcp_result.structured(allocator, value);
}

/// Finishes a use case that already produced a JSON value (or error): on success
/// it stamps contract metadata, plus parser/toolchain metadata for
/// parser-backed tools, and wraps it; on error it maps to a structured static
/// tool error.
pub fn staticValueResult(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    tool_name: []const u8,
    result: anyerror!std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var value = result catch |err| return staticToolError(allocator, tool_name, "run_static_analysis", "static_analysis", err);
    try stampStaticMetadata(scratch, tool_name, &value);
    try stampParserToolchain(scratch, context, tool_name, &value);
    return mcp_result.structured(allocator, value);
}

/// Finishes a non-default selector variant of a merged tool: the use-case
/// value gets the surviving tool id as `kind`, the selector echo
/// (`selector` = `variant`), and the `<tool>/<variant>` evidence contract,
/// plus parser/toolchain metadata when that contract is parser-backed.
pub fn variantValueResult(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    comptime tool_name: []const u8,
    comptime selector: []const u8,
    comptime variant: []const u8,
    result: anyerror!std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    return selectorValueResult(allocator, context, tool_name, selector, variant, tool_name ++ "/" ++ variant, result);
}

/// Finishes one selector value of a merged tool with an explicit evidence
/// contract key (the tool id for its default variant): sets `kind` to the
/// surviving tool id, echoes `selector` = `variant`, and stamps the contract.
pub fn selectorValueResult(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    comptime tool_name: []const u8,
    comptime selector: []const u8,
    comptime variant: []const u8,
    comptime contract_key: []const u8,
    result: anyerror!std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var value = result catch |err| return staticToolError(allocator, tool_name, "run_static_analysis", "static_analysis", err);
    switch (value) {
        .object => |*obj| {
            try obj.put(scratch, "kind", .{ .string = tool_name });
            try obj.put(scratch, selector, .{ .string = variant });
            try putMetadata(scratch, obj, contract_key);
        },
        else => {},
    }
    try stampParserToolchain(scratch, context, contract_key, &value);
    return mcp_result.structured(allocator, value);
}

/// Structured invalid-argument error for an unknown merged-tool selector value.
pub fn invalidSelector(allocator: std.mem.Allocator, comptime tool_name: []const u8, comptime field: []const u8, comptime expected: []const u8, actual: []const u8, comptime resolution: []const u8) mcp.tools.ToolError!mcp.tools.ToolResult {
    return mcp_errors.invalidArgument(allocator, tool_name, field, expected, actual, resolution);
}

/// Stamps parser/toolchain metadata onto parser-backed results (manifest tier
/// `parser_backed`) after the contract metadata, so a release mismatch can
/// lower the declared confidence; other tiers are left unchanged. A mismatch
/// cross-checks a bounded workspace sample with `zig ast-check`.
pub fn stampParserToolchain(
    scratch: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    tool_name: []const u8,
    value: *std.json.Value,
) mcp.tools.ToolError!void {
    const contract = analysis_contracts.forTool(tool_name) orelse return;
    if (contract.tier != .parser_backed) return;
    switch (value.*) {
        .object => |*obj| toolchain_awareness.stamp(scratch, obj, toolchain_awareness.fromStatic(context), .workspace) catch return error.OutOfMemory,
        else => {},
    }
}

/// Returns an allocator-owned JSON value for static structured.
pub fn staticStructuredValue(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    tool_name: []const u8,
    value: std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var mutable = value;
    try stampStaticMetadata(scratch, tool_name, &mutable);
    return mcp_result.structured(allocator, mutable);
}

/// Stamps `kind` and the tool's contract metadata onto an object result.
pub fn stampStaticMetadata(scratch: std.mem.Allocator, tool_name: []const u8, value: *std.json.Value) mcp.tools.ToolError!void {
    switch (value.*) {
        .object => |*obj| {
            // The `analysis_result` outputSchema declares `kind` as required; the
            // text path sets it centrally (staticTextResult). Stamp it here too so
            // every JSON-path result — including the zig_imports graph, whose builder
            // historically omitted it — satisfies the declared contract.
            if (obj.get("kind") == null) try obj.put(scratch, "kind", .{ .string = tool_name });
            try putMetadata(scratch, obj, tool_name);
        },
        else => {},
    }
}

/// Returns the MCP tool result for static text.
fn staticTextResult(allocator: std.mem.Allocator, tool_name: []const u8, body: []const u8) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var obj = std.json.ObjectMap.empty;
    try obj.put(scratch, "kind", .{ .string = tool_name });
    try putMetadata(scratch, &obj, tool_name);
    try obj.put(scratch, "text", .{ .string = body });
    return mcp_result.structured(allocator, .{ .object = obj });
}

/// Returns an allocator-owned JSON value for import graph JSON.
pub fn importGraphJsonValue(allocator: std.mem.Allocator, graph: workspace_scans.ImportGraphResult) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var files = std.json.Array.init(allocator);
    for (graph.files) |file| {
        var imports = std.json.Array.init(allocator);
        for (file.imports) |import_item| {
            try imports.append(try ownedString(allocator, import_item.import));
        }
        var file_obj = std.json.ObjectMap.empty;
        try file_obj.put(allocator, "file", try ownedString(allocator, file.file));
        try file_obj.put(allocator, "imports", .{ .array = imports });
        try files.append(.{ .object = file_obj });
    }
    var skipped_files = std.json.Array.init(allocator);
    for (graph.skipped_files) |item| {
        var skipped_obj = std.json.ObjectMap.empty;
        try skipped_obj.put(allocator, "path", try ownedString(allocator, item.path));
        try skipped_obj.put(allocator, "error", try ownedString(allocator, item.error_name));
        try skipped_files.append(.{ .object = skipped_obj });
    }

    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "files", .{ .array = files });
    try obj.put(allocator, "file_count", .{ .integer = @intCast(graph.files.len) });
    try obj.put(allocator, "skipped_files", .{ .array = skipped_files });
    try obj.put(allocator, "skipped_file_count", .{ .integer = @intCast(graph.skipped_files.len) });
    return .{ .object = obj };
}

/// Maps static tool error failures to structured MCP errors.
pub fn staticToolError(
    allocator: std.mem.Allocator,
    tool_name: []const u8,
    operation: []const u8,
    phase: []const u8,
    err: anyerror,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Preserve a single error-shaping path so callers receive consistent metadata.
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return mcp_errors.fromError(allocator, .{
        .tool = tool_name,
        .operation = operation,
        .phase = phase,
        .code = staticErrorCode(err),
        .category = staticErrorCategory(err),
        .retryable = staticErrorRetryable(err),
        .resolution = staticErrorResolution(err),
    }, err);
}

/// Maps static path error failures to structured MCP errors.
pub fn staticPathError(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    tool_name: []const u8,
    path: []const u8,
    err: anyerror,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Preserve a single error-shaping path so callers receive consistent metadata.
    return switch (err) {
        error.PathOutsideWorkspace, error.PathTooLong, error.EmptyPath, error.UnsafeWindowsPath => mcp_errors.workspacePath(allocator, tool_name, path, context.workspace.root, err),
        else => staticToolError(allocator, tool_name, "resolve_workspace_path", "workspace_path", err),
    };
}

/// Maps static error code failures to structured MCP errors.
pub fn staticErrorCode(err: anyerror) []const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return switch (err) {
        error.MissingCommandRunner => "missing_command_runner",
        error.PathOutsideWorkspace, error.PathTooLong, error.EmptyPath, error.UnsafeWindowsPath => "workspace_path",
        error.FileNotFound, error.NotFound => "file_not_found",
        error.Timeout, error.RequestTimeout => "timeout",
        error.OutputLimitExceeded, error.StreamTooLong => "output_limit",
        else => "static_analysis_failed",
    };
}

/// Maps static error category failures to structured MCP errors.
pub fn staticErrorCategory(err: anyerror) []const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return switch (err) {
        error.MissingCommandRunner => "configuration",
        error.PathOutsideWorkspace, error.PathTooLong, error.EmptyPath, error.UnsafeWindowsPath => "workspace_path",
        error.FileNotFound, error.NotFound => "filesystem",
        error.Timeout, error.RequestTimeout => "timeout",
        error.OutputLimitExceeded, error.StreamTooLong => "output_limit",
        else => "static_analysis",
    };
}

/// Maps static error retryable failures to structured MCP errors.
pub fn staticErrorRetryable(err: anyerror) bool {
    return switch (err) {
        error.Timeout, error.RequestTimeout => true,
        else => false,
    };
}

/// Maps static error resolution failures to structured MCP errors.
pub fn staticErrorResolution(err: anyerror) []const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return switch (err) {
        error.MissingCommandRunner => "Run this tool through a runtime that supplies the command runner port.",
        error.PathOutsideWorkspace, error.PathTooLong, error.EmptyPath, error.UnsafeWindowsPath => "Retry with a non-empty workspace-relative path inside the configured workspace.",
        error.FileNotFound, error.NotFound => "Create the expected build or source file, or call a nullable project summary tool first.",
        error.Timeout, error.RequestTimeout => "Retry with a smaller scope or a larger timeout_ms value.",
        else => "Retry with a smaller limit or inspect unreadable workspace files.",
    };
}

/// Returns the MCP tool result for source refs.
pub fn sourceRefsResult(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
    tool_name: []const u8,
    symbol: []const u8,
    calls_only: bool,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const value = semantic_index.sourceRefs(scratch, context, .{
        .symbol = symbol,
        .calls_only = calls_only,
        .limit = argInt(args, "limit") orelse 100,
        .timeout_ms = timeoutMs(context, args),
    }) catch |err| return semanticToolError(allocator, tool_name, "scan_sources", "scan_sources", err);
    return structuredSemanticValue(allocator, scratch, tool_name, value);
}

/// Returns the MCP tool result for export index.
pub fn exportIndexResult(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
    tool_name: []const u8,
    format: []const u8,
    default_output: []const u8,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const output = argString(args, "output") orelse default_output;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var value = semantic_index.exportIndex(scratch, context, .{
        .tool_name = tool_name,
        .format = format,
        .output = output,
        .limit = argInt(args, "limit") orelse semantic_index.default_limit,
        .apply = argBool(args, "apply", false),
        .refresh = argBool(args, "refresh", false),
    }) catch |err| return exportError(allocator, context, tool_name, output, err);
    try addExportMetadata(scratch, &value, tool_name);
    try stampParserToolchain(scratch, context, tool_name, &value);
    return mcp_result.structured(allocator, value);
}

/// Adds cache export metadata to a structured semantic-index result.
fn addExportMetadata(allocator: std.mem.Allocator, value: *std.json.Value, tool_name: []const u8) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    switch (value.*) {
        .object => |*obj| {
            try putMetadata(allocator, obj, tool_name);
            if (obj.getPtr("artifact_preview")) |preview| switch (preview.*) {
                .object => |*preview_obj| {
                    try putMetadata(allocator, preview_obj, tool_name);
                    if (preview_obj.getPtr("index")) |index| switch (index.*) {
                        .object => |*index_obj| try putMetadata(allocator, index_obj, tool_name),
                        else => {},
                    };
                },
                else => {},
            };
        },
        else => {},
    }
}

/// Returns an allocator-owned JSON value for structured semantic.
pub fn structuredSemanticValue(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    tool_name: []const u8,
    value: std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var mutable = value;
    switch (mutable) {
        .object => |*obj| try putMetadata(scratch, obj, tool_name),
        else => {},
    }
    return mcp_result.structured(allocator, mutable);
}

/// Contract metadata plus parser/toolchain metadata for parser-backed
/// semantic-index queries.
pub fn structuredParserSemanticValue(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    tool_name: []const u8,
    value: std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    var mutable = value;
    switch (mutable) {
        .object => |*obj| try putMetadata(scratch, obj, tool_name),
        else => {},
    }
    try stampParserToolchain(scratch, context, tool_name, &mutable);
    return mcp_result.structured(allocator, mutable);
}

/// Returns an allocator-owned JSON value for structured lint.
pub fn structuredLintValue(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    tool_name: []const u8,
    value: std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    return structuredLintValueWithContract(allocator, scratch, tool_name, tool_name, value);
}

/// Wraps a lint result, stamping the `contract_key` evidence contract when the
/// result is the tool's own payload (its `kind` is `tool_name`).
fn structuredLintValueWithContract(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    tool_name: []const u8,
    contract_key: []const u8,
    value: std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var mutable = value;
    switch (mutable) {
        .object => |*obj| {
            if (objectString(obj.*, "kind")) |kind| {
                if (std.mem.eql(u8, kind, tool_name)) try putMetadata(scratch, obj, contract_key);
            }
        },
        else => {},
    }
    return mcp_result.structured(allocator, mutable);
}

/// Returns an allocator-owned JSON value for structured zwanzig, stamping the
/// `contract_key` evidence contract.
pub fn structuredZwanzigValue(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    tool_name: []const u8,
    contract_key: []const u8,
    value: std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var mutable = value;
    switch (mutable) {
        .object => |*obj| {
            if (obj.get("tool") == null) try obj.put(scratch, "tool", .{ .string = tool_name });
            if (obj.get("backend") == null) try obj.put(scratch, "backend", .{ .string = "zwanzig" });
            if (obj.get("optional_backend") == null) try obj.put(scratch, "optional_backend", .{ .bool = true });
            try putMetadata(scratch, obj, contract_key);
        },
        else => {},
    }
    return mcp_result.structured(allocator, mutable);
}

/// Returns an allocator-owned JSON value for structured graph.
pub fn structuredGraphValue(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    value: std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var mutable = value;
    switch (mutable) {
        .object => |*obj| {
            if (objectString(obj.*, "kind")) |kind| {
                if (std.mem.eql(u8, kind, "zig_analysis_graphs")) try putMetadata(scratch, obj, "zig_analysis_graphs");
            }
        },
        else => {},
    }
    return mcp_result.structured(allocator, mutable);
}

/// Checks rule-selection values and free-form `args` against the lint backend
/// argument policy (`lint_intelligence.checkBackendArgs`): no `@file` response
/// files, no source-mutating flags outside `zig_zlint_fix`'s apply gate, no
/// second copy of a flag zigars sets itself, and no path operand that leaves
/// the workspace. Returns the argument error to send, or null when every token
/// may be forwarded. Runs before the use case so nothing is created or
/// executed for a refused call.
pub fn lintBackendArgsError(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    tool_name: []const u8,
    rule_lists: []const lint_intelligence.RuleList,
    extra: []const []const u8,
) mcp.tools.ToolError!?mcp.tools.ToolResult {
    const rejection = (try lint_intelligence.checkBackendArgs(scratch, context, rule_lists, extra)) orelse return null;
    return try mcp_errors.result(allocator, .{
        .kind = "argument_error",
        .tool = tool_name,
        .operation = "parse_arguments",
        .phase = "validate_argument",
        .code = "invalid_argument",
        .category = "argument",
        .resolution = rejection.reason.resolution(),
        .details = &.{
            .{ .key = "field", .value = .{ .string = rejection.field } },
            .{ .key = "expected", .value = .{ .string = rejection.reason.expected() } },
            .{ .key = "actual", .value = .{ .string = rejection.arg } },
            .{ .key = "policy_reason", .value = .{ .string = rejection.reason.code() } },
        },
    });
}

/// Returns the MCP tool result for ZLint diagnostics in the selected format.
pub fn zlintDiagnosticsResult(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
    format: LintFormat,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const tool_name = "zig_zlint";
    const raw_extra_args = argString(args, "args") orelse "";
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const extra = splitArgs(scratch, raw_extra_args) catch |err| return splitToolArgsError(allocator, tool_name, "args", raw_extra_args, err);
    const path = argString(args, "path") orelse ".";
    const config = argString(args, "config");
    const rules = argString(args, "rules");
    if (try lintBackendArgsError(allocator, scratch, context, tool_name, &.{.{ .field = "rules", .value = rules }}, extra)) |rejected| return rejected;
    var value = lint_intelligence.runZlintDiagnostics(scratch, context, .{
        .tool_name = tool_name,
        .path = path,
        .config = config,
        .rules = rules,
        .extra = extra,
        .timeout_ms = timeoutMs(context, args),
        .sarif = format == .sarif,
    }) catch |err| return lintToolError(allocator, context, tool_name, config orelse path, "run_zlint_diagnostics", "run_backend", err);
    try putLintFormat(scratch, &value, format);
    return structuredLintValueWithContract(allocator, scratch, tool_name, lintContractKey(tool_name, format), value);
}

/// Returns the MCP tool result for zwanzig lint in the selected format.
pub fn zwanzigLintResult(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
    format: LintFormat,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const tool_name = "zig_zwanzig";
    const raw_extra_args = argString(args, "args") orelse "";
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const extra = splitArgs(scratch, raw_extra_args) catch |err| return splitToolArgsError(allocator, tool_name, "args", raw_extra_args, err);
    const path = argString(args, "path") orelse ".";
    const config = argString(args, "config");
    const rules_do = argString(args, "rules_do");
    const rules_skip = argString(args, "rules_skip");
    if (try lintBackendArgsError(allocator, scratch, context, tool_name, &.{
        .{ .field = "rules_do", .value = rules_do },
        .{ .field = "rules_skip", .value = rules_skip },
    }, extra)) |rejected| return rejected;
    var value = lint_intelligence.runZwanzigLint(scratch, context, .{
        .tool_name = tool_name,
        .format = format,
        .path = path,
        .config = config,
        .rules_do = rules_do,
        .rules_skip = rules_skip,
        .extra = extra,
        .timeout_ms = timeoutMs(context, args),
    }) catch |err| return lintToolError(allocator, context, tool_name, config orelse path, "run_zwanzig_lint", "run_backend", err);
    try putLintFormat(scratch, &value, format);
    return structuredZwanzigValue(allocator, scratch, tool_name, lintContractKey(tool_name, format), value);
}

/// Maps semantic tool error failures to structured MCP errors.
pub fn semanticToolError(
    allocator: std.mem.Allocator,
    tool_name: []const u8,
    operation: []const u8,
    phase: []const u8,
    err: anyerror,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Preserve a single error-shaping path so callers receive consistent metadata.
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return mcp_errors.fromError(allocator, .{
        .tool = tool_name,
        .operation = operation,
        .phase = phase,
        .code = semanticErrorCode(err),
        .category = semanticErrorCategory(err),
        .retryable = semanticErrorRetryable(err),
        .resolution = semanticErrorResolution(err),
    }, err);
}

/// Maps lint tool error failures to structured MCP errors.
pub fn lintToolError(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    tool_name: []const u8,
    path: []const u8,
    operation: []const u8,
    phase: []const u8,
    err: anyerror,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Preserve a single error-shaping path so callers receive consistent metadata.
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return switch (err) {
        error.PathOutsideWorkspace, error.PathTooLong, error.EmptyPath, error.ProtectedSourcePath, error.UnsafeWindowsPath => mcp_errors.workspacePath(allocator, tool_name, path, context.workspace.root, err),
        error.InvalidRequest => mcp_errors.invalidArgument(
            allocator,
            tool_name,
            "path",
            "workspace-relative path inside the configured workspace",
            path,
            "Retry with a workspace-relative path that can be resolved by the active zigars workspace.",
        ),
        else => mcp_errors.fromError(allocator, .{
            .tool = tool_name,
            .operation = operation,
            .phase = phase,
            .code = lintErrorCode(err),
            .category = lintErrorCategory(err),
            .retryable = lintErrorRetryable(err),
            .resolution = lintErrorResolution(err),
        }, err),
    };
}

/// Maps split tool args error failures to structured MCP errors.
pub fn splitToolArgsError(
    allocator: std.mem.Allocator,
    tool_name: []const u8,
    field: []const u8,
    actual: []const u8,
    err: anyerror,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Preserve a single error-shaping path so callers receive consistent metadata.
    return switch (err) {
        error.InvalidArguments => mcp_errors.invalidArgument(
            allocator,
            tool_name,
            field,
            "shell-style argument string",
            actual,
            "Quote arguments the same way you would in a shell command, or omit the field when no extra arguments are needed.",
        ),
        error.OutOfMemory => error.OutOfMemory,
        else => mcp_errors.fromError(allocator, .{
            .tool = tool_name,
            .operation = "parse_arguments",
            .phase = "split_extra_arguments",
            .code = "argument_parse_failed",
            .category = "argument",
            .resolution = "Inspect the extra argument string and retry with valid shell-style quoting.",
            .details = &.{
                .{ .key = "field", .value = .{ .string = field } },
                .{ .key = "actual", .value = .{ .string = actual } },
            },
        }, err),
    };
}

/// Maps lint error code failures to structured MCP errors.
pub fn lintErrorCode(err: anyerror) []const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return switch (err) {
        error.MissingCommandRunner => "missing_command_runner",
        error.PathOutsideWorkspace, error.PathTooLong, error.EmptyPath, error.UnsafeWindowsPath => "workspace_path",
        error.InvalidRequest => "invalid_request",
        error.FileNotFound, error.NotFound => "file_not_found",
        error.Timeout, error.RequestTimeout => "timeout",
        error.OutputLimitExceeded, error.StreamTooLong => "output_limit",
        else => "static_lint_failed",
    };
}

/// Maps lint error category failures to structured MCP errors.
pub fn lintErrorCategory(err: anyerror) []const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return switch (err) {
        error.MissingCommandRunner => "configuration",
        error.PathOutsideWorkspace, error.PathTooLong, error.EmptyPath, error.UnsafeWindowsPath => "workspace_path",
        error.InvalidRequest => "argument",
        error.FileNotFound, error.NotFound => "filesystem",
        error.Timeout, error.RequestTimeout => "timeout",
        error.OutputLimitExceeded, error.StreamTooLong => "output_limit",
        else => "static_analysis",
    };
}

/// Maps lint error retryable failures to structured MCP errors.
pub fn lintErrorRetryable(err: anyerror) bool {
    return switch (err) {
        error.Timeout, error.RequestTimeout => true,
        else => false,
    };
}

/// Maps lint error resolution failures to structured MCP errors.
pub fn lintErrorResolution(err: anyerror) []const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return switch (err) {
        error.MissingCommandRunner => "Run this tool through a runtime that supplies the command runner port.",
        error.PathOutsideWorkspace, error.PathTooLong, error.EmptyPath, error.UnsafeWindowsPath => "Retry with a non-empty workspace-relative path inside the configured workspace.",
        error.InvalidRequest => "Inspect the tools/list inputSchema and retry with valid arguments.",
        error.Timeout, error.RequestTimeout => "Retry with a smaller scope or a larger timeout_ms value.",
        error.OutputLimitExceeded, error.StreamTooLong => "Retry with narrower lint output, a smaller path scope, or backend flags that reduce output.",
        else => "Inspect the configured optional backend, workspace path, and tool arguments, then retry.",
    };
}

/// Maps export error failures to structured MCP errors.
pub fn exportError(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    tool_name: []const u8,
    output: []const u8,
    err: anyerror,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Preserve a single error-shaping path so callers receive consistent metadata.
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return switch (err) {
        error.PathOutsideWorkspace, error.PathTooLong, error.EmptyPath, error.UnsafeWindowsPath => mcp_errors.workspacePath(allocator, tool_name, output, context.workspace.root, err),
        else => semanticToolError(allocator, tool_name, "export_index", "export_index", err),
    };
}
