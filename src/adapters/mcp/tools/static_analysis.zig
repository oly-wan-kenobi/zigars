//! Static-analysis MCP adapters that parse args, invoke app use cases, and
//! project graph/lint/semantic evidence into protocol-stable JSON.
const std = @import("std");
const mcp = @import("mcp");

const app_context = @import("../../../app/context.zig");
const ports = @import("../../../app/ports.zig");
const backend_contracts = @import("../../../domain/zig/backend_contracts.zig");
const migration_catalog = @import("../../../domain/zig/migration_catalog.zig");
const agent_ergonomics = @import("../../../app/usecases/static_analysis/agent_ergonomics.zig");
const developer_pain = @import("../../../app/usecases/static_analysis/developer_pain.zig");
const lint_intelligence = @import("../../../app/usecases/static_analysis/lint_intelligence.zig");
const project_values = @import("../../../app/usecases/static_analysis/project_values.zig");
const compiler_build_graph = @import("../../../app/usecases/static_analysis/compiler_build_graph.zig");
const semantic_index = @import("../../../app/usecases/static_analysis/semantic_index.zig");
const workspace_scans = @import("../../../app/usecases/static_analysis/workspace_scans.zig");
const static_source_summary = @import("static_source_summary.zig");
const mcp_errors = @import("../errors.zig");
const mcp_result = @import("../result.zig");

// Adapter support helpers extracted to static_analysis_support.zig.
const sa_support = @import("static_analysis_support.zig");
const Contract = sa_support.Contract;
const argBool = sa_support.argBool;
const argHas = sa_support.argHas;
const argInt = sa_support.argInt;
const argInteger = sa_support.argInteger;
const argString = sa_support.argString;
const contractFor = sa_support.contractFor;
const crossCheckValue = sa_support.crossCheckValue;
const putMetadata = sa_support.putMetadata;
const semanticErrorCategory = sa_support.semanticErrorCategory;
const semanticErrorCode = sa_support.semanticErrorCode;
const semanticErrorResolution = sa_support.semanticErrorResolution;
const semanticErrorRetryable = sa_support.semanticErrorRetryable;
const signatureInteger = sa_support.signatureInteger;
const splitArgs = sa_support.splitArgs;
const stringArrayValue = sa_support.stringArrayValue;
const timeoutMs = sa_support.timeoutMs;
const validateFindingsArgument = sa_support.validateFindingsArgument;
const wantsJson = sa_support.wantsJson;

// Result projection and error shaping extracted to static_analysis_results.zig.
const sa_results = @import("static_analysis_results.zig");
const lintFormat = sa_results.lintFormat;
const invalidLintFormat = sa_results.invalidLintFormat;
const semanticIndexResult = sa_results.semanticIndexResult;
const staticValueResult = sa_results.staticValueResult;
const variantValueResult = sa_results.variantValueResult;
const selectorValueResult = sa_results.selectorValueResult;
const invalidSelector = sa_results.invalidSelector;
const stampParserToolchain = sa_results.stampParserToolchain;
const staticStructuredValue = sa_results.staticStructuredValue;
const stampStaticMetadata = sa_results.stampStaticMetadata;
const importGraphJsonValue = sa_results.importGraphJsonValue;
const staticToolError = sa_results.staticToolError;
const staticPathError = sa_results.staticPathError;
const staticErrorCode = sa_results.staticErrorCode;
const staticErrorCategory = sa_results.staticErrorCategory;
const staticErrorRetryable = sa_results.staticErrorRetryable;
const staticErrorResolution = sa_results.staticErrorResolution;
const sourceRefsResult = sa_results.sourceRefsResult;
const exportIndexResult = sa_results.exportIndexResult;
const structuredSemanticValue = sa_results.structuredSemanticValue;
const structuredParserSemanticValue = sa_results.structuredParserSemanticValue;
const structuredLintValue = sa_results.structuredLintValue;
const structuredZwanzigValue = sa_results.structuredZwanzigValue;
const structuredGraphValue = sa_results.structuredGraphValue;
const zlintDiagnosticsResult = sa_results.zlintDiagnosticsResult;
const zwanzigLintResult = sa_results.zwanzigLintResult;
const semanticToolError = sa_results.semanticToolError;
const lintToolError = sa_results.lintToolError;
const lintBackendArgsError = sa_results.lintBackendArgsError;
const splitToolArgsError = sa_results.splitToolArgsError;
const lintErrorCode = sa_results.lintErrorCode;
const lintErrorCategory = sa_results.lintErrorCategory;
const lintErrorRetryable = sa_results.lintErrorRetryable;
const lintErrorResolution = sa_results.lintErrorResolution;
const exportError = sa_results.exportError;

/// Handles MCP `zig_imports` requests. mode=graph scans the workspace import
/// graph (text, or JSON with output_format=json); mode=file returns one
/// file's parser-backed @import calls; mode=resolve classifies one import
/// name. An omitted mode follows the arguments: `import` selects resolve,
/// `file` selects file, otherwise graph.
pub fn zigImports(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    const mode = argString(args, "mode") orelse importsModeFor(args);
    if (std.mem.eql(u8, mode, "graph")) return importGraphResult(allocator, context, args);
    if (std.mem.eql(u8, mode, "file")) return static_source_summary.zigImportsFile(allocator, context, args);
    if (std.mem.eql(u8, mode, "resolve")) return importResolveResult(allocator, context, args);
    return invalidSelector(allocator, "zig_imports", "mode", "one of graph, file, resolve", mode, "Set mode to graph (workspace import graph), file (one file's @import calls), or resolve (classify one import name), or omit it.");
}

/// The `zig_imports` mode an omitted `mode` implies from the other arguments.
fn importsModeFor(args: ?std.json.Value) []const u8 {
    if (argHas(args, "import")) return "resolve";
    if (argHas(args, "file")) return "file";
    return "graph";
}

/// `zig_imports` mode=graph: heuristic workspace import graph.
fn importGraphResult(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var graph = workspace_scans.importGraph(allocator, context, .{ .limit = argInt(args, "limit") orelse workspace_scans.default_scan_limit }) catch |err| return staticToolError(allocator, "zig_imports", "scan_import_graph", "scan_workspace", err);
    defer graph.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var value = if (wantsJson(args)) try importGraphJsonValue(scratch, graph) else blk: {
        const output = workspace_scans.importGraphText(scratch, graph) catch return error.OutOfMemory;
        var obj = std.json.ObjectMap.empty;
        try obj.put(scratch, "text", .{ .string = output });
        break :blk std.json.Value{ .object = obj };
    };
    try value.object.put(scratch, "mode", .{ .string = "graph" });
    try graph.putCoverage(scratch, &value.object);
    return staticStructuredValue(allocator, scratch, "zig_imports", value);
}

/// `zig_imports` mode=resolve: classifies one `@import` name. The use case's
/// classification (`kind`: stdlib, workspace_file, ...) moves to
/// `import_kind` so `kind` names the tool like every other result.
fn importResolveResult(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    const import_name = argString(args, "import") orelse return mcp_errors.missingArgument(allocator, "zig_imports", "import", "Zig import name to resolve (mode=resolve)");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const graph = project_values.buildWorkspaceValue(scratch, context) catch |err| return staticToolError(allocator, "zig_imports", "build_workspace_graph", "workspace_read", err);
    var value = project_values.importResolveValue(scratch, context, graph, import_name, argString(args, "from")) catch return error.OutOfMemory;
    if (value.object.fetchOrderedRemove("kind")) |classification| try value.object.put(scratch, "import_kind", classification.value);
    try value.object.put(scratch, "kind", .{ .string = "zig_imports" });
    try value.object.put(scratch, "mode", .{ .string = "resolve" });
    return staticStructuredValue(allocator, scratch, "zig_imports/resolve", value);
}

/// Handles MCP `zig_import_cycles` requests by post-processing the import graph into SCCs.
pub fn zigImportCycles(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return staticValueResult(allocator, context, "zig_import_cycles", agent_ergonomics.importCyclesValue(allocator, context, .{
        .limit = argInt(args, "limit") orelse agent_ergonomics.default_limit,
    }));
}

/// Handles MCP `zig_build_graph` requests: the compiler-resolved build
/// configuration on Zig 0.17+ (runs build.zig), else the heuristic scan.
pub fn zigBuildGraph(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    return buildGraphToolResult(allocator, context, args, "zig_build_graph", compiler_build_graph.graphValue);
}

/// Handles MCP `zig_build_targets` requests: compiler-resolved steps,
/// artifacts, and tests on Zig 0.17+ (runs build.zig), else the heuristic scan.
pub fn zigBuildTargets(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    return buildGraphToolResult(allocator, context, args, "zig_build_targets", compiler_build_graph.targetsValue);
}

/// Handles MCP `zig_build_options` requests: the `-D` options the configure
/// run registered on Zig 0.17+ (runs build.zig), else the heuristic scan.
pub fn zigBuildOptions(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    return buildGraphToolResult(allocator, context, args, "zig_build_options", compiler_build_graph.optionsValue);
}

/// Value builder shared by the three build-graph tools.
const BuildGraphBuilder = fn (std.mem.Allocator, app_context.StaticAnalysisContext, compiler_build_graph.Request) compiler_build_graph.Error!std.json.Value;

/// Parses `source`/`timeout_ms`, builds the value in a call arena, and stamps
/// the evidence contract that matches the result's `evidence_source`.
fn buildGraphToolResult(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
    comptime tool_name: []const u8,
    comptime builder: BuildGraphBuilder,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    const source: compiler_build_graph.Source = if (argString(args, "source")) |raw|
        compiler_build_graph.Source.parse(raw) orelse return mcp_errors.invalidArgument(
            allocator,
            tool_name,
            "source",
            "one of auto, heuristic",
            raw,
            "Pass source \"auto\" (compiler-backed on Zig 0.17+, which runs build.zig) or \"heuristic\" (build.zig text scan only), or omit it.",
        )
    else
        .auto;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var value = builder(scratch, context, .{ .source = source, .timeout_ms = timeoutMs(context, args) }) catch |err| return staticToolError(allocator, tool_name, "run_static_analysis", "static_analysis", err);
    switch (value) {
        .object => |*obj| {
            if (obj.get("kind") == null) try obj.put(scratch, "kind", .{ .string = tool_name });
            try sa_support.putBuildGraphMetadata(scratch, obj, tool_name);
        },
        else => {},
    }
    return mcp_result.structured(allocator, value);
}

/// Handles MCP `zig_file_owner` requests by delegating to app logic and shaping owned results/errors.
pub fn zigFileOwner(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const file = argString(args, "file") orelse return mcp_errors.missingArgument(allocator, "zig_file_owner", "file", "workspace-relative Zig file path");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const value = project_values.fileOwnerForPathValue(scratch, context, file) catch |err| return staticPathError(allocator, context, "zig_file_owner", file, err);
    return staticStructuredValue(allocator, scratch, "zig_file_owner", value);
}

/// Handles MCP `zig_test_discover` requests. engine=heuristic returns the
/// workspace test map; engine=ast returns one file's parser-backed test
/// declarations. An omitted engine follows the arguments: `file` selects
/// ast, otherwise heuristic.
pub fn zigTestDiscover(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    const engine = argString(args, "engine") orelse (if (argHas(args, "file")) "ast" else "heuristic");
    if (std.mem.eql(u8, engine, "heuristic")) return selectorValueResult(allocator, context, "zig_test_discover", "engine", "heuristic", "zig_test_discover", project_values.testMapValue(allocator, context, argInt(args, "limit") orelse 500));
    if (std.mem.eql(u8, engine, "ast")) return static_source_summary.zigTestDiscoverAst(allocator, context, args);
    return invalidSelector(allocator, "zig_test_discover", "engine", "one of heuristic, ast", engine, "Set engine to heuristic (workspace test map) or ast (one file, needs file), or omit it.");
}

/// Handles MCP `zig_test_name_resolve` requests by resolving filters to actual test declarations.
pub fn zigTestNameResolve(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return staticValueResult(allocator, context, "zig_test_name_resolve", agent_ergonomics.testNameResolveValue(allocator, context, .{
        .filters = argString(args, "filters") orelse argString(args, "filter"),
        .limit = argInt(args, "limit") orelse 500,
    }));
}

/// Handles MCP `zig_test_fixture_inventory` requests.
pub fn zigTestFixtureInventory(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return staticValueResult(allocator, context, "zig_test_fixture_inventory", agent_ergonomics.testFixtureInventoryValue(allocator, context, .{
        .path = argString(args, "path"),
        .limit = argInt(args, "limit") orelse agent_ergonomics.default_limit,
    }));
}

/// Handles MCP `zig_safety_site_catalog` requests.
pub fn zigSafetySiteCatalog(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return staticValueResult(allocator, context, "zig_safety_site_catalog", agent_ergonomics.safetySiteCatalogValue(allocator, context, .{
        .path = argString(args, "path"),
        .limit = argInt(args, "limit") orelse agent_ergonomics.default_limit,
    }));
}

/// Runs `zig_test_select` mode=symbol: ranks likely tests for one symbol.
/// Called by the project-intelligence adapter's `zigTestSelect`.
pub fn zigTestSelectSymbol(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const symbol = argString(args, "symbol") orelse return mcp_errors.missingArgument(allocator, "zig_test_select", "symbol", "symbol name (mode=symbol)");
    return variantValueResult(allocator, context, "zig_test_select", "mode", "symbol", agent_ergonomics.testForSymbolValue(allocator, context, .{
        .symbol = symbol,
        .limit = argInt(args, "limit") orelse agent_ergonomics.default_limit,
    }));
}

/// Handles MCP `zig_module_surface` requests.
pub fn zigModuleSurface(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return staticValueResult(allocator, context, "zig_module_surface", agent_ergonomics.moduleSurfaceValue(allocator, context, .{
        .path = argString(args, "path"),
        .limit = argInt(args, "limit") orelse agent_ergonomics.default_limit,
    }));
}

/// Handles MCP `zig_symbol_dossier` requests.
pub fn zigSymbolDossier(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const symbol = argString(args, "symbol") orelse return mcp_errors.missingArgument(allocator, "zig_symbol_dossier", "symbol", "symbol name");
    return staticValueResult(allocator, context, "zig_symbol_dossier", agent_ergonomics.symbolDossierValue(allocator, context, .{
        .symbol = symbol,
        .limit = argInt(args, "limit") orelse agent_ergonomics.default_limit,
    }));
}

/// Runs `zigars_impact` mode=risk: static risk ranking of the change.
/// Called by the project-intelligence adapter's `zigarsImpact`.
pub fn zigarsImpactRisk(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return variantValueResult(allocator, context, "zigars_impact", "mode", "risk", agent_ergonomics.changeRiskAuditValue(allocator, context, .{
        .files = argString(args, "files"),
        .symbols = argString(args, "symbols"),
        .diff = argString(args, "diff"),
        .limit = argInt(args, "limit") orelse agent_ergonomics.default_limit,
    }));
}

/// Handles MCP `zig_insertion_sites` requests.
pub fn zigInsertionSites(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const topic = argString(args, "topic") orelse argString(args, "query") orelse return mcp_errors.missingArgument(allocator, "zig_insertion_sites", "topic", "topic or feature name");
    return staticValueResult(allocator, context, "zig_insertion_sites", agent_ergonomics.insertionSitesValue(allocator, context, .{
        .topic = topic,
        .path = argString(args, "path"),
        .limit = argInt(args, "limit") orelse 20,
    }));
}

/// Handles MCP `zig_io_migration_scan` requests.
pub fn zigIoMigrationScan(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const migration: ?migration_catalog.Migration = if (argString(args, "migration")) |raw|
        migration_catalog.Migration.parse(raw) orelse return mcp_errors.invalidArgument(
            allocator,
            "zig_io_migration_scan",
            "migration",
            "one of 0.15-0.16, 0.16-0.17",
            raw,
            "Pass migration \"0.15-0.16\" (std.io to std.Io) or \"0.16-0.17\" (Zig 0.17 language, std, and build changes), or omit it to use the migration that ends at the project's Zig release.",
        )
    else
        null;
    return staticValueResult(allocator, context, "zig_io_migration_scan", developer_pain.ioMigrationScanValue(allocator, context, .{
        .path = argString(args, "path"),
        .limit = argInt(args, "limit") orelse developer_pain.default_limit,
        .migration = migration,
    }));
}

/// Handles MCP `zig_leak_triage` requests.
pub fn zigLeakTriage(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return staticValueResult(allocator, context, "zig_leak_triage", developer_pain.leakTriageValue(allocator, context, .{
        .text = argString(args, "text"),
        .path = argString(args, "path"),
        .limit = argInt(args, "limit") orelse developer_pain.default_limit,
    }));
}

/// Handles MCP `zig_comptime_diagnose` requests.
pub fn zigComptimeDiagnose(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return staticValueResult(allocator, context, "zig_comptime_diagnose", developer_pain.comptimeDiagnoseValue(allocator, context, .{
        .text = argString(args, "text"),
        .path = argString(args, "path"),
        .diagnostic = argString(args, "diagnostic"),
        .limit = argInt(args, "limit") orelse developer_pain.default_limit,
    }));
}

/// Handles MCP `zig_memory_layout` requests.
pub fn zigMemoryLayout(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return staticValueResult(allocator, context, "zig_memory_layout", developer_pain.memoryLayoutValue(allocator, context, .{
        .path = argString(args, "path"),
        .limit = argInt(args, "limit") orelse developer_pain.default_limit,
        .measure = argBool(args, "measure", false),
        .targets = argString(args, "targets"),
        .allow_project_comptime = argBool(args, "allow_project_comptime", false),
        .timeout_ms = timeoutMs(context, args),
    }));
}

/// Handles MCP `zig_unsafe_operations_audit` requests.
pub fn zigUnsafeOperationsAudit(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return staticValueResult(allocator, context, "zig_unsafe_operations_audit", developer_pain.unsafeOperationsAuditValue(allocator, context, .{
        .path = argString(args, "path"),
        .limit = argInt(args, "limit") orelse developer_pain.default_limit,
    }));
}

/// Handles MCP `zig_abi_layout_diff` requests.
pub fn zigAbiLayoutDiff(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return staticValueResult(allocator, context, "zig_abi_layout_diff", developer_pain.abiLayoutDiffValue(allocator, context, .{
        .path = argString(args, "path"),
        .limit = argInt(args, "limit") orelse developer_pain.default_limit,
        .measure = argBool(args, "measure", false),
        .targets = argString(args, "targets"),
        .allow_project_comptime = argBool(args, "allow_project_comptime", false),
        .timeout_ms = timeoutMs(context, args),
    }));
}

/// Handles MCP `zig_changed_files_plan` requests by delegating to app logic and shaping owned results/errors.
pub fn zigChangedFilesPlan(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    return staticValueResult(allocator, context, "zig_changed_files_plan", project_values.changedFilesPlanValue(allocator, context, timeoutMs(context, args)));
}

/// Handles MCP `zig_dependency_inspect` requests by delegating to app logic and shaping owned results/errors.
pub fn zigDependencyInspect(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    _: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const value = project_values.dependencyInspectionFromWorkspaceValue(scratch, context) catch |err| return staticToolError(allocator, "zig_dependency_inspect", "inspect_dependencies", "static_analysis", err);
    return staticStructuredValue(allocator, scratch, "zig_dependency_inspect", value);
}

/// Handles MCP `zig_target_matrix_plan` requests by delegating to app logic and shaping owned results/errors.
pub fn zigTargetMatrixPlan(
    allocator: std.mem.Allocator,
    _: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const value = project_values.targetMatrixPlanValue(scratch, argString(args, "targets") orelse "native x86_64-linux-gnu x86_64-macos-none aarch64-macos-none x86_64-windows-gnu wasm32-freestanding", argString(args, "steps") orelse "build test") catch return error.OutOfMemory;
    return staticStructuredValue(allocator, scratch, "zig_target_matrix_plan", value);
}

/// Handles MCP `zig_test_failure_triage` requests by delegating to app logic and shaping owned results/errors.
pub fn zigTestFailureTriage(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const request: project_values.TestFailureTriageRequest = .{
        .text = argString(args, "text"),
        .file = argString(args, "file"),
        .filter = argString(args, "filter"),
        .args = argString(args, "args") orelse "",
        .timeout_ms = timeoutMs(context, args),
    };
    const rejection = project_values.testFailureTriageArgsRejection(scratch, request) catch |err| switch (err) {
        error.InvalidArguments => return splitToolArgsError(allocator, "zig_test_failure_triage", "args", request.args, err),
        error.OutOfMemory => return error.OutOfMemory,
        else => return staticToolError(allocator, "zig_test_failure_triage", "run_tests", "static_analysis", err),
    };
    if (rejection) |found| return mcp_errors.zigArgumentRejected(allocator, "zig_test_failure_triage", found);
    const value = project_values.testFailureTriageFromWorkspaceValue(scratch, context, request) catch |err| switch (err) {
        error.InvalidArguments => return splitToolArgsError(allocator, "zig_test_failure_triage", "args", argString(args, "args") orelse "", err),
        error.FilterNeedsTestFile => return mcp_errors.invalidArgument(allocator, "zig_test_failure_triage", "filter", "a filter only together with file", request.filter orelse "", "filter is passed to zig test <file> as --test-filter. Without file the tool runs zig build test, which has no standard filter option: drop filter, add file, or pass the project's own build option in args."),
        error.PathOutsideWorkspace, error.PathTooLong, error.EmptyPath, error.UnsafeWindowsPath => return staticPathError(allocator, context, "zig_test_failure_triage", argString(args, "file") orelse "", err),
        else => return staticToolError(allocator, "zig_test_failure_triage", "run_tests", "static_analysis", err),
    };
    return staticStructuredValue(allocator, scratch, "zig_test_failure_triage", value);
}

/// Handles MCP `zig_package_cache_doctor` requests by delegating to app logic and shaping owned results/errors.
pub fn zigPackageCacheDoctor(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    return staticValueResult(allocator, context, "zig_package_cache_doctor", project_values.packageCacheDoctorValue(allocator, context, timeoutMs(context, args)));
}

/// Runs `zig_test_select` mode=heuristic: matches files and symbols against
/// the line-scanned test map. Called by the project-intelligence adapter.
pub fn zigTestSelectHeuristic(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    return variantValueResult(allocator, context, "zig_test_select", "mode", "heuristic", project_values.testSelectValue(allocator, context, argString(args, "files"), argString(args, "symbols"), argInt(args, "limit") orelse 500));
}

/// Runs `zig_api_check` with mode=git: diffs one file's public declarations
/// at `baseline_ref` (or inline `before` text) against the workspace file (or
/// inline `after` text). Called by the release adapter's `zigApiCheck`.
pub fn zigApiCheckGit(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const file = argString(args, "file");
    const value = project_values.publicApiDiffFromWorkspaceValue(scratch, context, .{
        .file = file,
        .before = argString(args, "before"),
        .after = argString(args, "after"),
        .baseline_ref = argString(args, "baseline_ref") orelse "HEAD",
    }) catch |err| return staticToolError(allocator, "zig_api_check", "public_api_diff", "static_analysis", err);
    return staticStructuredValue(allocator, scratch, "zig_api_check/git", value);
}

/// Handles MCP `zig_zlint` requests: normalized ZLint findings by default, or
/// the same findings converted to SARIF 2.1.0 with `format=sarif`.
pub fn zigZlint(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    const format = lintFormat(args) orelse return invalidLintFormat(allocator, "zig_zlint", args);
    return zlintDiagnosticsResult(allocator, context, args, format);
}

/// Handles MCP `zig_zlint_rules` requests by delegating to app logic and shaping owned results/errors.
pub fn zigZlintRules(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const value = lint_intelligence.runZlintRules(scratch, context, .{
        .timeout_ms = timeoutMs(context, args),
    }) catch |err| return lintToolError(allocator, context, "zig_zlint_rules", ".", "run_zlint_rules", "run_backend", err);
    return structuredLintValue(allocator, scratch, "zig_zlint_rules", value);
}

/// Handles MCP `zig_zlint_fix` requests by delegating to app logic and shaping owned results/errors.
pub fn zigZlintFix(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const raw_extra_args = argString(args, "args") orelse "";
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const extra = splitArgs(scratch, raw_extra_args) catch |err| return splitToolArgsError(allocator, "zig_zlint_fix", "args", raw_extra_args, err);
    const path = argString(args, "path") orelse ".";
    const config = argString(args, "config");
    const rules = argString(args, "rules");
    if (try lintBackendArgsError(allocator, scratch, context, "zig_zlint_fix", &.{.{ .field = "rules", .value = rules }}, extra)) |rejected| return rejected;
    const value = lint_intelligence.runZlintFix(scratch, context, .{
        .path = path,
        .config = config,
        .rules = rules,
        .extra = extra,
        .dangerous = argBool(args, "dangerous", false),
        .apply = argBool(args, "apply", false),
        .timeout_ms = timeoutMs(context, args),
    }) catch |err| return lintToolError(allocator, context, "zig_zlint_fix", config orelse path, "run_zlint_fix", "run_backend", err);
    return structuredLintValue(allocator, scratch, "zig_zlint_fix", value);
}

/// Handles MCP `zig_lint_compare` requests by delegating to app logic and shaping owned results/errors.
pub fn zigLintCompare(
    allocator: std.mem.Allocator,
    _: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const zlint = lint_intelligence.normalizeFindingsText(scratch, argString(args, "zlint_findings") orelse "[]", .zlint) catch return mcp_errors.missingArgument(allocator, "zig_lint_compare", "zlint_findings", "valid JSON findings");
    const zwanzig = lint_intelligence.normalizeFindingsText(scratch, argString(args, "zwanzig_findings") orelse "[]", .zwanzig) catch return mcp_errors.missingArgument(allocator, "zig_lint_compare", "zwanzig_findings", "valid JSON findings");
    const value = try lint_intelligence.lintCompareValue(scratch, zlint.array, zwanzig.array);
    return structuredLintValue(allocator, scratch, "zig_lint_compare", value);
}

/// Handles MCP `zig_lint_profile` requests by delegating to app logic and shaping owned results/errors.
pub fn zigLintProfile(
    allocator: std.mem.Allocator,
    _: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const value = try lint_intelligence.lintProfileValue(scratch, argString(args, "profile") orelse "standard");
    return structuredLintValue(allocator, scratch, "zig_lint_profile", value);
}

/// Handles MCP `zig_lint_gate` requests by delegating to app logic and shaping owned results/errors.
pub fn zigLintGate(
    allocator: std.mem.Allocator,
    _: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const text = argString(args, "findings") orelse return mcp_errors.missingArgument(allocator, "zig_lint_gate", "findings", "valid JSON findings");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const findings = lint_intelligence.normalizeFindingsText(scratch, text, .zlint) catch return mcp_errors.missingArgument(allocator, "zig_lint_gate", "findings", "valid JSON findings");
    const profile = argString(args, "profile") orelse "standard";
    const defaults = lint_intelligence.lintProfileDefaults(profile);
    const allow_warnings = if (argHas(args, "allow_warnings")) argBool(args, "allow_warnings", defaults.allow_warnings) else defaults.allow_warnings;
    const max_warnings = if (argHas(args, "max_warnings")) argInteger(args, "max_warnings") orelse defaults.max_warnings else defaults.max_warnings;
    const value = try lint_intelligence.lintGateValue(scratch, findings.array, profile, allow_warnings, max_warnings);
    return structuredLintValue(allocator, scratch, "zig_lint_gate", value);
}

/// Handles MCP `zig_lint_fix_plan` requests by delegating to app logic and shaping owned results/errors.
pub fn zigLintFixPlan(
    allocator: std.mem.Allocator,
    _: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const text = argString(args, "findings") orelse return mcp_errors.missingArgument(allocator, "zig_lint_fix_plan", "findings", "valid JSON findings");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const findings = lint_intelligence.normalizeFindingsText(scratch, text, .zlint) catch return mcp_errors.missingArgument(allocator, "zig_lint_fix_plan", "findings", "valid JSON findings");
    const value = try lint_intelligence.fixPlanValue(scratch, findings.array);
    return structuredLintValue(allocator, scratch, "zig_lint_fix_plan", value);
}

/// Handles MCP `zig_lint_baseline` requests by delegating to app logic and shaping owned results/errors.
pub fn zigLintBaseline(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const text = argString(args, "findings") orelse return mcp_errors.missingArgument(allocator, "zig_lint_baseline", "findings", "valid JSON findings");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const findings = lint_intelligence.normalizeFindingsText(scratch, text, .zlint) catch |err| return unparseableFindings(allocator, "zig_lint_baseline", "findings", err);
    // A baseline that is not findings JSON is the caller's error: comparing
    // against nothing would report every finding as new.
    const baseline = lint_intelligence.normalizeFindingsText(scratch, argString(args, "baseline") orelse "[]", .zlint) catch |err| return unparseableFindings(allocator, "zig_lint_baseline", "baseline", err);
    const output = argString(args, "output") orelse ".zigars-cache/lint-baseline.json";
    const value = lint_intelligence.lintBaseline(scratch, context, findings.array, baseline.array, argBool(args, "apply", false), output) catch |err| return lintToolError(allocator, context, "zig_lint_baseline", output, "write_lint_baseline", "workspace_store", err);
    return structuredLintValue(allocator, scratch, "zig_lint_baseline", value);
}

/// Handles MCP `zig_lint_suppressions` requests by delegating to app logic and shaping owned results/errors.
pub fn zigLintSuppressions(
    allocator: std.mem.Allocator,
    _: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const text = argString(args, "findings") orelse return mcp_errors.missingArgument(allocator, "zig_lint_suppressions", "findings", "valid JSON findings");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const findings = lint_intelligence.normalizeFindingsText(scratch, text, .zlint) catch |err| return unparseableFindings(allocator, "zig_lint_suppressions", "findings", err);
    // Suppressions that are not JSON are refused rather than read as none,
    // which would report every finding as active.
    const suppressions_text = argString(args, "suppressions") orelse "[]";
    _ = lint_intelligence.normalizeFindingsText(scratch, suppressions_text, .zlint) catch |err| return unparseableFindings(allocator, "zig_lint_suppressions", "suppressions", err);
    const value = try lint_intelligence.suppressionsValue(scratch, findings.array, suppressions_text);
    return structuredLintValue(allocator, scratch, "zig_lint_suppressions", value);
}

/// Handles MCP `zig_lint_trend` requests by delegating to app logic and shaping owned results/errors.
pub fn zigLintTrend(
    allocator: std.mem.Allocator,
    _: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const before_text = argString(args, "before") orelse return mcp_errors.missingArgument(allocator, "zig_lint_trend", "before", inline_findings_expected);
    const after_text = argString(args, "after") orelse return mcp_errors.missingArgument(allocator, "zig_lint_trend", "after", inline_findings_expected);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const before = lint_intelligence.normalizeFindingsText(scratch, before_text, .zlint) catch |err| return unparseableFindings(allocator, "zig_lint_trend", "before", err);
    const after = lint_intelligence.normalizeFindingsText(scratch, after_text, .zlint) catch |err| return unparseableFindings(allocator, "zig_lint_trend", "after", err);
    const value = try lint_intelligence.trendValue(scratch, before.array, after.array);
    return structuredLintValue(allocator, scratch, "zig_lint_trend", value);
}

const inline_findings_expected = "inline JSON findings text: an array, or an object with a findings, diagnostics, or results array";

/// A findings argument that was supplied but is not findings JSON. It is an
/// `invalid_argument`, not a missing one; file paths are not read.
fn unparseableFindings(allocator: std.mem.Allocator, tool_name: []const u8, field: []const u8, err: anyerror) mcp.tools.ToolError!mcp.tools.ToolResult {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return mcp_errors.invalidArgument(allocator, tool_name, field, inline_findings_expected, "text that is not JSON", "Pass the findings JSON itself (as zig_zlint or zig_zwanzig return it), not a path to a file holding it.");
}

/// Handles MCP `zig_zwanzig` requests: runs zwanzig with `--format json`
/// (default) or `--format sarif` as selected by the `format` argument.
pub fn zigZwanzig(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    const format = lintFormat(args) orelse return invalidLintFormat(allocator, "zig_zwanzig", args);
    return zwanzigLintResult(allocator, context, args, format);
}

/// Handles MCP `zig_zwanzig_rules` requests by delegating to app logic and shaping owned results/errors.
pub fn zigZwanzigRules(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const value = lint_intelligence.runZwanzigRules(scratch, context, timeoutMs(context, args)) catch |err| return lintToolError(allocator, context, "zig_zwanzig_rules", ".", "run_zwanzig_rules", "run_backend", err);
    return structuredZwanzigValue(allocator, scratch, "zig_zwanzig_rules", "zig_zwanzig_rules", value);
}

/// Handles MCP `zig_analysis_graphs` requests by delegating to app logic and shaping owned results/errors.
pub fn zigAnalysisGraphs(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const mode_raw = argString(args, "mode") orelse return mcp_errors.missingArgument(allocator, "zig_analysis_graphs", "mode", backend_contracts.supportedZwanzigGraphModesText());
    const mode = backend_contracts.parseZwanzigGraphMode(mode_raw) orelse return mcp_errors.invalidArgument(
        allocator,
        "zig_analysis_graphs",
        "mode",
        backend_contracts.supportedZwanzigGraphModesText(),
        mode_raw,
        "Choose one of the graph modes published in tools/list; raw zwanzig graph flags are not accepted as public zigars API.",
    );
    const path = argString(args, "path") orelse return mcp_errors.missingArgument(allocator, "zig_analysis_graphs", "path", "workspace-relative Zig source path");
    const output = argString(args, "output") orelse return mcp_errors.missingArgument(allocator, "zig_analysis_graphs", "output", "workspace-relative graph output directory");
    const raw_extra_args = argString(args, "args") orelse "";

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const extra = splitArgs(scratch, raw_extra_args) catch |err| return splitToolArgsError(allocator, "zig_analysis_graphs", "args", raw_extra_args, err);
    if (try lintBackendArgsError(allocator, scratch, context, "zig_analysis_graphs", &.{}, extra)) |rejected| return rejected;
    const outcome = lint_intelligence.runZwanzigGraph(scratch, context, .{
        .mode = mode,
        .path = path,
        .output = output,
        .extra = extra,
        .timeout_ms = timeoutMs(context, args),
        .apply = argBool(args, "apply", false),
    }) catch |err| return lintToolError(allocator, context, "zig_analysis_graphs", output, "generate_analysis_graphs", "run_backend", err);
    return switch (outcome) {
        .value => |value| structuredGraphValue(allocator, scratch, value),
        .error_value => |value| mcp_result.structuredError(allocator, value),
        .output_requires_apply => |output_path| mcp_errors.artifactOutputRequiresApply(allocator, "zig_analysis_graphs", "output", output_path, ""),
    };
}

/// Handles MCP `zig_semantic_index_build` requests. engine=ast (default)
/// returns the cached parser-backed index (refresh=true rebuilds it);
/// engine=heuristic returns the line-scan declaration/import index, filtered
/// by `query` when given.
pub fn zigSemanticIndexBuild(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    const tool_name = "zig_semantic_index_build";
    const engine = argString(args, "engine") orelse "ast";
    if (std.mem.eql(u8, engine, "ast")) return semanticIndexResult(allocator, context, args, tool_name, argBool(args, "refresh", false));
    if (std.mem.eql(u8, engine, "heuristic")) return variantValueResult(allocator, context, tool_name, "engine", "heuristic", project_values.workspaceSymbolCacheValue(allocator, context, argString(args, "query"), argInt(args, "limit") orelse 500));
    return invalidSelector(allocator, tool_name, "engine", "ast or heuristic", engine, "Set engine to ast (parser-backed index, default) or heuristic (line-scan index with query).");
}

/// Handles MCP `zig_semantic_index_status` requests by delegating to app logic and shaping owned results/errors.
pub fn zigSemanticIndexStatus(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    _: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const cache = semantic_index.status(context) catch |err| return semanticToolError(allocator, "zig_semantic_index_status", "cache_status", "read_cache_status", err);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    var obj = std.json.ObjectMap.empty;
    try obj.put(scratch, "kind", .{ .string = "zig_semantic_index_status" });
    try putMetadata(scratch, &obj, "zig_semantic_index_status");
    try obj.put(scratch, "format_version", .{ .integer = semantic_index.semantic_format_version });
    try obj.put(scratch, "cached", .{ .bool = cache.cached });
    try obj.put(scratch, "signature", .{ .integer = signatureInteger(cache.signature) });
    try obj.put(scratch, "hits", .{ .integer = @intCast(cache.hits) });
    try obj.put(scratch, "refreshes", .{ .integer = @intCast(cache.refreshes) });
    try obj.put(scratch, "evidence_sources", try stringArrayValue(scratch, &.{ "parser", "heuristic", "profile" }));
    return mcp_result.structured(allocator, .{ .object = obj });
}

/// Handles MCP `zig_semantic_query` requests by delegating to app logic and shaping owned results/errors.
pub fn zigSemanticQuery(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const query = argString(args, "query") orelse return mcp_errors.missingArgument(allocator, "zig_semantic_query", "query", "symbol, import, test, or file substring");
    const limit_arg = argInt(args, "limit");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const value = semantic_index.query(scratch, context, .{
        .query = query,
        .kind = argString(args, "kind"),
        .index_limit = semantic_index.lookupIndexLimit(limit_arg),
        .match_limit = limit_arg orelse 50,
        .refresh = argBool(args, "refresh", false),
    }) catch |err| return semanticToolError(allocator, "zig_semantic_query", "query_index", "query_index", err);
    return structuredParserSemanticValue(allocator, scratch, context, "zig_semantic_query", value);
}

/// Handles MCP `zig_semantic_decl` requests by delegating to app logic and shaping owned results/errors.
pub fn zigSemanticDecl(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const symbol = argString(args, "symbol") orelse return mcp_errors.missingArgument(allocator, "zig_semantic_decl", "symbol", "declaration name");
    const limit_arg = argInt(args, "limit");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const value = semantic_index.decl(scratch, context, .{
        .symbol = symbol,
        .index_limit = semantic_index.lookupIndexLimit(limit_arg),
        .match_limit = limit_arg orelse 20,
        .refresh = argBool(args, "refresh", false),
    }) catch |err| return semanticToolError(allocator, "zig_semantic_decl", "decl_index", "decl_index", err);
    return structuredParserSemanticValue(allocator, scratch, context, "zig_semantic_decl", value);
}

/// Handles MCP `zig_semantic_refs` requests by delegating to app logic and shaping owned results/errors.
pub fn zigSemanticRefs(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    const symbol = argString(args, "symbol") orelse return mcp_errors.missingArgument(allocator, "zig_semantic_refs", "symbol", "symbol name");
    return sourceRefsResult(allocator, context, args, "zig_semantic_refs", symbol, false);
}

/// Handles MCP `zig_semantic_callers` requests by delegating to app logic and shaping owned results/errors.
pub fn zigSemanticCallers(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    const symbol = argString(args, "symbol") orelse return mcp_errors.missingArgument(allocator, "zig_semantic_callers", "symbol", "function name");
    return sourceRefsResult(allocator, context, args, "zig_semantic_callers", symbol, true);
}

/// Handles MCP `zig_static_fusion` requests by delegating to app logic and shaping owned results/errors.
pub fn zigStaticFusion(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    const query_text = argString(args, "query") orelse return mcp_errors.missingArgument(allocator, "zig_static_fusion", "query", "symbol or lint subject");
    // Reject malformed optional findings up front so fusion never runs against
    // half-parsed evidence; a present-but-valid value falls through unchanged.
    if (try validateFindingsArgument(allocator, args, "zlint_findings")) |argument_error| return argument_error;
    if (try validateFindingsArgument(allocator, args, "zwanzig_findings")) |argument_error| return argument_error;

    const limit_arg = argInt(args, "limit");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const value = semantic_index.staticFusion(scratch, context, .{
        .query = query_text,
        .index_limit = semantic_index.lookupIndexLimit(limit_arg),
        .match_limit = limit_arg orelse 20,
        .zlint_findings = argString(args, "zlint_findings"),
        .zwanzig_findings = argString(args, "zwanzig_findings"),
    }) catch |err| return semanticToolError(allocator, "zig_static_fusion", "fusion_index", "fusion_index", err);
    return structuredSemanticValue(allocator, scratch, "zig_static_fusion", value);
}

/// Handles MCP `zig_code_index_export` requests by delegating to app logic and shaping owned results/errors.
pub fn zigCodeIndexExport(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    return exportIndexResult(allocator, context, args, "zig_code_index_export", "zigars.code_index", ".zigars-cache/code-index.json");
}

/// Handles MCP `zig_scip_export` requests by delegating to app logic and shaping owned results/errors.
pub fn zigScipExport(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    return exportIndexResult(allocator, context, args, "zig_scip_export", "scip-like-json", ".zigars-cache/code-index.scip.json");
}

const command_runner_fake = @import("../../../testing/fakes/command_runner.zig");
const static_cache_fake = @import("../../../testing/fakes/static_cache.zig");
const workspace_store_fake = @import("../../../testing/fakes/workspace_store.zig");
const workspace_scanner_fake = @import("../../../testing/fakes/workspace_scanner.zig");
const toolchain_version_fake = @import("../../../testing/fakes/toolchain_version.zig");

test "semantic adapter metadata preserves public contract fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var obj = std.json.ObjectMap.empty;
    try putMetadata(arena.allocator(), &obj, "zig_semantic_query");
    try std.testing.expectEqualStrings("parser_backed_semantic_index_query", obj.get("analysis_kind").?.string);
    try std.testing.expectEqualStrings("parser_backed", obj.get("capability_tier").?.string);
    try std.testing.expectEqualStrings("zig ast-check", obj.get("recommended_cross_check").?.string);

    var zlint_obj = std.json.ObjectMap.empty;
    try putMetadata(arena.allocator(), &zlint_obj, "zig_zlint");
    try std.testing.expectEqualStrings("optional_zlint_diagnostics", zlint_obj.get("analysis_kind").?.string);
    try std.testing.expectEqualStrings("zlint_backed", zlint_obj.get("capability_tier").?.string);

    var zwanzig_obj = std.json.ObjectMap.empty;
    try putMetadata(arena.allocator(), &zwanzig_obj, "zig_analysis_graphs");
    try std.testing.expectEqualStrings("optional_zwanzig_analysis_graph", zwanzig_obj.get("analysis_kind").?.string);
    try std.testing.expectEqualStrings("zwanzig_backed", zwanzig_obj.get("capability_tier").?.string);
}

test "metadata lowers confidence once for a scan that skipped files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const Case = struct { truncated: bool, unreadable: i64, confidence: []const u8, limitations: usize };
    for ([_]Case{
        .{ .truncated = false, .unreadable = 0, .confidence = "high", .limitations = 0 },
        .{ .truncated = true, .unreadable = 0, .confidence = "medium", .limitations = 1 },
        .{ .truncated = false, .unreadable = 2, .confidence = "medium", .limitations = 1 },
        .{ .truncated = true, .unreadable = 2, .confidence = "medium", .limitations = 2 },
    }) |case| {
        var obj = std.json.ObjectMap.empty;
        try obj.put(allocator, "scan_truncated", .{ .bool = case.truncated });
        try obj.put(allocator, "unreadable_dir_count", .{ .integer = case.unreadable });
        try putMetadata(allocator, &obj, "zig_test_name_resolve");
        try std.testing.expectEqualStrings(case.confidence, obj.get("confidence").?.string);
        var added: usize = 0;
        for (obj.get("limitations").?.array.items) |item| {
            if (std.mem.eql(u8, item.string, sa_support.scan_truncated_limitation)) added += 1;
            if (std.mem.eql(u8, item.string, sa_support.unreadable_dirs_limitation)) added += 1;
        }
        try std.testing.expectEqual(case.limitations, added);
    }
}

test "static analysis adapters exercise scanner and project value wrappers" {
    const backing_allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(backing_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var commands = command_runner_fake.FakeCommandRunner.init(backing_allocator);
    defer commands.deinit();
    var store = workspace_store_fake.FakeWorkspaceStore.init(backing_allocator);
    defer store.deinit();
    var scanner = workspace_scanner_fake.FakeWorkspaceScanner.init(backing_allocator);
    defer scanner.deinit();
    var cache = static_cache_fake.FakeStaticCache.init(backing_allocator);
    defer cache.deinit();
    const context = testStaticAdapterContext(&commands, &store, &scanner, &cache);

    try scanner.expectScan(.{ .max_files = 2, .provenance = "static_analysis.import_graph" }, &.{"src/main.zig"});
    try store.expectRead(.{ .path = "src/main.zig", .max_bytes = workspace_scans.default_source_read_limit, .provenance = "static_analysis.import_graph" },
        \\const std = @import("std");
        \\const dep = @import("dep.zig");
    );
    const graph_text = try zigImports(allocator, context, try testArgs(arena.allocator(), "{\"limit\":2}"));
    defer mcp_result.deinitToolResult(allocator, graph_text);
    try expectResultObjectKind(graph_text, "zig_imports");
    try std.testing.expectEqualStrings("graph", graph_text.structuredContent.?.object.get("mode").?.string);

    try scanner.expectScan(.{ .max_files = 1, .provenance = "static_analysis.import_graph" }, &.{"src/lib.zig"});
    try store.expectRead(.{ .path = "src/lib.zig", .max_bytes = workspace_scans.default_source_read_limit, .provenance = "static_analysis.import_graph" },
        \\const std = @import("std");
    );
    const graph_json = try zigImports(allocator, context, try testArgs(arena.allocator(), "{\"mode\":\"graph\",\"limit\":1,\"output_format\":\"json\"}"));
    defer mcp_result.deinitToolResult(allocator, graph_json);
    try expectResultHasMetadata(graph_json);

    try scanner.expectScan(.{ .max_files = workspace_scans.record_scan_floor, .provenance = "static_analysis.test_map" }, &.{"src/main.zig"});
    try store.expectRead(.{ .path = "src/main.zig", .max_bytes = project_values.default_source_read_limit, .provenance = "static_analysis.test_map" },
        \\test "alpha" {}
        \\pub fn main() void {}
    );
    const tests = try zigTestDiscover(allocator, context, try testArgs(arena.allocator(), "{\"limit\":3}"));
    defer mcp_result.deinitToolResult(allocator, tests);
    try expectResultHasMetadata(tests);
    try expectResultObjectKind(tests, "zig_test_discover");
    try std.testing.expectEqualStrings("heuristic", tests.structuredContent.?.object.get("engine").?.string);
    try std.testing.expectEqualStrings("alpha", tests.structuredContent.?.object.get("tests").?.array.items[0].object.get("name").?.string);

    try expectBuildGraphReads(&store);
    const build_graph = try zigBuildGraph(allocator, context, null);
    defer mcp_result.deinitToolResult(allocator, build_graph);
    try expectResultHasMetadata(build_graph);

    try expectBuildGraphReads(&store);
    const build_targets = try zigBuildTargets(allocator, context, null);
    defer mcp_result.deinitToolResult(allocator, build_targets);
    try expectResultHasMetadata(build_targets);

    try expectBuildOptionsRead(&store);
    const build_options = try zigBuildOptions(allocator, context, null);
    defer mcp_result.deinitToolResult(allocator, build_options);
    try expectResultHasMetadata(build_options);

    try store.expectResolve(.{ .path = "src/main.zig", .provenance = "static_analysis.file_owner" }, "/workspace/src/main.zig");
    try expectBuildGraphReads(&store);
    const owner = try zigFileOwner(allocator, context, try testArgs(arena.allocator(), "{\"file\":\"src/main.zig\"}"));
    defer mcp_result.deinitToolResult(allocator, owner);
    try expectResultHasMetadata(owner);

    try expectBuildGraphReads(&store);
    const resolved = try zigImports(allocator, context, try testArgs(arena.allocator(), "{\"import\":\"dep\",\"from\":\"src/main.zig\"}"));
    defer mcp_result.deinitToolResult(allocator, resolved);
    try expectResultHasMetadata(resolved);
    try expectResultObjectKind(resolved, "zig_imports");
    try std.testing.expectEqualStrings("resolve", resolved.structuredContent.?.object.get("mode").?.string);
    try std.testing.expect(resolved.structuredContent.?.object.get("import_kind") != null);

    const bad_mode = try zigImports(allocator, context, try testArgs(arena.allocator(), "{\"mode\":\"tree\"}"));
    defer mcp_result.deinitToolResult(allocator, bad_mode);
    try std.testing.expect(bad_mode.is_error);

    try expectDependencyInspect(&store);
    const deps = try zigDependencyInspect(allocator, context, null);
    defer mcp_result.deinitToolResult(allocator, deps);
    try expectResultHasMetadata(deps);

    const matrix = try zigTargetMatrixPlan(allocator, context, try testArgs(arena.allocator(), "{\"targets\":\"native wasm32-freestanding\",\"steps\":\"build test\"}"));
    defer mcp_result.deinitToolResult(allocator, matrix);
    try expectResultObjectKind(matrix, "zig_target_matrix_plan");

    const triage = try zigTestFailureTriage(allocator, context, try testArgs(arena.allocator(), "{\"text\":\"src/main.zig:1:1: error: bad\",\"args\":\"--summary all\"}"));
    defer mcp_result.deinitToolResult(allocator, triage);
    try expectResultObjectKind(triage, "zig_test_failure_triage");

    const semantic_status = try zigSemanticIndexStatus(allocator, context, null);
    defer mcp_result.deinitToolResult(allocator, semantic_status);
    try expectResultObjectKind(semantic_status, "zig_semantic_index_status");

    try commands.verify();
    try store.verify();
    try scanner.verify();
}

test "parser-backed static results carry toolchain metadata and other tiers do not" {
    const backing_allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(backing_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var commands = command_runner_fake.FakeCommandRunner.init(backing_allocator);
    defer commands.deinit();
    var store = workspace_store_fake.FakeWorkspaceStore.init(backing_allocator);
    defer store.deinit();
    var scanner = workspace_scanner_fake.FakeWorkspaceScanner.init(backing_allocator);
    defer scanner.deinit();
    var cache = static_cache_fake.FakeStaticCache.init(backing_allocator);
    defer cache.deinit();
    var version: toolchain_version_fake.FakeToolchainVersion = .{ .parser_version = "0.17.1", .version = "0.17.0" };
    var context = testStaticAdapterContext(&commands, &store, &scanner, &cache);
    context.toolchain_version = version.port();

    var parser_value: std.json.Value = .{ .object = std.json.ObjectMap.empty };
    try stampStaticMetadata(allocator, "zig_semantic_query", &parser_value);
    try stampParserToolchain(allocator, context, "zig_semantic_query", &parser_value);
    try std.testing.expect(!parser_value.object.get("toolchain_mismatch").?.bool);
    try std.testing.expect(parser_value.object.get("toolchain").?.object.get("match").?.bool);
    try std.testing.expectEqualStrings("high", parser_value.object.get("confidence").?.string);

    var advisory_value: std.json.Value = .{ .object = std.json.ObjectMap.empty };
    try stampStaticMetadata(allocator, "zig_imports", &advisory_value);
    try stampParserToolchain(allocator, context, "zig_imports", &advisory_value);
    try std.testing.expect(advisory_value.object.get("toolchain") == null);
    try std.testing.expectEqual(@as(usize, 1), version.probe_calls);
    try commands.verify();
}

test "build graph adapters stamp the contract that matches evidence_source" {
    const backing_allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(backing_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var commands = command_runner_fake.FakeCommandRunner.init(backing_allocator);
    defer commands.deinit();
    var store = workspace_store_fake.FakeWorkspaceStore.init(backing_allocator);
    defer store.deinit();
    var scanner = workspace_scanner_fake.FakeWorkspaceScanner.init(backing_allocator);
    defer scanner.deinit();
    var cache = static_cache_fake.FakeStaticCache.init(backing_allocator);
    defer cache.deinit();
    var version: toolchain_version_fake.FakeToolchainVersion = .{ .version = "0.17.1" };
    var context = testStaticAdapterContext(&commands, &store, &scanner, &cache);
    context.toolchain_version = version.port();

    // Zig 0.17: compiler-backed contract, fixed argv, per-call timeout.
    try expectBuildGraphReads(&store);
    try commands.expectRun(.{
        .argv = &.{ "zig-test", "build", "--print-configuration" },
        .cwd = "/workspace",
        .timeout_ms = 7_000,
        .max_stdout_bytes = compiler_build_graph.max_configuration_bytes,
        .max_stderr_bytes = compiler_build_graph.max_configure_stderr_bytes,
        .provenance = compiler_build_graph.provenance,
    }, .{ .stdout = @embedFile("../../../domain/zig/fixtures/build_configuration_017.fixture") });
    const compiler = try zigBuildTargets(allocator, context, try testArgs(allocator, "{\"timeout_ms\":7000}"));
    defer mcp_result.deinitToolResult(allocator, compiler);
    const compiler_obj = compiler.structuredContent.?.object;
    try expectResultObjectKind(compiler, "zig_build_targets");
    try std.testing.expectEqualStrings("compiler_backed", compiler_obj.get("evidence_source").?.string);
    try std.testing.expectEqualStrings("compiler_backed", compiler_obj.get("capability_tier").?.string);
    try std.testing.expectEqualStrings("compiler_backed_build_targets", compiler_obj.get("analysis_kind").?.string);
    try std.testing.expectEqualStrings("high", compiler_obj.get("confidence").?.string);
    try std.testing.expectEqualStrings("compiler_backed", compiler_obj.get("evidence_basis").?.object.get("capability_tier").?.string);

    // source=heuristic: heuristic contract plus the reason as a limitation.
    try expectBuildOptionsRead(&store);
    const heuristic = try zigBuildOptions(allocator, context, try testArgs(allocator, "{\"source\":\"heuristic\"}"));
    defer mcp_result.deinitToolResult(allocator, heuristic);
    const heuristic_obj = heuristic.structuredContent.?.object;
    try std.testing.expectEqualStrings("heuristic", heuristic_obj.get("evidence_source").?.string);
    try std.testing.expectEqualStrings("advisory_orientation", heuristic_obj.get("capability_tier").?.string);
    try std.testing.expectEqualStrings("heuristic_build_option_scan", heuristic_obj.get("analysis_kind").?.string);
    const limitations = heuristic_obj.get("limitations").?.array.items;
    try std.testing.expect(std.mem.startsWith(u8, limitations[limitations.len - 1].string, "Compiler-backed build configuration not used: source=heuristic"));
    const basis_limitations = heuristic_obj.get("evidence_basis").?.object.get("limitations").?.array.items;
    try std.testing.expect(std.mem.startsWith(u8, basis_limitations[basis_limitations.len - 1].string, "Compiler-backed build configuration not used"));

    // Unknown source values are argument errors before anything runs.
    const invalid = try zigBuildGraph(allocator, context, try testArgs(allocator, "{\"source\":\"compiler\"}"));
    defer mcp_result.deinitToolResult(allocator, invalid);
    try std.testing.expect(invalid.is_error);
    try std.testing.expectEqualStrings("argument_error", invalid.structuredContent.?.object.get("kind").?.string);
    try std.testing.expectEqualStrings("source", invalid.structuredContent.?.object.get("field").?.string);

    try std.testing.expectEqual(@as(usize, 1), version.probe_calls);
    try commands.verify();
    try store.verify();
}

/// True when any string in `items` contains `needle`.
fn anyStringContains(items: []const std.json.Value, needle: []const u8) bool {
    for (items) |item| {
        if (item == .string and std.mem.indexOf(u8, item.string, needle) != null) return true;
    }
    return false;
}

test "build graph limitations say build.zig may have run after a failed configure run" {
    const backing_allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(backing_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var commands = command_runner_fake.FakeCommandRunner.init(backing_allocator);
    defer commands.deinit();
    var store = workspace_store_fake.FakeWorkspaceStore.init(backing_allocator);
    defer store.deinit();
    var scanner = workspace_scanner_fake.FakeWorkspaceScanner.init(backing_allocator);
    defer scanner.deinit();
    var cache = static_cache_fake.FakeStaticCache.init(backing_allocator);
    defer cache.deinit();
    var version: toolchain_version_fake.FakeToolchainVersion = .{ .version = "0.17.1" };
    var context = testStaticAdapterContext(&commands, &store, &scanner, &cache);
    context.toolchain_version = version.port();

    // build.zig ran (it may have written files) and then panicked.
    try expectBuildGraphReads(&store);
    try commands.expectRun(.{
        .argv = &.{ "zig-test", "build", "--print-configuration" },
        .cwd = "/workspace",
        .timeout_ms = 7_000,
        .max_stdout_bytes = compiler_build_graph.max_configuration_bytes,
        .max_stderr_bytes = compiler_build_graph.max_configure_stderr_bytes,
        .provenance = compiler_build_graph.provenance,
    }, .{ .exit_code = 1, .term = .{ .exited = 1 }, .stderr = "thread 1 panic: boom\n" });
    const failed = try zigBuildTargets(allocator, context, try testArgs(allocator, "{\"timeout_ms\":7000}"));
    defer mcp_result.deinitToolResult(allocator, failed);
    const failed_obj = failed.structuredContent.?.object;
    try std.testing.expectEqualStrings("heuristic", failed_obj.get("evidence_source").?.string);
    const probe = failed_obj.get("compiler_probe").?.object;
    try std.testing.expectEqualStrings("failed", probe.get("status").?.string);
    try std.testing.expect(probe.get("executed_build_script").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, failed_obj.get("evidence_note").?.string, "may have executed") != null);
    for ([_][]const std.json.Value{
        failed_obj.get("limitations").?.array.items,
        failed_obj.get("evidence_basis").?.object.get("limitations").?.array.items,
    }) |limitations| {
        try std.testing.expect(anyStringContains(limitations, sa_support.build_script_may_have_executed_limitation));
        try std.testing.expect(anyStringContains(limitations, "Compiler-backed build configuration not used: `zig build --print-configuration` exited with code 1"));
        try std.testing.expect(!anyStringContains(limitations, "not execute"));
        try std.testing.expect(!anyStringContains(limitations, "not executed"));
    }

    // source=heuristic never starts zig build, so the result says so.
    try expectBuildGraphReads(&store);
    const skipped = try zigBuildGraph(allocator, context, try testArgs(allocator, "{\"source\":\"heuristic\"}"));
    defer mcp_result.deinitToolResult(allocator, skipped);
    const skipped_obj = skipped.structuredContent.?.object;
    try std.testing.expect(!skipped_obj.get("compiler_probe").?.object.get("executed_build_script").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, skipped_obj.get("evidence_note").?.string, "build.zig was not executed") != null);
    const skipped_limitations = skipped_obj.get("limitations").?.array.items;
    try std.testing.expect(anyStringContains(skipped_limitations, sa_support.build_script_not_executed_limitation));
    try std.testing.expect(!anyStringContains(skipped_limitations, "may have executed"));

    try commands.verify();
    try store.verify();
}

test "static lint adapters exercise argument parsing metadata and backend errors" {
    const backing_allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(backing_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var commands = command_runner_fake.FakeCommandRunner.init(backing_allocator);
    defer commands.deinit();
    var store = workspace_store_fake.FakeWorkspaceStore.init(backing_allocator);
    defer store.deinit();
    var scanner = workspace_scanner_fake.FakeWorkspaceScanner.init(backing_allocator);
    defer scanner.deinit();
    var cache = static_cache_fake.FakeStaticCache.init(backing_allocator);
    defer cache.deinit();
    const context = testStaticAdapterContext(&commands, &store, &scanner, &cache);

    try store.expectResolve(.{ .path = "src", .provenance = "static_analysis.zlint_path" }, "/workspace/src");
    try commands.expectRun(.{
        .argv = &.{ "zlint-test", "--format", "json", "--rules", "style", "/workspace/src", "--trace" },
        .cwd = "/workspace",
        .timeout_ms = 12,
        .provenance = "static_analysis.zlint",
    }, .{ .stdout = "[{\"rule\":\"style\",\"severity\":\"warning\",\"path\":\"src/main.zig\",\"line\":1,\"message\":\"warn\"}]" });
    const zlint = try zigZlint(allocator, context, try testArgs(arena.allocator(), "{\"path\":\"src\",\"format\":\"sarif\",\"rules\":\"style\",\"args\":\"--trace\",\"timeout_ms\":12}"));
    defer mcp_result.deinitToolResult(allocator, zlint);
    try expectResultObjectKind(zlint, "zig_zlint");
    try std.testing.expectEqualStrings("sarif", zlint.structuredContent.?.object.get("format").?.string);
    try std.testing.expect(zlint.structuredContent.?.object.get("sarif") != null);
    try std.testing.expectEqualStrings("optional_zlint_sarif_export", zlint.structuredContent.?.object.get("analysis_kind").?.string);

    const bad_format = try zigZlint(allocator, context, try testArgs(arena.allocator(), "{\"format\":\"xml\"}"));
    defer mcp_result.deinitToolResult(allocator, bad_format);
    try std.testing.expect(bad_format.is_error);
    try std.testing.expectEqualStrings("format", bad_format.structuredContent.?.object.get("field").?.string);

    try commands.expectRun(.{
        .argv = &.{ "zlint-test", "--help" },
        .cwd = "/workspace",
        .timeout_ms = 42,
        .provenance = "static_analysis.zlint_rules_help",
    }, .{ .stdout = "--rules\n--format\n" });
    try commands.expectRun(.{
        .argv = &.{ "zlint-test", "--rules", "--format", "json" },
        .cwd = "/workspace",
        .timeout_ms = 42,
        .provenance = "static_analysis.zlint_rules",
    }, .{ .stdout = "{\"rules\":[{\"id\":\"style\",\"severity\":\"warning\"}]}" });
    const rules = try zigZlintRules(allocator, context, null);
    defer mcp_result.deinitToolResult(allocator, rules);
    try expectResultObjectKind(rules, "zig_zlint_rules");

    try store.expectResolve(.{ .path = "src/main.zig", .provenance = "static_analysis.zlint_fix_path" }, "/workspace/src/main.zig");
    const fix = try zigZlintFix(allocator, context, try testArgs(arena.allocator(), "{\"path\":\"src/main.zig\",\"rules\":\"style\",\"dangerous\":true,\"args\":\"--dry\"}"));
    defer mcp_result.deinitToolResult(allocator, fix);
    try expectResultObjectKind(fix, "zig_zlint_fix");

    const compare = try zigLintCompare(allocator, context, try testArgs(arena.allocator(),
        \\{"zlint_findings":"[{\"rule\":\"r\",\"severity\":\"warning\",\"path\":\"a.zig\",\"line\":1}]","zwanzig_findings":"[]"}
    ));
    defer mcp_result.deinitToolResult(allocator, compare);
    try expectResultObjectKind(compare, "zig_lint_compare");

    const profile = try zigLintProfile(allocator, context, try testArgs(arena.allocator(), "{\"profile\":\"strict\"}"));
    defer mcp_result.deinitToolResult(allocator, profile);
    try expectResultObjectKind(profile, "zig_lint_profile");

    const gate = try zigLintGate(allocator, context, try testArgs(arena.allocator(),
        \\{"findings":"[{\"rule\":\"r\",\"severity\":\"warning\",\"path\":\"a.zig\",\"line\":1}]","profile":"strict","max_warnings":0}
    ));
    defer mcp_result.deinitToolResult(allocator, gate);
    try expectResultObjectKind(gate, "zig_lint_gate");

    const plan = try zigLintFixPlan(allocator, context, try testArgs(arena.allocator(),
        \\{"findings":"[{\"rule\":\"fmt\",\"severity\":\"warning\",\"path\":\"a.zig\",\"line\":1,\"message\":\"format\"}]"}
    ));
    defer mcp_result.deinitToolResult(allocator, plan);
    try expectResultObjectKind(plan, "zig_lint_fix_plan");

    const baseline = try zigLintBaseline(allocator, context, try testArgs(arena.allocator(),
        \\{"findings":"[{\"rule\":\"r\",\"severity\":\"warning\",\"path\":\"a.zig\",\"line\":1}]","baseline":"[]"}
    ));
    defer mcp_result.deinitToolResult(allocator, baseline);
    try expectResultObjectKind(baseline, "zig_lint_baseline");

    const suppressions = try zigLintSuppressions(allocator, context, try testArgs(arena.allocator(),
        \\{"findings":"[{\"rule\":\"r\",\"severity\":\"warning\",\"path\":\"a.zig\",\"line\":1}]","suppressions":"[]"}
    ));
    defer mcp_result.deinitToolResult(allocator, suppressions);
    try expectResultObjectKind(suppressions, "zig_lint_suppressions");

    const trend = try zigLintTrend(allocator, context, try testArgs(arena.allocator(),
        \\{"before":"[]","after":"[{\"rule\":\"r\",\"severity\":\"warning\",\"path\":\"a.zig\",\"line\":1}]"}
    ));
    defer mcp_result.deinitToolResult(allocator, trend);
    try expectResultObjectKind(trend, "zig_lint_trend");
    // A value that is not findings JSON (here a file path, which is not
    // read) was supplied: invalid, not missing.
    for ([_][]const u8{ "{\"before\":\"data/f1.json\",\"after\":\"[]\"}", "{\"before\":\"[]\",\"after\":\"{bad\"}" }, [_][]const u8{ "before", "after" }) |json, field| {
        const refused = try zigLintTrend(allocator, context, try testArgs(arena.allocator(), json));
        defer mcp_result.deinitToolResult(allocator, refused);
        try std.testing.expect(refused.is_error);
        try std.testing.expectEqualStrings("invalid_argument", refused.structuredContent.?.object.get("code").?.string);
        try std.testing.expectEqualStrings(field, refused.structuredContent.?.object.get("field").?.string);
    }
    // The same holds for baseline and suppressions, whose unparseable text
    // used to be read as none, so every finding came back new or active.
    const refused_cases = [_]struct { tool: []const u8, json: []const u8, field: []const u8 }{
        .{ .tool = "zig_lint_baseline", .json = "{\"findings\":\"{bad\"}", .field = "findings" },
        .{ .tool = "zig_lint_baseline", .json = "{\"findings\":\"[]\",\"baseline\":\".zigars-cache/lint-baseline.json\"}", .field = "baseline" },
        .{ .tool = "zig_lint_suppressions", .json = "{\"findings\":\"{bad\"}", .field = "findings" },
        .{ .tool = "zig_lint_suppressions", .json = "{\"findings\":\"[]\",\"suppressions\":\"not json\"}", .field = "suppressions" },
    };
    for (refused_cases) |case| {
        const case_args = try testArgs(arena.allocator(), case.json);
        const refused = if (std.mem.eql(u8, case.tool, "zig_lint_baseline"))
            try zigLintBaseline(allocator, context, case_args)
        else
            try zigLintSuppressions(allocator, context, case_args);
        defer mcp_result.deinitToolResult(allocator, refused);
        try std.testing.expect(refused.is_error);
        try std.testing.expectEqualStrings("invalid_argument", refused.structuredContent.?.object.get("code").?.string);
        try std.testing.expectEqualStrings(case.field, refused.structuredContent.?.object.get("field").?.string);
    }

    try store.expectResolve(.{ .path = "src", .provenance = "static_analysis.zwanzig_path" }, "/workspace/src");
    try commands.expectRun(.{
        .argv = &.{ "zwanzig-test", "--format", "json", "--do", "safety", "/workspace/src", "--trace" },
        .cwd = "/workspace",
        .timeout_ms = 42,
        .provenance = "static_analysis.zwanzig",
    }, .{ .stdout = "ok\n" });
    const lint = try zigZwanzig(allocator, context, try testArgs(arena.allocator(), "{\"path\":\"src\",\"rules_do\":\"safety\",\"args\":\"--trace\"}"));
    defer mcp_result.deinitToolResult(allocator, lint);
    try expectResultObjectKind(lint, "command");
    try std.testing.expectEqualStrings("zig_zwanzig", lint.structuredContent.?.object.get("tool").?.string);
    try std.testing.expectEqualStrings("json", lint.structuredContent.?.object.get("format").?.string);

    try store.expectResolve(.{ .path = "src", .provenance = "static_analysis.zwanzig_path" }, "/workspace/src");
    try commands.expectRun(.{
        .argv = &.{ "zwanzig-test", "--format", "sarif", "/workspace/src" },
        .cwd = "/workspace",
        .timeout_ms = 42,
        .provenance = "static_analysis.zwanzig",
    }, .{ .stdout = "{\"version\":\"2.1.0\"}\n" });
    const lint_sarif = try zigZwanzig(allocator, context, try testArgs(arena.allocator(), "{\"path\":\"src\",\"format\":\"sarif\"}"));
    defer mcp_result.deinitToolResult(allocator, lint_sarif);
    try std.testing.expectEqualStrings("sarif", lint_sarif.structuredContent.?.object.get("format").?.string);
    try std.testing.expectEqualStrings("optional_zwanzig_lint_sarif", lint_sarif.structuredContent.?.object.get("analysis_kind").?.string);

    try commands.expectRunError(.{
        .argv = &.{ "zwanzig-test", "--help" },
        .cwd = "/workspace",
        .timeout_ms = 42,
        .provenance = "static_analysis.zwanzig",
    }, error.RequestTimeout);
    const lint_rules = try zigZwanzigRules(allocator, context, null);
    defer mcp_result.deinitToolResult(allocator, lint_rules);
    try expectResultObjectKind(lint_rules, "command_error");
    try std.testing.expectEqualStrings("zig_zwanzig_rules", lint_rules.structuredContent.?.object.get("tool").?.string);

    const split_error = try zigZlintFix(allocator, context, try testArgs(arena.allocator(), "{\"args\":\"\\\"unterminated\"}"));
    defer mcp_result.deinitToolResult(allocator, split_error);
    try std.testing.expect(split_error.is_error);

    try commands.verify();
    try store.verify();
    try scanner.verify();
}

test "lint adapters refuse fix flags, response files, and outside paths in forwarded arguments" {
    const backing_allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(backing_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var commands = command_runner_fake.FakeCommandRunner.init(backing_allocator);
    defer commands.deinit();
    var store = workspace_store_fake.FakeWorkspaceStore.init(backing_allocator);
    defer store.deinit();
    var scanner = workspace_scanner_fake.FakeWorkspaceScanner.init(backing_allocator);
    defer scanner.deinit();
    var cache = static_cache_fake.FakeStaticCache.init(backing_allocator);
    defer cache.deinit();
    const context = testStaticAdapterContext(&commands, &store, &scanner, &cache);

    const Tool = enum { zlint, zwanzig, zlint_fix, graphs };
    const cases = [_]struct { tool: Tool, args: []const u8, field: []const u8, actual: []const u8, reason: []const u8 }{
        // zig_zlint and zig_zwanzig are read-only tools without an apply gate:
        // a fix flag in args must never reach the backend.
        .{ .tool = .zlint, .args = "{\"path\":\"src\",\"args\":\"--fix\"}", .field = "args", .actual = "--fix", .reason = "source_mutating_flag" },
        .{ .tool = .zlint, .args = "{\"path\":\"src\",\"args\":\"--verbose --fix-dangerously\"}", .field = "args", .actual = "--fix-dangerously", .reason = "source_mutating_flag" },
        .{ .tool = .zwanzig, .args = "{\"path\":\"src\",\"args\":\"--fix\"}", .field = "args", .actual = "--fix", .reason = "source_mutating_flag" },
        .{ .tool = .zlint, .args = "{\"path\":\"src\",\"rules\":\"--fix\"}", .field = "rules", .actual = "--fix", .reason = "rule_list" },
        .{ .tool = .zwanzig, .args = "{\"path\":\"src\",\"rules_do\":\"/etc/passwd\"}", .field = "rules_do", .actual = "/etc/passwd", .reason = "rule_list" },
        .{ .tool = .zwanzig, .args = "{\"path\":\"src\",\"rules_skip\":\"--fix\"}", .field = "rules_skip", .actual = "--fix", .reason = "rule_list" },
        .{ .tool = .zwanzig, .args = "{\"path\":\"src\",\"args\":\"@/tmp/zwanzig.args\"}", .field = "args", .actual = "@/tmp/zwanzig.args", .reason = "response_file" },
        .{ .tool = .zlint, .args = "{\"path\":\"src\",\"args\":\"/etc/passwd\"}", .field = "args", .actual = "/etc/passwd", .reason = "outside_path" },
        .{ .tool = .zlint, .args = "{\"path\":\"src\",\"args\":\"--config /etc/zlint.json\"}", .field = "args", .actual = "--config", .reason = "wrapper_owned_flag" },
        // The fix tool chooses --fix or --fix-dangerously from `dangerous`; args
        // cannot change what the preview showed.
        .{ .tool = .zlint_fix, .args = "{\"path\":\"src\",\"apply\":true,\"args\":\"--fix-dangerously\"}", .field = "args", .actual = "--fix-dangerously", .reason = "source_mutating_flag" },
        .{ .tool = .zlint_fix, .args = "{\"path\":\"src\",\"args\":\"../outside\"}", .field = "args", .actual = "../outside", .reason = "outside_path" },
        // A second dump flag would write graphs where `output` never checked.
        .{ .tool = .graphs, .args = "{\"mode\":\"cfg\",\"path\":\"src/main.zig\",\"output\":\".zigars-cache/graphs\",\"args\":\"--dump-cfg /tmp/out\"}", .field = "args", .actual = "--dump-cfg", .reason = "wrapper_owned_flag" },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s} {s}\n", .{ @tagName(case.tool), case.args });
        const args = try testArgs(arena.allocator(), case.args);
        const rejected = switch (case.tool) {
            .zlint => try zigZlint(allocator, context, args),
            .zwanzig => try zigZwanzig(allocator, context, args),
            .zlint_fix => try zigZlintFix(allocator, context, args),
            .graphs => try zigAnalysisGraphs(allocator, context, args),
        };
        defer mcp_result.deinitToolResult(allocator, rejected);
        try std.testing.expect(rejected.is_error);
        const obj = rejected.structuredContent.?.object;
        try std.testing.expectEqualStrings("argument_error", obj.get("kind").?.string);
        try std.testing.expectEqualStrings("invalid_argument", obj.get("code").?.string);
        try std.testing.expectEqualStrings(case.field, obj.get("field").?.string);
        try std.testing.expectEqualStrings(case.actual, obj.get("actual").?.string);
        try std.testing.expectEqualStrings(case.reason, obj.get("policy_reason").?.string);
    }

    // Nothing ran and nothing was resolved or created for any refused call.
    try std.testing.expectEqual(@as(usize, 0), commands.calls().len);
    try std.testing.expectEqual(@as(usize, 0), store.resolveCalls().len);
    try std.testing.expectEqual(@as(usize, 0), store.ensureDirCalls().len);
    try commands.verify();
    try store.verify();
    try scanner.verify();
}

test "static adapter private error classifiers cover public categories" {
    try std.testing.expectEqualStrings("missing_command_runner", staticErrorCode(error.MissingCommandRunner));
    try std.testing.expectEqualStrings("workspace_path", staticErrorCode(error.PathOutsideWorkspace));
    try std.testing.expectEqualStrings("file_not_found", staticErrorCode(error.FileNotFound));
    try std.testing.expectEqualStrings("timeout", staticErrorCode(error.RequestTimeout));
    try std.testing.expectEqualStrings("output_limit", staticErrorCode(error.OutputLimitExceeded));
    try std.testing.expectEqualStrings("static_analysis_failed", staticErrorCode(error.UnexpectedCall));
    try std.testing.expect(staticErrorRetryable(error.Timeout));
    try std.testing.expect(!staticErrorRetryable(error.FileNotFound));
    try std.testing.expectEqualStrings("configuration", staticErrorCategory(error.MissingCommandRunner));
    try std.testing.expectEqualStrings("Retry with a smaller scope or a larger timeout_ms value.", staticErrorResolution(error.Timeout));

    try std.testing.expectEqualStrings("invalid_request", lintErrorCode(error.InvalidRequest));
    try std.testing.expectEqualStrings("argument", lintErrorCategory(error.InvalidRequest));
    try std.testing.expect(lintErrorRetryable(error.RequestTimeout));
    try std.testing.expect(!lintErrorRetryable(error.InvalidRequest));
    try std.testing.expectEqualStrings("Retry with narrower lint output, a smaller path scope, or backend flags that reduce output.", lintErrorResolution(error.OutputLimitExceeded));

    try std.testing.expectEqualStrings("missing_cache_port", semanticErrorCode(error.MissingCachePort));
    try std.testing.expectEqualStrings("cache", semanticErrorCategory(error.InvalidCache));
    try std.testing.expect(semanticErrorRetryable(error.Timeout));
    try std.testing.expect(semanticErrorRetryable(error.InvalidCache));
    try std.testing.expectEqualStrings("Retry with refresh=true to rebuild the semantic index from workspace sources.", semanticErrorResolution(error.InvalidCache));

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const non_object = try structuredLintValue(std.testing.allocator, allocator, "zig_lint_profile", .{ .string = "plain" });
    defer mcp_result.deinitToolResult(std.testing.allocator, non_object);
    const zwanzig = try structuredZwanzigValue(std.testing.allocator, allocator, "zig_zwanzig_rules", "zig_zwanzig_rules", .{ .object = std.json.ObjectMap.empty });
    defer mcp_result.deinitToolResult(std.testing.allocator, zwanzig);
    const graph = try structuredGraphValue(std.testing.allocator, allocator, .{ .object = std.json.ObjectMap.empty });
    defer mcp_result.deinitToolResult(std.testing.allocator, graph);
}

test "static adapter error result helpers cover tool path lint semantic and export failures" {
    const backing_allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(backing_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var commands = command_runner_fake.FakeCommandRunner.init(backing_allocator);
    defer commands.deinit();
    var store = workspace_store_fake.FakeWorkspaceStore.init(backing_allocator);
    defer store.deinit();
    var scanner = workspace_scanner_fake.FakeWorkspaceScanner.init(backing_allocator);
    defer scanner.deinit();
    var cache = static_cache_fake.FakeStaticCache.init(backing_allocator);
    defer cache.deinit();
    const context = testStaticAdapterContext(&commands, &store, &scanner, &cache);

    try std.testing.expectError(error.OutOfMemory, staticToolError(allocator, "zig_build_graph", "op", "phase", error.OutOfMemory));
    const static_error = try staticToolError(backing_allocator, "zig_build_graph", "op", "phase", error.FileNotFound);
    defer mcp_result.deinitToolResult(backing_allocator, static_error);
    try std.testing.expect(static_error.is_error);
    try std.testing.expectEqualStrings("file_not_found", static_error.structuredContent.?.object.get("code").?.string);

    const path_error = try staticPathError(backing_allocator, context, "zig_file_owner", "../out.zig", error.PathOutsideWorkspace);
    defer mcp_result.deinitToolResult(backing_allocator, path_error);
    try std.testing.expectEqualStrings("workspace_path_error", path_error.structuredContent.?.object.get("kind").?.string);
    const generic_path = try staticPathError(backing_allocator, context, "zig_file_owner", "src/main.zig", error.UnexpectedCall);
    defer mcp_result.deinitToolResult(backing_allocator, generic_path);
    try std.testing.expectEqualStrings("static_analysis_failed", generic_path.structuredContent.?.object.get("code").?.string);

    try std.testing.expectError(error.OutOfMemory, semanticToolError(allocator, "zig_semantic_query", "op", "phase", error.OutOfMemory));
    const semantic_error = try semanticToolError(backing_allocator, "zig_semantic_query", "op", "phase", error.InvalidCache);
    defer mcp_result.deinitToolResult(backing_allocator, semantic_error);
    try std.testing.expectEqualStrings("invalid_semantic_cache", semantic_error.structuredContent.?.object.get("code").?.string);

    try std.testing.expectError(error.OutOfMemory, lintToolError(allocator, context, "zig_zwanzig", ".", "op", "phase", error.OutOfMemory));
    const lint_path = try lintToolError(backing_allocator, context, "zig_zwanzig", "../out", "op", "phase", error.PathOutsideWorkspace);
    defer mcp_result.deinitToolResult(backing_allocator, lint_path);
    try std.testing.expectEqualStrings("workspace_path_error", lint_path.structuredContent.?.object.get("kind").?.string);
    const lint_invalid = try lintToolError(backing_allocator, context, "zig_zwanzig", "src", "op", "phase", error.InvalidRequest);
    defer mcp_result.deinitToolResult(backing_allocator, lint_invalid);
    try std.testing.expectEqualStrings("argument_error", lint_invalid.structuredContent.?.object.get("kind").?.string);
    const lint_generic = try lintToolError(backing_allocator, context, "zig_zwanzig", "src", "op", "phase", error.StreamTooLong);
    defer mcp_result.deinitToolResult(backing_allocator, lint_generic);
    try std.testing.expectEqualStrings("output_limit", lint_generic.structuredContent.?.object.get("code").?.string);

    try std.testing.expectError(error.OutOfMemory, splitToolArgsError(allocator, "zig_zlint_fix", "args", "--x", error.OutOfMemory));
    const split_generic = try splitToolArgsError(backing_allocator, "zig_zlint_fix", "args", "--x", error.UnexpectedCall);
    defer mcp_result.deinitToolResult(backing_allocator, split_generic);
    try std.testing.expectEqualStrings("argument_parse_failed", split_generic.structuredContent.?.object.get("code").?.string);

    try std.testing.expectError(error.OutOfMemory, exportError(allocator, context, "zig_code_index_export", "out.json", error.OutOfMemory));
    const export_path = try exportError(backing_allocator, context, "zig_code_index_export", "../out.json", error.PathOutsideWorkspace);
    defer mcp_result.deinitToolResult(backing_allocator, export_path);
    try std.testing.expectEqualStrings("workspace_path_error", export_path.structuredContent.?.object.get("kind").?.string);
    const export_generic = try exportError(backing_allocator, context, "zig_code_index_export", "out.json", error.MissingCachePort);
    defer mcp_result.deinitToolResult(backing_allocator, export_generic);
    try std.testing.expectEqualStrings("missing_cache_port", export_generic.structuredContent.?.object.get("code").?.string);
}

test "static adapter JSON value helpers include skipped files and metadata fallbacks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var graph_imports = [_]workspace_scans.ImportEdge{.{ .import = "std" }};
    var graph_files = [_]workspace_scans.ImportFile{.{
        .file = "src/main.zig",
        .imports = graph_imports[0..],
    }};
    var graph_skipped = [_]workspace_scans.SkippedFile{.{ .path = "src/bad.zig", .error_name = "AccessDenied" }};
    const graph = workspace_scans.ImportGraphResult{
        .files = graph_files[0..],
        .skipped_files = graph_skipped[0..],
    };
    const graph_value = try importGraphJsonValue(allocator, graph);
    try std.testing.expectEqual(@as(usize, 1), graph_value.object.get("skipped_files").?.array.items.len);
    try std.testing.expectEqual(@as(i64, 1), graph_value.object.get("skipped_file_count").?.integer);

    const unknown_contract = contractFor("zig_unknown_tool");
    try std.testing.expect(unknown_contract == null);
    const custom_contract = Contract{
        .tool = "custom",
        .analysis_kind = "kind",
        .capability_tier = "tier",
        .confidence = "low",
        .confidence_class = "class",
        .source_coverage = "coverage",
        .limitations = &.{},
        .verify_with = &.{},
    };
    const cross_check = try crossCheckValue(allocator, custom_contract);
    try std.testing.expect(cross_check.object.get("primary").? == .null);
}

test "static adapter argument and findings validators cover edge cases" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const parsed = try splitArgs(allocator, " --one \"two words\" 'three four' escaped\\ value ");
    try std.testing.expectEqual(@as(usize, 4), parsed.len);
    try std.testing.expectEqualStrings("--one", parsed[0]);
    try std.testing.expectEqualStrings("two words", parsed[1]);
    try std.testing.expectEqualStrings("three four", parsed[2]);
    try std.testing.expectEqualStrings("escaped value", parsed[3]);
    try std.testing.expectError(error.InvalidArguments, splitArgs(allocator, "unterminated\\"));

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1000 });
    const copied = try splitArgs(failing.allocator(), "a b");
    defer freeArgList(failing.allocator(), copied);
    try std.testing.expectEqual(@as(usize, 2), copied.len);
    try std.testing.expectEqualStrings("a", copied[0]);

    var fail_index: usize = 0;
    while (fail_index < 8) : (fail_index += 1) {
        var fail_list_append = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        if (splitArgs(fail_list_append.allocator(), "a b")) |args| {
            freeArgList(fail_list_append.allocator(), args);
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }

    try std.testing.expect((try validateFindingsArgument(allocator, null, "zlint_findings")) == null);
    try std.testing.expect((try validateFindingsArgument(allocator, try testArgs(allocator, "{\"zlint_findings\":\"   \\n \"}"), "zlint_findings")) == null);
    try std.testing.expect((try validateFindingsArgument(allocator, try testArgs(allocator, "{\"zlint_findings\":\"[]\"}"), "zlint_findings")) == null);
    const invalid = try validateFindingsArgument(std.testing.allocator, try testArgs(allocator, "{\"zlint_findings\":\"not json\"}"), "zlint_findings");
    defer if (invalid) |result| mcp_result.deinitToolResult(std.testing.allocator, result);
    try std.testing.expect(invalid != null);
    try std.testing.expect(invalid.?.is_error);
}

test "static adapter public error branches preserve structured failures" {
    const backing_allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(backing_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var commands = command_runner_fake.FakeCommandRunner.init(backing_allocator);
    defer commands.deinit();
    var store = workspace_store_fake.FakeWorkspaceStore.init(backing_allocator);
    defer store.deinit();
    var scanner = workspace_scanner_fake.FakeWorkspaceScanner.init(backing_allocator);
    defer scanner.deinit();
    var cache = static_cache_fake.FakeStaticCache.init(backing_allocator);
    defer cache.deinit();
    const context = testStaticAdapterContext(&commands, &store, &scanner, &cache);

    const triage_args_error = try zigTestFailureTriage(backing_allocator, context, try testArgs(allocator, "{\"args\":\"\\\"unterminated\"}"));
    defer mcp_result.deinitToolResult(backing_allocator, triage_args_error);
    try std.testing.expectEqualStrings("argument_error", triage_args_error.structuredContent.?.object.get("kind").?.string);

    try store.expectResolveError(.{ .path = "../bad.zig", .provenance = "static_analysis.test_failure_triage" }, error.PathOutsideWorkspace);
    const triage_path_error = try zigTestFailureTriage(backing_allocator, context, try testArgs(allocator, "{\"file\":\"../bad.zig\"}"));
    defer mcp_result.deinitToolResult(backing_allocator, triage_path_error);
    try std.testing.expectEqualStrings("workspace_path_error", triage_path_error.structuredContent.?.object.get("kind").?.string);

    var no_runner_context = context;
    no_runner_context.command_runner = null;
    const triage_backend_error = try zigTestFailureTriage(backing_allocator, no_runner_context, try testArgs(allocator, "{}"));
    defer mcp_result.deinitToolResult(backing_allocator, triage_backend_error);
    try std.testing.expectEqualStrings("missing_command_runner", triage_backend_error.structuredContent.?.object.get("code").?.string);
    // Without file the tool runs `zig build test`, which has no standard
    // filter option: a filter is refused rather than silently dropped.
    const triage_filter_error = try zigTestFailureTriage(backing_allocator, no_runner_context, try testArgs(allocator, "{\"filter\":\"unit\"}"));
    defer mcp_result.deinitToolResult(backing_allocator, triage_filter_error);
    try std.testing.expectEqualStrings("invalid_argument", triage_filter_error.structuredContent.?.object.get("code").?.string);
    try std.testing.expectEqualStrings("filter", triage_filter_error.structuredContent.?.object.get("field").?.string);

    var failing = std.testing.FailingAllocator.init(backing_allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, zigApiCheckGit(failing.allocator(), context, try testArgs(allocator,
        \\{"before":"pub fn old() void {}","after":"pub fn new() void {}"}
    )));

    const analysis_mode_error = try zigAnalysisGraphs(backing_allocator, context, try testArgs(allocator, "{\"mode\":\"raw-flag\",\"path\":\"src/main.zig\",\"output\":\"graphs\"}"));
    defer mcp_result.deinitToolResult(backing_allocator, analysis_mode_error);
    try std.testing.expectEqualStrings("argument_error", analysis_mode_error.structuredContent.?.object.get("kind").?.string);

    try store.expectResolveError(.{ .path = "src/main.zig", .provenance = "static_analysis.zwanzig_graph_path" }, error.FileNotFound);
    const analysis_resolve_error = try zigAnalysisGraphs(backing_allocator, context, try testArgs(allocator, "{\"mode\":\"cfg\",\"path\":\"src/main.zig\",\"output\":\"graphs\"}"));
    defer mcp_result.deinitToolResult(backing_allocator, analysis_resolve_error);
    try std.testing.expectEqualStrings("file_not_found", analysis_resolve_error.structuredContent.?.object.get("code").?.string);

    // A graph directory outside the artifact roots needs apply=true, and
    // `.git/` is refused even with it; neither reaches zwanzig.
    try store.expectResolve(.{ .path = "src/main.zig", .provenance = "static_analysis.zwanzig_graph_path" }, "/workspace/src/main.zig");
    try store.expectResolve(.{ .path = "graphs", .for_output = true, .provenance = "static_analysis.zwanzig_graph_output" }, "/workspace/graphs");
    const analysis_requires_apply = try zigAnalysisGraphs(backing_allocator, context, try testArgs(allocator, "{\"mode\":\"cfg\",\"path\":\"src/main.zig\",\"output\":\"graphs\"}"));
    defer mcp_result.deinitToolResult(backing_allocator, analysis_requires_apply);
    try std.testing.expectEqualStrings("artifact_output_requires_apply", analysis_requires_apply.structuredContent.?.object.get("code").?.string);
    try store.expectResolve(.{ .path = "src/main.zig", .provenance = "static_analysis.zwanzig_graph_path" }, "/workspace/src/main.zig");
    try store.expectResolve(.{ .path = ".git/graphs", .for_output = true, .provenance = "static_analysis.zwanzig_graph_output" }, "/workspace/.git/graphs");
    const analysis_git = try zigAnalysisGraphs(backing_allocator, context, try testArgs(allocator, "{\"mode\":\"cfg\",\"path\":\"src/main.zig\",\"output\":\".git/graphs\",\"apply\":true}"));
    defer mcp_result.deinitToolResult(backing_allocator, analysis_git);
    try std.testing.expectEqualStrings("protected_source_path", analysis_git.structuredContent.?.object.get("code").?.string);

    try store.expectResolve(.{ .path = "src/main.zig", .provenance = "static_analysis.zwanzig_graph_path" }, "/workspace/src/main.zig");
    try store.expectResolve(.{ .path = ".zigars-cache/graphs", .for_output = true, .provenance = "static_analysis.zwanzig_graph_output" }, "/workspace/.zigars-cache/graphs");
    try store.expectEnsureDir(.{ .path = ".zigars-cache/graphs", .provenance = "static_analysis.zwanzig_graph_output" }, .{ .created_or_existing = true });
    try commands.expectRun(.{
        .argv = &.{ "zwanzig-test", "--dump-cfg", "/workspace/.zigars-cache/graphs", "/workspace/src/main.zig" },
        .cwd = "/workspace",
        .timeout_ms = 42,
        .provenance = "static_analysis.zwanzig_graph",
    }, .{ .exit_code = 1, .stderr = "graph failed\n" });
    const analysis_backend_error = try zigAnalysisGraphs(backing_allocator, context, try testArgs(allocator, "{\"mode\":\"cfg\",\"path\":\"src/main.zig\",\"output\":\".zigars-cache/graphs\"}"));
    defer mcp_result.deinitToolResult(backing_allocator, analysis_backend_error);
    try std.testing.expect(analysis_backend_error.is_error);
    try std.testing.expectEqualStrings("zwanzig_graph_command_failed", analysis_backend_error.structuredContent.?.object.get("code").?.string);

    const semantic_query_error = try zigSemanticQuery(backing_allocator, no_runnerContextWithCache(context), try testArgs(allocator, "{\"query\":\"main\"}"));
    defer mcp_result.deinitToolResult(backing_allocator, semantic_query_error);
    try std.testing.expectEqualStrings("missing_cache_port", semantic_query_error.structuredContent.?.object.get("code").?.string);

    const semantic_decl_error = try zigSemanticDecl(backing_allocator, no_runnerContextWithCache(context), try testArgs(allocator, "{\"symbol\":\"main\"}"));
    defer mcp_result.deinitToolResult(backing_allocator, semantic_decl_error);
    try std.testing.expectEqualStrings("missing_cache_port", semantic_decl_error.structuredContent.?.object.get("code").?.string);

    try scanner.expectScanError(.{ .max_files = null, .provenance = "static_analysis.semantic_refs" }, error.RequestTimeout);
    const refs_error = try zigSemanticRefs(backing_allocator, context, try testArgs(allocator, "{\"symbol\":\"main\"}"));
    defer mcp_result.deinitToolResult(backing_allocator, refs_error);
    try std.testing.expectEqualStrings("timeout", refs_error.structuredContent.?.object.get("code").?.string);

    const fusion_error = try zigStaticFusion(backing_allocator, no_runnerContextWithCache(context), try testArgs(allocator, "{\"query\":\"main\"}"));
    defer mcp_result.deinitToolResult(backing_allocator, fusion_error);
    try std.testing.expectEqualStrings("missing_cache_port", fusion_error.structuredContent.?.object.get("code").?.string);

    try store.expectResolveError(.{ .path = "src", .provenance = "static_analysis.zlint_path" }, error.PathOutsideWorkspace);
    const zlint_error = try zigZlint(backing_allocator, context, try testArgs(allocator, "{\"path\":\"src\"}"));
    defer mcp_result.deinitToolResult(backing_allocator, zlint_error);
    try std.testing.expectEqualStrings("workspace_path_error", zlint_error.structuredContent.?.object.get("kind").?.string);

    try commands.expectRunError(.{
        .argv = &.{ "zlint-test", "--help" },
        .cwd = "/workspace",
        .timeout_ms = 42,
        .provenance = "static_analysis.zlint_rules_help",
    }, error.StreamTooLong);
    const zlint_rules_error = try zigZlintRules(backing_allocator, context, null);
    defer mcp_result.deinitToolResult(backing_allocator, zlint_rules_error);
    try expectResultObjectKind(zlint_rules_error, "backend_error");

    // A ZLint run the client cancelled is not a ZLint fault.
    try commands.expectRunError(.{
        .argv = &.{ "zlint-test", "--help" },
        .cwd = "/workspace",
        .timeout_ms = 42,
        .provenance = "static_analysis.zlint_rules_help",
    }, error.Cancelled);
    const zlint_rules_cancelled = try zigZlintRules(backing_allocator, context, null);
    defer mcp_result.deinitToolResult(backing_allocator, zlint_rules_cancelled);
    try std.testing.expect(zlint_rules_cancelled.is_error);
    try expectResultObjectKind(zlint_rules_cancelled, "cancelled");
    try std.testing.expectEqualStrings("zig_zlint_rules", zlint_rules_cancelled.structuredContent.?.object.get("tool").?.string);
    try std.testing.expectEqualStrings("cancelled", zlint_rules_cancelled.structuredContent.?.object.get("error_kind").?.string);

    const zlint_rules_missing_runner = try zigZlintRules(backing_allocator, no_runner_context, null);
    defer mcp_result.deinitToolResult(backing_allocator, zlint_rules_missing_runner);
    try std.testing.expectEqualStrings("missing_command_runner", zlint_rules_missing_runner.structuredContent.?.object.get("code").?.string);

    try store.expectResolveError(.{ .path = "src/main.zig", .provenance = "static_analysis.zlint_fix_path" }, error.InvalidRequest);
    const zlint_fix_error = try zigZlintFix(backing_allocator, context, try testArgs(allocator, "{\"path\":\"src/main.zig\"}"));
    defer mcp_result.deinitToolResult(backing_allocator, zlint_fix_error);
    try std.testing.expectEqualStrings("argument_error", zlint_fix_error.structuredContent.?.object.get("kind").?.string);

    try store.expectResolveError(.{ .path = "src", .provenance = "static_analysis.zwanzig_path" }, error.FileNotFound);
    const zwanzig_error = try zigZwanzig(backing_allocator, context, try testArgs(allocator, "{\"path\":\"src\"}"));
    defer mcp_result.deinitToolResult(backing_allocator, zwanzig_error);
    try std.testing.expectEqualStrings("file_not_found", zwanzig_error.structuredContent.?.object.get("code").?.string);

    try store.verify();
    try scanner.verify();
    try commands.verify();
}

/// Creates test static adapter context from the ports required by the adapter.
fn testStaticAdapterContext(
    commands: *command_runner_fake.FakeCommandRunner,
    store: *workspace_store_fake.FakeWorkspaceStore,
    scanner: *workspace_scanner_fake.FakeWorkspaceScanner,
    cache: *static_cache_fake.FakeStaticCache,
) app_context.StaticAnalysisContext {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return .{
        .workspace = .{ .root = "/workspace", .cache_root = "/workspace/.zigars-cache" },
        .tool_paths = .{ .zig = "zig-test", .zlint = "zlint-test", .zwanzig = "zwanzig-test" },
        .timeouts = .{ .command_ms = 42 },
        .command_runner = commands.port(),
        .workspace_store = store.port(),
        .workspace_scanner = scanner.port(),
        .semantic_index_cache = cache.port(),
    };
}

/// Creates no runner context with cache from the ports required by the adapter.
fn no_runnerContextWithCache(context: app_context.StaticAnalysisContext) app_context.StaticAnalysisContext {
    var copy = context;
    copy.semantic_index_cache = null;
    return copy;
}

/// Parses test args from MCP JSON arguments.
fn testArgs(allocator: std.mem.Allocator, text: []const u8) !std.json.Value {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
    return parsed.value;
}

/// Frees argv strings allocated while splitting command arguments.
fn freeArgList(allocator: std.mem.Allocator, args: []const []const u8) void {
    for (args) |arg| allocator.free(arg);
    allocator.free(args);
}

/// Asserts result object kind in adapter tests.
fn expectResultObjectKind(result: mcp.tools.ToolResult, expected_kind: []const u8) !void {
    const structured = result.structuredContent orelse return error.MissingStructuredContent;
    try std.testing.expect(structured == .object);
    const kind = structured.object.get("kind") orelse return error.MissingKind;
    try std.testing.expect(kind == .string);
    try std.testing.expectEqualStrings(expected_kind, kind.string);
}

/// Asserts result has metadata in adapter tests.
fn expectResultHasMetadata(result: mcp.tools.ToolResult) !void {
    const structured = result.structuredContent orelse return error.MissingStructuredContent;
    try std.testing.expect(structured == .object);
    try std.testing.expect(structured.object.get("analysis_kind") != null);
    try std.testing.expect(structured.object.get("capability_tier") != null);
    try std.testing.expect(structured.object.get("confidence") != null);
}

/// Asserts build graph reads in adapter tests.
fn expectBuildGraphReads(store: *workspace_store_fake.FakeWorkspaceStore) !void {
    try store.expectRead(.{ .path = "build.zig", .max_bytes = project_values.default_build_read_limit, .provenance = "static_analysis.build_graph" },
        \\const exe = b.addExecutable(.{ .name = "demo", .root_source_file = b.path("src/main.zig") });
        \\const mod = b.addModule("core", .{ .root_source_file = b.path("src/lib.zig") });
        \\exe.root_module.addImport("dep", mod);
        \\const tests = b.addTest(.{ .root_source_file = b.path("src/main_test.zig") });
        \\const step = b.step("check", "Run checks");
    );
    try store.expectRead(.{ .path = "build.zig.zon", .max_bytes = project_values.default_build_read_limit, .provenance = "static_analysis.build_graph" },
        \\.{
        \\    .dependencies = .{
        \\        .dep = .{ .url = "https://example.invalid/dep.tar.gz", .hash = "abc" },
        \\    },
        \\    .paths = .{ "build.zig", "src" },
        \\}
    );
}

/// Asserts build options read in adapter tests.
fn expectBuildOptionsRead(store: *workspace_store_fake.FakeWorkspaceStore) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    try store.expectRead(.{ .path = "build.zig", .max_bytes = project_values.default_build_read_limit, .provenance = "static_analysis.build_options" },
        \\const target = b.standardTargetOptions(.{});
        \\const optimize = b.standardOptimizeOption(.{});
        \\const feature = b.option(bool, "feature", "Enable feature") orelse false;
        \\_ = target;
        \\_ = optimize;
        \\_ = feature;
    );
}

/// Asserts dependency inspect in adapter tests.
fn expectDependencyInspect(store: *workspace_store_fake.FakeWorkspaceStore) !void {
    try store.expectRead(.{ .path = "build.zig.zon", .max_bytes = project_values.default_build_read_limit, .provenance = "static_analysis.dependency_inspect" },
        \\.{
        \\    .dependencies = .{
        \\        .dep = .{ .url = "https://example.invalid/dep.tar.gz", .hash = "abc" },
        \\    },
        \\}
    );
    try store.expectResolve(.{ .path = "zig-pkg", .provenance = "static_analysis.cache_path_status" }, "/workspace/zig-pkg");
    try store.expectExists(.{ .path = "zig-pkg", .provenance = "static_analysis.cache_path_status" }, .{ .exists = true, .kind = .directory });
}
