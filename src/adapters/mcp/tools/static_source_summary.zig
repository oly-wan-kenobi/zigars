//! Static-source-summary MCP adapters for AST declarations, imports, tests,
//! allocation sites, error sets, and public API snapshots.
const std = @import("std");
const mcp = @import("mcp");

const analysis_contract = @import("../../../domain/zig/static_analysis_contracts.zig");
const app_context = @import("../../../app/context.zig");
const source_summary_usecase = @import("../../../app/usecases/static_analysis/source_summary.zig");
const toolchain_awareness = @import("../../../app/usecases/static_analysis/toolchain_awareness.zig");
const zig_analysis = @import("../../../domain/zig/analysis.zig");
const ports = @import("../../../app/ports.zig");
const mcp_errors = @import("../errors.zig");
const mcp_result = @import("../result.zig");

/// Error set for source reads at this adapter boundary: the use case's
/// SourceError (sandbox and IO failures) plus MissingFile for an absent `file`
/// argument, which the adapter reports as a structured missing-argument error.
pub const ReadSourceError = source_summary_usecase.SourceError || error{
    MissingFile,
};

/// Handles MCP `zig_decl_summary` requests. engine=ast (default) returns the
/// parser-backed (std.zig.Ast) declaration list; engine=heuristic returns the
/// line-scan summary as text, or as JSON with `output_format=json`.
/// `public_only=true` keeps only `pub` declarations in either engine. Reads
/// `file` through the workspace sandbox.
pub fn zigDeclSummary(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    const engine = argString(args, "engine") orelse "ast";
    const public_only = argBool(args, "public_only");
    if (std.mem.eql(u8, engine, "ast")) return astDeclSummary(allocator, context, args, public_only);
    if (std.mem.eql(u8, engine, "heuristic")) return heuristicDeclSummary(allocator, context, args, public_only);
    return mcp_errors.invalidArgument(allocator, "zig_decl_summary", "engine", "one of ast, heuristic", engine, "Set engine to ast (parser-backed, default) or heuristic (line scan), or omit it.");
}

/// `zig_decl_summary` engine=heuristic: line-scan text summary (default) or
/// the JSON declaration list with `output_format=json`.
fn heuristicDeclSummary(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
    public_only: bool,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    const source = readSourceFromArgs(allocator, context, args) catch |err| return readSourceArgError(allocator, context, "zig_decl_summary", args, err);
    defer source.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    if (wantsJson(args)) {
        var declarations = source_summary_usecase.heuristicDeclarations(allocator, .{ .file = source.file, .contents = source.bytes }) catch return error.OutOfMemory;
        defer declarations.deinit(allocator);
        return mcp_result.structured(allocator, declSummaryValue(arena.allocator(), source.file, declarations, public_only) catch return error.OutOfMemory);
    }
    const kind: source_summary_usecase.SourceTextKind = if (public_only) .public_api else .decl_summary;
    const output = source_summary_usecase.textSummary(allocator, kind, .{ .file = source.file, .contents = source.bytes }) catch return error.OutOfMemory;
    defer allocator.free(output);
    var value = staticTextValueWithContract(arena.allocator(), "zig_decl_summary", heuristicDeclContract(public_only), output) catch return error.OutOfMemory;
    putDeclSelectors(arena.allocator(), &value.object, "heuristic", public_only) catch return error.OutOfMemory;
    return mcp_result.structured(allocator, value);
}

/// `zig_decl_summary` engine=ast: parser-backed declarations plus
/// parse-status and parser/toolchain metadata.
fn astDeclSummary(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
    public_only: bool,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    const source = readSourceFromArgs(allocator, context, args) catch |err| return readSourceArgError(allocator, context, "zig_decl_summary", args, err);
    defer source.deinit(allocator);
    var summary = source_summary_usecase.parserSummary(allocator, .{ .file = source.file, .contents = source.bytes }) catch |err| return analysisToolError(allocator, "zig_decl_summary", "parse_ast_declarations", err);
    defer summary.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const value = astDeclSummaryValue(arena.allocator(), source.file, summary, public_only) catch return error.OutOfMemory;
    return parserBackedResult(allocator, arena.allocator(), context, value, source.file, summary.parse);
}

/// Evidence-contract key of a heuristic `zig_decl_summary` result.
fn heuristicDeclContract(public_only: bool) []const u8 {
    return if (public_only) "zig_decl_summary/heuristic_public" else "zig_decl_summary/heuristic";
}

/// Records which engine ran and whether the result is limited to `pub` declarations.
fn putDeclSelectors(allocator: std.mem.Allocator, obj: *std.json.ObjectMap, engine: []const u8, public_only: bool) !void {
    try obj.put(allocator, "engine", .{ .string = engine });
    try obj.put(allocator, "public_only", .{ .bool = public_only });
}

/// Runs `zig_imports` mode=file: the parser-backed @import calls of one
/// file. Called by the static-analysis adapter's `zigImports`.
pub fn zigImportsFile(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const source = readSourceFromArgs(allocator, context, args) catch |err| return readSourceArgError(allocator, context, "zig_imports", args, err);
    defer source.deinit(allocator);
    var summary = source_summary_usecase.parserSummary(allocator, .{ .file = source.file, .contents = source.bytes }) catch |err| return analysisToolError(allocator, "zig_imports", "parse_ast_imports", err);
    defer summary.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const value = astImportsValue(arena.allocator(), source.file, summary) catch return error.OutOfMemory;
    return parserBackedResult(allocator, arena.allocator(), context, value, source.file, summary.parse);
}

/// Handles MCP `zig_allocations` requests by delegating to app logic and shaping owned results/errors.
pub fn zigAllocations(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const source = readSourceFromArgs(allocator, context, args) catch |err| return readSourceArgError(allocator, context, "zig_allocations", args, err);
    defer source.deinit(allocator);
    const output = source_summary_usecase.textSummary(allocator, .allocations, .{ .file = source.file, .contents = source.bytes }) catch return error.OutOfMemory;
    defer allocator.free(output);
    return staticTextResult(allocator, "zig_allocations", output);
}

/// Handles MCP `zig_error_sets` requests by delegating to app logic and shaping owned results/errors.
pub fn zigErrorSets(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const source = readSourceFromArgs(allocator, context, args) catch |err| return readSourceArgError(allocator, context, "zig_error_sets", args, err);
    defer source.deinit(allocator);
    const output = source_summary_usecase.textSummary(allocator, .error_sets, .{ .file = source.file, .contents = source.bytes }) catch return error.OutOfMemory;
    defer allocator.free(output);
    return staticTextResult(allocator, "zig_error_sets", output);
}

/// Handles MCP `zig_dead_decl_candidates` requests by delegating to app logic and shaping owned results/errors.
pub fn zigDeadDeclCandidates(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const source = readSourceFromArgs(allocator, context, args) catch |err| return readSourceArgError(allocator, context, "zig_dead_decl_candidates", args, err);
    defer source.deinit(allocator);
    const output = source_summary_usecase.textSummary(allocator, .dead_decl_candidates, .{ .file = source.file, .contents = source.bytes }) catch return error.OutOfMemory;
    defer allocator.free(output);
    return staticTextResult(allocator, "zig_dead_decl_candidates", output);
}

/// Runs `zig_test_discover` engine=ast: the parser-backed test declarations
/// of one file. Called by the static-analysis adapter's `zigTestDiscover`.
pub fn zigTestDiscoverAst(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const source = readSourceFromArgs(allocator, context, args) catch |err| return readSourceArgError(allocator, context, "zig_test_discover", args, err);
    defer source.deinit(allocator);
    var summary = source_summary_usecase.parserSummary(allocator, .{ .file = source.file, .contents = source.bytes }) catch |err| return analysisToolError(allocator, "zig_test_discover", "parse_ast_tests", err);
    defer summary.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const value = astTestsValue(arena.allocator(), source.file, summary) catch return error.OutOfMemory;
    return parserBackedResult(allocator, arena.allocator(), context, value, source.file, summary.parse);
}

/// Stamps parser/toolchain metadata onto a single-file parser result and
/// wraps it. On a parser/toolchain release mismatch the project toolchain
/// cross-checks `file` with `zig ast-check` (see toolchain_awareness.zig).
fn parserBackedResult(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    value: std.json.Value,
    file: []const u8,
    parse: zig_analysis.ParseMetadata,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    var mutable = value;
    switch (mutable) {
        .object => |*obj| toolchain_awareness.stamp(scratch, obj, toolchain_awareness.fromStatic(context), .{ .file = .{
            .path = file,
            .parser_ok = parse.status == .ok,
        } }) catch return error.OutOfMemory,
        else => {},
    }
    return mcp_result.structured(allocator, mutable);
}

/// Reads the `file` argument's source text through the workspace port. The path
/// is resolved under the workspace sandbox by the use case, so traversal outside
/// the workspace surfaces as PathOutsideWorkspace/EmptyPath. Returns MissingFile
/// when no `file` argument is present. The returned SourceRead owns its bytes on
/// `allocator` and must be deinit-ed by the caller.
pub fn readSourceFromArgs(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) ReadSourceError!source_summary_usecase.SourceRead {
    const file = argString(args, "file") orelse return error.MissingFile;
    return source_summary_usecase.readSource(allocator, context, .{ .file = file });
}

/// Serializes `static_text_value` data into the stable JSON object returned by adapter tests and tools.
pub fn staticTextValue(
    allocator: std.mem.Allocator,
    tool_name: []const u8,
    body: []const u8,
) !std.json.Value {
    return staticTextValueWithContract(allocator, tool_name, tool_name, body);
}

/// Text result for `tool_name` stamped with the `contract_key` evidence
/// contract (a tool id or a `<tool>/<variant>` key).
pub fn staticTextValueWithContract(
    allocator: std.mem.Allocator,
    tool_name: []const u8,
    contract_key: []const u8,
    body: []const u8,
) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = tool_name });
    try analysis_contract.putMetadata(allocator, &obj, contract_key);
    try obj.put(allocator, "text", .{ .string = body });
    return .{ .object = obj };
}

/// Serializes the heuristic `zig_decl_summary` JSON payload (engine=heuristic,
/// output_format=json), keeping only `pub` declarations when `public_only`.
pub fn declSummaryValue(
    allocator: std.mem.Allocator,
    file: []const u8,
    declarations: zig_analysis.DeclarationList,
    public_only: bool,
) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var decls = std.json.Array.init(allocator);
    for (declarations.items) |decl| {
        if (public_only and !decl.public) continue;
        var item = std.json.ObjectMap.empty;
        try item.put(allocator, "line", .{ .integer = @intCast(decl.line) });
        try item.put(allocator, "kind", try ownedString(allocator, decl.kind));
        try item.put(allocator, "public", .{ .bool = decl.public });
        try item.put(allocator, "text", try ownedString(allocator, decl.signature));
        try decls.append(.{ .object = item });
    }

    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zig_decl_summary" });
    try obj.put(allocator, "file", try ownedString(allocator, file));
    try analysis_contract.putMetadata(allocator, &obj, heuristicDeclContract(public_only));
    try putDeclSelectors(allocator, &obj, "heuristic", public_only);
    try obj.put(allocator, "declarations", .{ .array = decls });
    return .{ .object = obj };
}

/// Serializes the `zig_imports` mode=file payload (parser-backed @import calls).
pub fn astImportsValue(
    allocator: std.mem.Allocator,
    file: []const u8,
    summary: zig_analysis.SourceSummary,
) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var imports = std.json.Array.init(allocator);
    for (summary.imports) |import_item| {
        var item = std.json.ObjectMap.empty;
        try item.put(allocator, "file", try ownedString(allocator, import_item.file));
        try item.put(allocator, "line", .{ .integer = @intCast(import_item.line) });
        try item.put(allocator, "import", try ownedString(allocator, import_item.import));
        try item.put(allocator, "alias", if (import_item.alias) |alias| try ownedString(allocator, alias) else .null);
        try item.put(allocator, "declaration", try ownedString(allocator, import_item.declaration));
        try imports.append(.{ .object = item });
    }

    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zig_imports" });
    try obj.put(allocator, "mode", .{ .string = "file" });
    try obj.put(allocator, "file", try ownedString(allocator, file));
    try analysis_contract.putMetadata(allocator, &obj, "zig_imports/file");
    try putParseMetadata(allocator, &obj, summary.parse);
    try obj.put(allocator, "imports", .{ .array = imports });
    try obj.put(allocator, "skipped_files", .{ .array = std.json.Array.init(allocator) });
    try obj.put(allocator, "skipped_file_count", .{ .integer = 0 });
    return .{ .object = obj };
}

/// Serializes the parser-backed `zig_decl_summary` payload (engine=ast),
/// keeping only `pub` declarations when `public_only`.
pub fn astDeclSummaryValue(
    allocator: std.mem.Allocator,
    file: []const u8,
    summary: zig_analysis.SourceSummary,
    public_only: bool,
) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var declarations = std.json.Array.init(allocator);
    for (summary.declarations) |decl| {
        if (public_only and !decl.public) continue;
        var item = std.json.ObjectMap.empty;
        try item.put(allocator, "line", .{ .integer = @intCast(decl.line) });
        try item.put(allocator, "kind", try ownedString(allocator, decl.kind));
        try item.put(allocator, "name", if (decl.name) |name| try ownedString(allocator, name) else .null);
        try item.put(allocator, "public", .{ .bool = decl.public });
        try item.put(allocator, "comptime", .{ .bool = decl.is_comptime });
        try item.put(allocator, "depth", .{ .integer = @intCast(decl.depth) });
        try item.put(allocator, "signature", try ownedString(allocator, decl.signature));
        try declarations.append(.{ .object = item });
    }

    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zig_decl_summary" });
    try obj.put(allocator, "file", try ownedString(allocator, file));
    try analysis_contract.putMetadata(allocator, &obj, "zig_decl_summary");
    try putDeclSelectors(allocator, &obj, "ast", public_only);
    try putParseMetadata(allocator, &obj, summary.parse);
    try obj.put(allocator, "declarations", .{ .array = declarations });
    try obj.put(allocator, "skipped_files", .{ .array = std.json.Array.init(allocator) });
    try obj.put(allocator, "skipped_file_count", .{ .integer = 0 });
    return .{ .object = obj };
}

/// Serializes the `zig_test_discover` engine=ast payload (parser-backed test declarations).
pub fn astTestsValue(
    allocator: std.mem.Allocator,
    file: []const u8,
    summary: zig_analysis.SourceSummary,
) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var tests = std.json.Array.init(allocator);
    for (summary.tests) |test_item| {
        var item = std.json.ObjectMap.empty;
        try item.put(allocator, "file", try ownedString(allocator, test_item.file));
        try item.put(allocator, "line", .{ .integer = @intCast(test_item.line) });
        try item.put(allocator, "name", if (test_item.name) |name| try ownedString(allocator, name) else .null);
        try item.put(allocator, "declaration", try ownedString(allocator, test_item.declaration));
        try item.put(allocator, "command", try ownedString(allocator, test_item.command));
        try tests.append(.{ .object = item });
    }

    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zig_test_discover" });
    try obj.put(allocator, "engine", .{ .string = "ast" });
    try obj.put(allocator, "file", try ownedString(allocator, file));
    try analysis_contract.putMetadata(allocator, &obj, "zig_test_discover/ast");
    try putParseMetadata(allocator, &obj, summary.parse);
    try obj.put(allocator, "tests", .{ .array = tests });
    try obj.put(allocator, "skipped_files", .{ .array = std.json.Array.init(allocator) });
    try obj.put(allocator, "skipped_file_count", .{ .integer = 0 });
    return .{ .object = obj };
}

/// Stamps parser-fidelity fields onto a summary result so clients can tell
/// whether the declarations/imports/tests are trustworthy: `parse_status` plus
/// `partial_result`/`result_complete` flag when std.zig.Ast hit syntax errors
/// and the listing may be incomplete, and `parse_error_count` quantifies it.
fn putParseMetadata(
    allocator: std.mem.Allocator,
    obj: *std.json.ObjectMap,
    parse: zig_analysis.ParseMetadata,
) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    try obj.put(allocator, "parse_status", .{ .string = zig_analysis.parseStatusName(parse.status) });
    try obj.put(allocator, "partial_result", .{ .bool = parse.partial_result });
    try obj.put(allocator, "result_complete", .{ .bool = parse.result_complete });
    try obj.put(allocator, "parse_error_count", .{ .integer = parse.parse_error_count });
}

/// Reads a string argument when it is present with the expected type.
fn argString(args: ?std.json.Value, key: []const u8) ?[]const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const value = args orelse return null;
    if (value != .object) return null;
    const field = value.object.get(key) orelse return null;
    return switch (field) {
        .string => |text| text,
        else => null,
    };
}

/// Reads a boolean argument; false when absent or not a boolean.
fn argBool(args: ?std.json.Value, key: []const u8) bool {
    return mcp.tools.getBoolean(args, key) orelse false;
}

/// True when the caller requested the structured JSON payload via
/// `output_format=json`; folds the former `zig_decl_summary_json` twin in.
fn wantsJson(args: ?std.json.Value) bool {
    const fmt = argString(args, "output_format") orelse return false;
    return std.mem.eql(u8, fmt, "json");
}

/// Copies text into an allocator-owned JSON string value.
fn ownedString(allocator: std.mem.Allocator, value: []const u8) !std.json.Value {
    return .{ .string = try allocator.dupe(u8, value) };
}

/// Maps read source arg error failures to structured MCP errors.
pub fn readSourceArgError(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    tool_name: []const u8,
    args: ?std.json.Value,
    err: anyerror,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Preserve a single error-shaping path so callers receive consistent metadata.
    return switch (err) {
        error.InvalidArguments, error.MissingFile => mcp_errors.missingArgument(allocator, tool_name, "file", "workspace-relative Zig source path"),
        error.PathOutsideWorkspace, error.PathTooLong, error.EmptyPath, error.UnsafeWindowsPath => if (argString(args, "file")) |file|
            mcp_errors.workspacePath(allocator, tool_name, file, context.workspace.root, err)
        else
            mcp_errors.missingArgument(allocator, tool_name, "file", "workspace-relative Zig source path"),
        error.SkippedWorkspacePath => if (argString(args, "file")) |file|
            workspaceFileError(allocator, tool_name, file, err, "Skip generated/cache paths and pass a workspace source file path instead.")
        else
            mcp_errors.missingArgument(allocator, tool_name, "file", "workspace-relative Zig source path"),
        error.OutOfMemory => error.OutOfMemory,
        else => workspaceFileError(allocator, tool_name, argString(args, "file") orelse "<missing>", err, "Pass a readable workspace file or provide the content through a tool that explicitly supports inline content."),
    };
}

/// Maps analysis tool error failures to structured MCP errors.
pub fn analysisToolError(
    allocator: std.mem.Allocator,
    tool_name: []const u8,
    operation: []const u8,
    err: anyerror,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Preserve a single error-shaping path so callers receive consistent metadata.
    return mcp_errors.fromError(allocator, .{
        .tool = tool_name,
        .operation = operation,
        .phase = "static_analysis",
        .code = "analysis_failed",
        .category = "analysis",
        .resolution = "Retry with a smaller limit or inspect the workspace files for syntax that the heuristic analyzer cannot scan.",
    }, err);
}

/// Maps workspace file error failures to structured MCP errors.
fn workspaceFileError(
    allocator: std.mem.Allocator,
    tool_name: []const u8,
    file: []const u8,
    err: anyerror,
    resolution: []const u8,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Preserve a single error-shaping path so callers receive consistent metadata.
    return mcp_errors.fromError(allocator, .{
        .tool = tool_name,
        .operation = "read_workspace_file",
        .phase = "workspace_read",
        .code = "read_failed",
        .category = "filesystem",
        .resolution = resolution,
        .details = &.{.{ .key = "file", .value = .{ .string = file } }},
    }, err);
}

/// Returns the MCP tool result for static text.
fn staticTextResult(
    allocator: std.mem.Allocator,
    tool_name: []const u8,
    body: []const u8,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    return mcp_result.structured(allocator, staticTextValue(arena.allocator(), tool_name, body) catch return error.OutOfMemory);
}

const fakes = @import("../../../testing/fakes/root.zig");

test "static source summary adapters read workspace source and return structured outputs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    const source =
        \\const std = @import("std");
        \\pub const Thing = struct {
        \\    pub fn make(allocator: std.mem.Allocator) ![]u8 {
        \\        return try allocator.alloc(u8, 1);
        \\    }
        \\};
        \\pub const Failure = error{Bad};
        \\fn privateThing() void {}
        \\test "Thing.make" {}
        \\
    ;
    const args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"file\":\"src/main.zig\"}", .{});
    const context = staticSummaryContext(workspace.port(), scanner.port());

    inline for (.{
        "zig_decl_summary engine=heuristic",
        "zig_decl_summary engine=heuristic output_format=json",
        "zig_imports mode=file",
        "zig_decl_summary",
        "zig_allocations",
        "zig_error_sets",
        "zig_decl_summary engine=heuristic public_only=true",
        "zig_dead_decl_candidates",
        "zig_test_discover engine=ast",
        "zig_decl_summary public_only=true",
    }) |_| {
        try workspace.expectRead(.{ .path = "src/main.zig", .max_bytes = source_summary_usecase.default_source_read_limit, .provenance = source_summary_usecase.provenance }, source);
    }

    const heuristic_args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"file\":\"src/main.zig\",\"engine\":\"heuristic\"}", .{});
    const decl_text = try zigDeclSummary(allocator, context, heuristic_args.value);
    try expectStructuredKind(decl_text, "zig_decl_summary");
    try std.testing.expect(std.mem.indexOf(u8, decl_text.structuredContent.?.object.get("text").?.string, "Thing") != null);
    try std.testing.expectEqualStrings("heuristic", decl_text.structuredContent.?.object.get("engine").?.string);
    try std.testing.expectEqualStrings("heuristic_declaration_scan", decl_text.structuredContent.?.object.get("analysis_kind").?.string);

    const decl_json_args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"file\":\"src/main.zig\",\"engine\":\"heuristic\",\"output_format\":\"json\"}", .{});
    const decl_json = try zigDeclSummary(allocator, context, decl_json_args.value);
    try std.testing.expectEqualStrings("src/main.zig", decl_json.structuredContent.?.object.get("file").?.string);
    try std.testing.expect(decl_json.structuredContent.?.object.get("declarations").?.array.items.len > 0);
    try expectStructuredKind(decl_json, "zig_decl_summary");

    const imports = try zigImportsFile(allocator, context, args.value);
    try expectStructuredKind(imports, "zig_imports");
    try std.testing.expectEqualStrings("parser_backed", imports.structuredContent.?.object.get("capability_tier").?.string);
    try std.testing.expect(imports.structuredContent.?.object.get("imports").?.array.items.len > 0);

    const ast_decls = try zigDeclSummary(allocator, context, args.value);
    try expectStructuredKind(ast_decls, "zig_decl_summary");
    try std.testing.expectEqualStrings("ast", ast_decls.structuredContent.?.object.get("engine").?.string);
    try std.testing.expectEqualStrings("parser_backed", ast_decls.structuredContent.?.object.get("capability_tier").?.string);
    const all_ast_decls = ast_decls.structuredContent.?.object.get("declarations").?.array.items.len;
    try std.testing.expect(all_ast_decls > 0);

    const allocations = try zigAllocations(allocator, context, args.value);
    try expectStructuredKind(allocations, "zig_allocations");
    try std.testing.expect(std.mem.indexOf(u8, allocations.structuredContent.?.object.get("text").?.string, "alloc") != null);

    const errors = try zigErrorSets(allocator, context, args.value);
    try expectStructuredKind(errors, "zig_error_sets");
    try std.testing.expect(std.mem.indexOf(u8, errors.structuredContent.?.object.get("text").?.string, "Failure") != null);

    const public_text_args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"file\":\"src/main.zig\",\"engine\":\"heuristic\",\"public_only\":true}", .{});
    const public_api = try zigDeclSummary(allocator, context, public_text_args.value);
    try expectStructuredKind(public_api, "zig_decl_summary");
    try std.testing.expect(std.mem.indexOf(u8, public_api.structuredContent.?.object.get("text").?.string, "pub const Thing") != null);
    try std.testing.expectEqualStrings("heuristic_public_decl_scan", public_api.structuredContent.?.object.get("analysis_kind").?.string);

    const dead_decls = try zigDeadDeclCandidates(allocator, context, args.value);
    try expectStructuredKind(dead_decls, "zig_dead_decl_candidates");
    try std.testing.expect(std.mem.indexOf(u8, dead_decls.structuredContent.?.object.get("text").?.string, "privateThing") != null);

    const tests = try zigTestDiscoverAst(allocator, context, args.value);
    try expectStructuredKind(tests, "zig_test_discover");
    try std.testing.expectEqualStrings("ast", tests.structuredContent.?.object.get("engine").?.string);
    try std.testing.expect(tests.structuredContent.?.object.get("tests").?.array.items.len > 0);

    // public_only keeps the pub declarations and drops `privateThing`.
    const public_ast_args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"file\":\"src/main.zig\",\"public_only\":true}", .{});
    const public_ast = try zigDeclSummary(allocator, context, public_ast_args.value);
    const public_decls = public_ast.structuredContent.?.object.get("declarations").?.array.items;
    try std.testing.expect(public_decls.len > 0 and public_decls.len < all_ast_decls);
    for (public_decls) |decl| try std.testing.expect(decl.object.get("public").?.bool);
    try std.testing.expect(public_ast.structuredContent.?.object.get("public_only").?.bool);

    const bad_engine_args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"file\":\"src/main.zig\",\"engine\":\"clang\"}", .{});
    const bad_engine = try zigDeclSummary(allocator, context, bad_engine_args.value);
    try std.testing.expect(bad_engine.is_error);

    try workspace.verify();
    try scanner.verify();
}

test "parser-backed summaries report a toolchain mismatch and the project toolchain verdict" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    var runner = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer runner.deinit();
    var version: fakes.FakeToolchainVersion = .{ .parser_version = "0.17.1", .version = "0.16.0" };
    // Valid for Zig 0.16 (array repetition), rejected by a Zig 0.17 parser.
    const source = "pub const zeros = [_]u8{0} ** 4;\n";
    try workspace.expectRead(.{ .path = "src/legacy.zig", .max_bytes = source_summary_usecase.default_source_read_limit, .provenance = source_summary_usecase.provenance }, source);
    try workspace.expectRead(.{ .path = "build.zig.zon", .max_bytes = 256 * 1024, .provenance = "static_analysis.toolchain_minimum" }, ".{ .minimum_zig_version = \"0.16.0\" }\n");
    try workspace.expectResolve(.{ .path = "src/legacy.zig", .provenance = "static_analysis.syntax_crosscheck" }, "/repo/src/legacy.zig");
    try runner.expectRun(.{
        .argv = &.{ "zig", "ast-check", "/repo/src/legacy.zig" },
        .cwd = "/repo",
        .timeout_ms = toolchain_awareness.crosscheck_timeout_ms,
        .max_stdout_bytes = 16 * 1024,
        .max_stderr_bytes = 16 * 1024,
        .provenance = "static_analysis.syntax_crosscheck",
    }, .{});
    var context = staticSummaryContext(workspace.port(), scanner.port());
    context.command_runner = runner.port();
    context.toolchain_version = version.port();
    const args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"file\":\"src/legacy.zig\"}", .{});

    const result = try zigDeclSummary(allocator, context, args.value);
    const obj = result.structuredContent.?.object;
    try std.testing.expect(obj.get("toolchain_mismatch").?.bool);
    try std.testing.expectEqualStrings("medium", obj.get("confidence").?.string);
    const toolchain = obj.get("toolchain").?.object;
    try std.testing.expectEqualStrings("0.17.1", toolchain.get("parser_zig_version").?.string);
    try std.testing.expectEqualStrings("0.16.0", toolchain.get("project_zig_version").?.string);
    try std.testing.expect(!toolchain.get("match").?.bool);
    const crosscheck = obj.get("syntax_crosscheck").?.object;
    try std.testing.expect(crosscheck.get("ok").?.bool);
    try std.testing.expectEqualStrings("parser_rejects_toolchain_accepts", crosscheck.get("agreement").?.string);
    // Whatever this binary's parser makes of `**`, the verdict is explicit.
    try std.testing.expectEqualStrings(obj.get("parse_status").?.string, crosscheck.get("parser_status").?.string);
    try workspace.verify();
    try runner.verify();
}

test "static source summary argument errors cover missing skipped workspace and analysis failures" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    const context = staticSummaryContext(workspace.port(), scanner.port());

    const no_args = try readSourceArgError(allocator, context, "zig_decl_summary", null, error.MissingFile);
    try std.testing.expect(no_args.is_error);

    const empty_obj = try std.json.parseFromSlice(std.json.Value, allocator, "{}", .{});
    const outside_without_file = try readSourceArgError(allocator, context, "zig_decl_summary", empty_obj.value, error.PathOutsideWorkspace);
    try std.testing.expect(outside_without_file.is_error);

    const outside_args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"file\":\"../escape.zig\"}", .{});
    const outside = try readSourceArgError(allocator, context, "zig_decl_summary", outside_args.value, error.PathOutsideWorkspace);
    try std.testing.expect(outside.is_error);

    const skipped_args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"file\":\"zig-cache/generated.zig\"}", .{});
    const skipped = try readSourceArgError(allocator, context, "zig_decl_summary", skipped_args.value, error.SkippedWorkspacePath);
    try std.testing.expect(skipped.is_error);

    const skipped_missing = try readSourceArgError(allocator, context, "zig_decl_summary", empty_obj.value, error.SkippedWorkspacePath);
    try std.testing.expect(skipped_missing.is_error);

    const read_failed = try readSourceArgError(allocator, context, "zig_decl_summary", outside_args.value, error.FileNotFound);
    try std.testing.expect(read_failed.is_error);

    const malformed = try std.json.parseFromSlice(std.json.Value, allocator, "{\"file\":123}", .{});
    try std.testing.expect(argString(malformed.value, "file") == null);
    try std.testing.expect(argString(.{ .string = "not-object" }, "file") == null);
    try std.testing.expect(argString(null, "file") == null);

    const analysis_error = try analysisToolError(allocator, "zig_imports", "parse_ast_imports", error.InvalidRequest);
    try std.testing.expect(analysis_error.is_error);
}

test "static source summary value builders clean up partial allocations" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseStaticSummaryValueBuilders, .{});
    try exerciseAstValueBuilderFixedBufferFailures();
}

/// Exercises static summary value builders coverage with test fixture storage.
fn exerciseStaticSummaryValueBuilders(backing_allocator: std.mem.Allocator) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(backing_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    _ = try staticTextValue(allocator, "zig_decl_summary", "pub const Thing = struct {};");

    var decls = [_]zig_analysis.Declaration{
        .{ .line = 1, .kind = "const", .name = "Thing", .public = true, .signature = "pub const Thing = struct {};" },
    };
    _ = try declSummaryValue(allocator, "src/main.zig", .{ .items = decls[0..] }, false);
    _ = try declSummaryValue(allocator, "src/main.zig", .{ .items = decls[0..] }, true);

    var imports = [_]zig_analysis.Import{
        .{ .file = "src/main.zig", .line = 1, .import = "std", .alias = "std", .declaration = "const std = @import(\"std\");" },
    };
    var ast_decls = [_]zig_analysis.Declaration{
        .{ .line = 2, .kind = "fn", .name = "main", .public = true, .is_comptime = false, .depth = 0, .signature = "pub fn main() void {}" },
    };
    var tests = [_]zig_analysis.TestDecl{
        .{ .file = "src/main.zig", .line = 3, .name = "unit", .declaration = "test \"unit\" {}", .command = "zig test src/main.zig --test-filter unit" },
    };
    const summary = zig_analysis.SourceSummary{
        .parse = .{ .status = .syntax_errors, .partial_result = true, .result_complete = false, .parse_error_count = 1 },
        .declarations = ast_decls[0..],
        .imports = imports[0..],
        .tests = tests[0..],
    };
    _ = try astImportsValue(allocator, "src/main.zig", summary);
    _ = try astDeclSummaryValue(allocator, "src/main.zig", summary, false);
    _ = try astTestsValue(allocator, "src/main.zig", summary);
}

/// Exercises ast value builder fixed buffer failures coverage with test fixture storage.
fn exerciseAstValueBuilderFixedBufferFailures() !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var imports = [_]zig_analysis.Import{
        .{ .file = "src/main.zig", .line = 1, .import = "std", .alias = "std", .declaration = "const std = @import(\"std\");" },
    };
    var ast_decls = [_]zig_analysis.Declaration{
        .{ .line = 2, .kind = "fn", .name = "main", .public = true, .is_comptime = false, .depth = 0, .signature = "pub fn main() void {}" },
    };
    var tests = [_]zig_analysis.TestDecl{
        .{ .file = "src/main.zig", .line = 3, .name = "unit", .declaration = "test \"unit\" {}", .command = "zig test src/main.zig --test-filter unit" },
    };
    const summary = zig_analysis.SourceSummary{
        .parse = .{ .status = .syntax_errors, .partial_result = true, .result_complete = false, .parse_error_count = 1 },
        .declarations = ast_decls[0..],
        .imports = imports[0..],
        .tests = tests[0..],
    };

    var storage: [4096]u8 = undefined;
    for (0..storage.len) |cap| {
        var fba = std.heap.FixedBufferAllocator.init(storage[0..cap]);
        _ = astDeclSummaryValue(fba.allocator(), "src/main.zig", summary, true) catch |err| switch (err) {
            error.OutOfMemory => continue,
        };
    }
    for (0..storage.len) |cap| {
        var fba = std.heap.FixedBufferAllocator.init(storage[0..cap]);
        _ = astTestsValue(fba.allocator(), "src/main.zig", summary) catch |err| switch (err) {
            error.OutOfMemory => continue,
        };
    }
}

/// Creates static summary context from the ports required by the adapter.
fn staticSummaryContext(workspace_store: ports.WorkspaceStore, workspace_scanner: ports.WorkspaceScanner) app_context.StaticAnalysisContext {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return .{
        .workspace = .{
            .root = "/repo",
            .cache_root = "/repo/.zigars-cache",
            .transport = "stdio",
        },
        .workspace_store = workspace_store,
        .workspace_scanner = workspace_scanner,
    };
}

/// Asserts structured kind in adapter tests.
fn expectStructuredKind(result: mcp.tools.ToolResult, expected: []const u8) !void {
    try std.testing.expect(result.structuredContent != null);
    try std.testing.expectEqualStrings(expected, result.structuredContent.?.object.get("kind").?.string);
}
