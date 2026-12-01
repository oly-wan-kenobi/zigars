//! Binds manifest tool metadata to concrete adapter functions and runtime context projections.
const std = @import("std");
const mcp = @import("mcp");

const app_context = @import("../../app/context.zig");
const handler_refs = @import("handler_refs.zig");
const manifest = @import("../../manifest/mod.zig");
const mcp_errors = @import("errors.zig");
const mcp_result = @import("result.zig");
const meta_tools = @import("meta_tools.zig");
const patch_sessions = @import("../../app/usecases/editing/patch_sessions.zig");
const registry = @import("registry.zig");

/// Local namespace for tool adapter modules selected by manifest handler ids.
const mcp_tools = struct {
    pub const artifacts = @import("tools/artifacts.zig");
    pub const core = @import("tools/core.zig");
    pub const dependencies = @import("tools/dependencies.zig");
    pub const diagnostics = @import("tools/diagnostics.zig");
    pub const discovery = @import("tools/discovery.zig");
    pub const environment = @import("tools/environment.zig");
    pub const observability = @import("tools/runtime_metrics.zig");
    pub const performance = @import("tools/performance.zig");
    pub const profiling = @import("tools/profiling.zig");
    pub const project_intelligence = @import("tools/project_intelligence.zig");
    pub const release = @import("tools/release.zig");
    pub const result_shape = @import("tools/result_shape.zig");
    pub const runtime_ux = @import("tools/runtime_ux.zig");
    pub const static_analysis = @import("tools/static_analysis.zig");
    pub const static_source_summary = @import("tools/static_source_summary.zig");
    pub const transactional_editing = @import("tools/transactional_editing.zig");
    pub const zls = @import("tools/zls.zig");
};

/// Returns the MCP handler callback for a manifest tool id and runtime bridge.
pub fn handlerFor(
    comptime id: manifest.ToolId,
    comptime RuntimePtr: type,
    comptime RuntimePorts: type,
    comptime RuntimePortOptions: type,
) registry.ToolHandler(RuntimePtr) {
    return handler(@tagName(id), handler_refs.handlerFor(id), RuntimePtr, RuntimePorts, RuntimePortOptions);
}

/// Returns an MCP callback that invokes a typed tool adapter handler.
/// The per-module `RuntimePortOptions` literal encodes that module's runtime
/// policy: `workspace_read_resolution` (.input resolves the user-supplied path;
/// .output resolves write/generated targets), `record_command_observability`
/// (whether calls feed latency/metrics), and read-byte limits. These choices
/// are deliberate per tool family, not defaults.
fn handler(
    comptime tool_name: []const u8,
    comptime ref: handler_refs.HandlerRef,
    comptime RuntimePtr: type,
    comptime RuntimePorts: type,
    comptime RuntimePortOptions: type,
) registry.ToolHandler(RuntimePtr) {
    // Translate internal outcomes into protocol-facing responses without leaking internal details.
    return switch (ref.module) {
        .discovery => adapterHandler(mcp_tools.discovery, tool_name, ref.name, RuntimePtr, RuntimePorts, RuntimePortOptions, .{}),
        .artifacts => adapterHandler(mcp_tools.artifacts, tool_name, ref.name, RuntimePtr, RuntimePorts, RuntimePortOptions, .{ .workspace_read_resolution = .input }),
        .core => adapterHandler(mcp_tools.core, tool_name, ref.name, RuntimePtr, RuntimePorts, RuntimePortOptions, coreOptions(RuntimePortOptions, ref.name)),
        .edit_zls => adapterHandler(mcp_tools.zls, tool_name, ref.name, RuntimePtr, RuntimePorts, RuntimePortOptions, .{ .workspace_read_resolution = .input, .record_command_observability = true }),
        .edit_zls_diagnostics => adapterHandler(mcp_tools.zls, tool_name, ref.name, RuntimePtr, RuntimePorts, RuntimePortOptions, .{ .workspace_read_resolution = .input, .record_command_observability = true }),
        .observability => adapterHandler(mcp_tools.observability, tool_name, ref.name, RuntimePtr, RuntimePorts, RuntimePortOptions, .{}),
        .result_shape => adapterHandler(mcp_tools.result_shape, tool_name, ref.name, RuntimePtr, RuntimePorts, RuntimePortOptions, .{}),
        .transactional_editing => adapterHandler(mcp_tools.transactional_editing, tool_name, ref.name, RuntimePtr, RuntimePorts, RuntimePortOptions, .{ .workspace_read_resolution = .output, .default_read_limit = patch_sessions.max_session_file_bytes }),

        .adoption => adapterHandler(mcp_tools.environment, tool_name, ref.name, RuntimePtr, RuntimePorts, RuntimePortOptions, .{ .record_command_observability = true }),
        .agent => adapterHandler(mcp_tools.project_intelligence, tool_name, ref.name, RuntimePtr, RuntimePorts, RuntimePortOptions, .{ .workspace_read_resolution = .input }),
        .ci => adapterHandler(mcp_tools.release, tool_name, ref.name, RuntimePtr, RuntimePorts, RuntimePortOptions, .{ .record_command_observability = true }),
        .diagnostics => adapterHandler(mcp_tools.diagnostics, tool_name, ref.name, RuntimePtr, RuntimePorts, RuntimePortOptions, .{ .record_command_observability = true }),
        .docs => adapterHandler(mcp_tools.release, tool_name, ref.name, RuntimePtr, RuntimePorts, RuntimePortOptions, .{ .workspace_read_resolution = .input }),
        .environment_profiles => adapterHandler(mcp_tools.environment, tool_name, ref.name, RuntimePtr, RuntimePorts, RuntimePortOptions, .{ .record_command_observability = true }),
        .performance => adapterHandler(mcp_tools.performance, tool_name, ref.name, RuntimePtr, RuntimePorts, RuntimePortOptions, .{ .record_command_observability = true }),
        .phase6 => adapterHandler(migrated_phase6, tool_name, ref.name, RuntimePtr, RuntimePorts, RuntimePortOptions, .{ .record_command_observability = true }),
        .profiling => adapterHandler(mcp_tools.profiling, tool_name, ref.name, RuntimePtr, RuntimePorts, RuntimePortOptions, .{}),
        .release_drift => adapterHandler(mcp_tools.release, tool_name, ref.name, RuntimePtr, RuntimePorts, RuntimePortOptions, .{ .record_command_observability = true }),
        .runtime_ux => adapterHandler(mcp_tools.runtime_ux, tool_name, ref.name, RuntimePtr, RuntimePorts, RuntimePortOptions, runtimeUxOptions(RuntimePortOptions, ref.name)),
        .static_analysis => adapterHandler(migrated_static_analysis, tool_name, ref.name, RuntimePtr, RuntimePorts, RuntimePortOptions, .{ .workspace_read_resolution = .input }),
        .trust => adapterHandler(mcp_tools.environment, tool_name, ref.name, RuntimePtr, RuntimePorts, RuntimePortOptions, .{ .record_command_observability = true }),
        .validation_workflows => adapterHandler(mcp_tools.project_intelligence, tool_name, ref.name, RuntimePtr, RuntimePorts, RuntimePortOptions, .{ .workspace_read_resolution = .input }),
        .zwanzig => adapterHandler(mcp_tools.static_analysis, tool_name, ref.name, RuntimePtr, RuntimePorts, RuntimePortOptions, .{ .workspace_read_resolution = .input }),
        .meta => metaHandler(ref.name, RuntimePtr, RuntimePorts, RuntimePortOptions),
    };
}

/// Returns a meta-tool handler (src/adapters/mcp/meta_tools.zig). The
/// `zigars_tool_call` dispatch table resolves each tool it may run through
/// `handlerFor` with the same runtime types registration uses, so a
/// meta-dispatched call reuses the registered tool's handler instance: the
/// same context projection, timeout options, and error envelopes, with no
/// second instantiation of any handler.
fn metaHandler(
    comptime name: []const u8,
    comptime RuntimePtr: type,
    comptime RuntimePorts: type,
    comptime RuntimePortOptions: type,
) registry.ToolHandler(RuntimePtr) {
    if (comptime std.mem.eql(u8, name, "zigarsToolSearch")) return meta_tools.searchHandler(RuntimePtr);
    if (comptime std.mem.eql(u8, name, "zigarsToolCall")) return meta_tools.callHandler(RuntimePtr, struct {
        /// Resolves the registered handler for a tool the meta-call may run.
        pub fn resolve(comptime id: manifest.ToolId) registry.ToolHandler(RuntimePtr) {
            return handlerFor(id, RuntimePtr, RuntimePorts, RuntimePortOptions);
        }
    });
    @compileError("unknown meta-tool handler " ++ name);
}

/// Adapts two- or three-parameter tool helpers to the MCP callback signature.
/// Helper arity selects the calling convention: a two-parameter helper takes
/// only (allocator, args) and ignores the runtime; a three-parameter helper
/// also receives a typed app context synthesized from the runtime ports. The
/// context type is read from the helper's own signature via reflection.
fn adapterHandler(
    comptime module: type,
    comptime tool_name: []const u8,
    comptime name: []const u8,
    comptime RuntimePtr: type,
    comptime RuntimePorts: type,
    comptime RuntimePortOptions: type,
    comptime options: RuntimePortOptions,
) registry.ToolHandler(RuntimePtr) {
    const adapter_fn = @field(module, name);
    const info = @typeInfo(@TypeOf(adapter_fn)).@"fn";
    if (info.param_types.len == 2) {
        return struct {
            /// Bridges the typed helper into the callback signature expected by the MCP adapter.
            fn call(_: RuntimePtr, allocator: std.mem.Allocator, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
                return adapter_fn(allocator, args);
            }
        }.call;
    }

    // Three-parameter adapters receive a typed app context synthesized from runtime ports.
    const ContextType = info.param_types[1].?;
    const runtime_options = comptime withToolTimeout(RuntimePortOptions, options, tool_name);
    return struct {
        /// Bridges the typed helper into the callback signature expected by the MCP adapter.
        fn call(app: RuntimePtr, allocator: std.mem.Allocator, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
            var runtime_ports = RuntimePorts.init(app, runtime_options);
            runtime_ports.refreshDerivedPorts();
            const context = buildContext(ContextType, &runtime_ports) catch |err| {
                return contextError(ContextType, allocator, tool_name, err);
            };
            return adapter_fn(allocator, context, args);
        }
    }.call;
}

/// Adds the tool's manifest default timeout (long-running tools) to the
/// per-module runtime port options, so its context and command runner default
/// to that timeout instead of the server `--timeout-ms`.
/// Options types without that field (test fixtures) and names that are not
/// manifest tools are passed through unchanged.
fn withToolTimeout(comptime RuntimePortOptions: type, comptime options: RuntimePortOptions, comptime tool_name: []const u8) RuntimePortOptions {
    // Registration instantiates every handler in one comptime evaluation, so
    // the manifest lookups below need more than the default branch quota.
    @setEvalBranchQuota(1_000_000);
    if (!@hasField(RuntimePortOptions, "tool_default_timeout_ms")) return options;
    if (!@hasField(manifest.ToolId, tool_name)) return options;
    var result = options;
    result.tool_default_timeout_ms = manifest.defaultTimeoutMsFor(@field(manifest.ToolId, tool_name));
    return result;
}

test "tool timeout options follow the manifest timeout class" {
    const Options = struct { tool_default_timeout_ms: ?i64 = null, other: bool = false };
    const build = comptime withToolTimeout(Options, .{ .other = true }, "zig_build");
    try std.testing.expectEqual(@as(?i64, 300_000), build.tool_default_timeout_ms);
    try std.testing.expect(build.other);
    const check = comptime withToolTimeout(Options, .{}, "zig_check");
    try std.testing.expect(check.tool_default_timeout_ms == null);
    const fixture = comptime withToolTimeout(Options, .{}, "not_a_manifest_tool");
    try std.testing.expect(fixture.tool_default_timeout_ms == null);
    const Bare = struct { other: bool = false };
    const bare = comptime withToolTimeout(Bare, .{ .other = true }, "zig_build");
    try std.testing.expect(bare.other);
}

/// Projects runtime ports into the context type required by a tool handler.
fn buildContext(comptime ContextType: type, runtime_ports: anytype) app_context.ContextError!ContextType {
    // Construct this value in a single path so required fields cannot drift.
    if (ContextType == app_context.Context) return runtime_ports.context();
    if (ContextType == app_context.AdoptionContext) return runtime_ports.adoptionContext();
    if (ContextType == app_context.ArtifactContext) return runtime_ports.artifactContext();
    if (ContextType == app_context.CoreCommandContext) return runtime_ports.coreContext();
    if (ContextType == app_context.DiagnosticsContext) return runtime_ports.diagnosticsContext();
    if (ContextType == app_context.EnvironmentContext) return runtime_ports.environmentContext();
    if (ContextType == app_context.PerformanceContext) return runtime_ports.performanceContext();
    if (ContextType == app_context.ProfilingContext) return runtime_ports.profilingContext();
    if (ContextType == app_context.ProjectIntelligenceContext) return runtime_ports.projectIntelligenceContext();
    if (ContextType == app_context.ObservabilityContext) return runtime_ports.observabilityContext();
    if (ContextType == app_context.ReleaseDocsContext) return runtime_ports.releaseDocsContext();
    if (ContextType == app_context.ReleaseWorkflowContext) return runtime_ports.releaseWorkflowContext();
    if (ContextType == app_context.RuntimeUxContext) return runtime_ports.runtimeUxContext();
    if (ContextType == app_context.StaticAnalysisContext) return runtime_ports.context().staticAnalysis();
    if (ContextType == app_context.TrustContext) return runtime_ports.trustContext();
    @compileError("unsupported MCP adapter context type");
}

/// Maps runtime context construction failures to structured MCP tool errors.
fn contextError(
    comptime ContextType: type,
    allocator: std.mem.Allocator,
    tool_name: []const u8,
    err: anyerror,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Context bootstrap failures are normalized into structured MCP errors for clients.
    return mcp_errors.fromError(allocator, .{
        .tool = tool_name,
        .operation = contextOperation(ContextType),
        .phase = "build_app_context",
        .code = contextCode(ContextType),
        .category = "configuration",
        .resolution = contextResolution(ContextType),
    }, err);
}

/// Returns the operation label used when a context projection fails.
fn contextOperation(comptime ContextType: type) []const u8 {
    // Derive context values from one source so audit and response metadata do not diverge.
    if (ContextType == app_context.Context) return "app_context";
    if (ContextType == app_context.AdoptionContext) return "adoption_context";
    if (ContextType == app_context.ArtifactContext) return "artifact_context";
    if (ContextType == app_context.CoreCommandContext) return "core_command_context";
    if (ContextType == app_context.DiagnosticsContext) return "diagnostics_context";
    if (ContextType == app_context.EnvironmentContext) return "environment_context";
    if (ContextType == app_context.PerformanceContext) return "performance_context";
    if (ContextType == app_context.ProfilingContext) return "profiling_context";
    if (ContextType == app_context.ProjectIntelligenceContext) return "project_intelligence_context";
    if (ContextType == app_context.ObservabilityContext) return "observability_context";
    if (ContextType == app_context.ReleaseDocsContext) return "release_docs_context";
    if (ContextType == app_context.ReleaseWorkflowContext) return "release_workflow_context";
    if (ContextType == app_context.RuntimeUxContext) return "runtime_ux_context";
    if (ContextType == app_context.StaticAnalysisContext) return "static_analysis_context";
    if (ContextType == app_context.TrustContext) return "trust_context";
    @compileError("unsupported MCP adapter context type");
}

/// Returns the structured error code used when a context projection fails.
fn contextCode(comptime ContextType: type) []const u8 {
    // Derive context values from one source so audit and response metadata do not diverge.
    if (ContextType == app_context.Context) return "app_context_unavailable";
    if (ContextType == app_context.AdoptionContext) return "adoption_context_unavailable";
    if (ContextType == app_context.ArtifactContext) return "artifact_context_unavailable";
    if (ContextType == app_context.CoreCommandContext) return "core_command_context_unavailable";
    if (ContextType == app_context.DiagnosticsContext) return "diagnostics_context_unavailable";
    if (ContextType == app_context.EnvironmentContext) return "environment_context_unavailable";
    if (ContextType == app_context.PerformanceContext) return "performance_context_unavailable";
    if (ContextType == app_context.ProfilingContext) return "profiling_context_unavailable";
    if (ContextType == app_context.ProjectIntelligenceContext) return "project_intelligence_context_unavailable";
    if (ContextType == app_context.ObservabilityContext) return "observability_context_unavailable";
    if (ContextType == app_context.ReleaseDocsContext) return "release_context_unavailable";
    if (ContextType == app_context.ReleaseWorkflowContext) return "release_context_unavailable";
    if (ContextType == app_context.RuntimeUxContext) return "runtime_ux_context_unavailable";
    if (ContextType == app_context.StaticAnalysisContext) return "static_analysis_context_unavailable";
    if (ContextType == app_context.TrustContext) return "trust_context_unavailable";
    @compileError("unsupported MCP adapter context type");
}

/// Returns the user-facing recovery hint for missing runtime context ports.
fn contextResolution(comptime ContextType: type) []const u8 {
    // Derive context values from one source so audit and response metadata do not diverge.
    if (ContextType == app_context.Context) return "The discovery use case requires the runtime app context projection and typed ports from the runtime bridge.";
    if (ContextType == app_context.ArtifactContext) return "The artifact registry use case requires workspace ports from the runtime bridge.";
    if (ContextType == app_context.CoreCommandContext) return "The core command use case requires command runner and workspace ports from the runtime bridge.";
    if (ContextType == app_context.ProfilingContext) return "The profiling use case requires command runner and workspace ports from the runtime bridge.";
    if (ContextType == app_context.RuntimeUxContext) return "The runtime UX use case requires runtime session, command runner, workspace, catalog, and clock ports from the runtime bridge.";
    if (ContextType == app_context.StaticAnalysisContext) return "The static-analysis use case requires workspace, scanner, cache, command, and observability ports from the runtime bridge.";
    return "The migrated MCP handler requires typed app ports from the runtime bridge.";
}

/// Selects runtime port options required by core command handlers.
/// zigVersion is excluded from command counting/observability: it does not run a
/// project command and would otherwise inflate command-call metrics.
fn coreOptions(comptime RuntimePortOptions: type, comptime name: []const u8) RuntimePortOptions {
    const records_command = !std.mem.eql(u8, name, "zigVersion");
    return .{
        .non_exited_exit_code = 0,
        .count_command_calls = records_command,
        .record_command_observability = records_command,
    };
}

/// Enables runtime UX state ports for handlers that read jobs, events, or roots.
/// Only the two handlers that actually launch background work (job start and run
/// stream) record command observability; the rest just read process-local state.
fn runtimeUxOptions(comptime RuntimePortOptions: type, comptime name: []const u8) RuntimePortOptions {
    return .{
        .workspace_read_resolution = .input,
        .record_command_observability = std.mem.eql(u8, name, "zigarsJobStart") or std.mem.eql(u8, name, "zigarsRunStream"),
    };
}

test "context metadata covers every migrated handler context" {
    const Case = struct {
        context_type: type,
        operation: []const u8,
        code: []const u8,
    };
    const cases = [_]Case{
        .{ .context_type = app_context.Context, .operation = "app_context", .code = "app_context_unavailable" },
        .{ .context_type = app_context.AdoptionContext, .operation = "adoption_context", .code = "adoption_context_unavailable" },
        .{ .context_type = app_context.ArtifactContext, .operation = "artifact_context", .code = "artifact_context_unavailable" },
        .{ .context_type = app_context.CoreCommandContext, .operation = "core_command_context", .code = "core_command_context_unavailable" },
        .{ .context_type = app_context.DiagnosticsContext, .operation = "diagnostics_context", .code = "diagnostics_context_unavailable" },
        .{ .context_type = app_context.EnvironmentContext, .operation = "environment_context", .code = "environment_context_unavailable" },
        .{ .context_type = app_context.PerformanceContext, .operation = "performance_context", .code = "performance_context_unavailable" },
        .{ .context_type = app_context.ProfilingContext, .operation = "profiling_context", .code = "profiling_context_unavailable" },
        .{ .context_type = app_context.ProjectIntelligenceContext, .operation = "project_intelligence_context", .code = "project_intelligence_context_unavailable" },
        .{ .context_type = app_context.ObservabilityContext, .operation = "observability_context", .code = "observability_context_unavailable" },
        .{ .context_type = app_context.ReleaseDocsContext, .operation = "release_docs_context", .code = "release_context_unavailable" },
        .{ .context_type = app_context.ReleaseWorkflowContext, .operation = "release_workflow_context", .code = "release_context_unavailable" },
        .{ .context_type = app_context.RuntimeUxContext, .operation = "runtime_ux_context", .code = "runtime_ux_context_unavailable" },
        .{ .context_type = app_context.StaticAnalysisContext, .operation = "static_analysis_context", .code = "static_analysis_context_unavailable" },
        .{ .context_type = app_context.TrustContext, .operation = "trust_context", .code = "trust_context_unavailable" },
    };

    inline for (cases) |case| {
        try std.testing.expectEqualStrings(case.operation, contextOperation(case.context_type));
        try std.testing.expectEqualStrings(case.code, contextCode(case.context_type));
        try std.testing.expect(contextResolution(case.context_type).len > 0);
    }
}

test "adapter handler maps missing runtime context to structured tool error" {
    const Options = struct {};
    const Runtime = struct {
        fail_context: bool = false,
    };
    const RuntimePorts = struct {
        fail_context: bool,

        /// Initializes test runtime ports around caller-owned fake runtime state.
        pub fn init(runtime: *Runtime, _: Options) @This() {
            return .{ .fail_context = runtime.fail_context };
        }

        /// Test stub hook for runtime port refresh; this fixture has no derived ports.
        pub fn refreshDerivedPorts(_: *@This()) void {}

        /// Creates artifact context from the ports required by the adapter.
        pub fn artifactContext(self: *@This()) app_context.ContextError!app_context.ArtifactContext {
            if (self.fail_context) return error.MissingPort;
            return .{ .workspace = .{}, .workspace_store = undefined };
        }
    };
    const Adapter = struct {
        /// Test handler that requires an artifact context projection.
        pub fn needsArtifact(_: std.mem.Allocator, _: app_context.ArtifactContext, _: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
            return .{ .content = &.{} };
        }
    };

    const call = adapterHandler(Adapter, "fixture_artifact", "needsArtifact", *Runtime, RuntimePorts, Options, .{});
    var ok_runtime = Runtime{};
    const ok_result = try call(&ok_runtime, std.testing.allocator, null);
    mcp_result.deinitToolResult(std.testing.allocator, ok_result);

    var failing_runtime = Runtime{ .fail_context = true };
    const error_result = try call(&failing_runtime, std.testing.allocator, null);
    defer mcp_result.deinitToolResult(std.testing.allocator, error_result);
    try std.testing.expect(error_result.is_error);
    const obj = error_result.structuredContent.?.object;
    try std.testing.expectEqualStrings("fixture_artifact", obj.get("tool").?.string);
    try std.testing.expectEqualStrings("artifact_context_unavailable", obj.get("code").?.string);
    try std.testing.expectEqualStrings("MissingPort", obj.get("error").?.string);
}

/// Manifest lookup table for migrated release, profiling, and dependency handlers.
const migrated_phase6 = struct {
    pub const zigCiIngest = mcp_tools.release.zigCiIngest;
    pub const zigCiReproPlan = mcp_tools.release.zigCiReproPlan;
    pub const zigCiFailureMap = mcp_tools.release.zigCiFailureMap;
    pub const zigReleasePlan = mcp_tools.release.zigReleasePlan;
    pub const zigSemverSuggest = mcp_tools.release.zigSemverSuggest;
    pub const zigReleaseNotesDraft = mcp_tools.release.zigReleaseNotesDraft;
    pub const zigReleaseEvidencePack = mcp_tools.release.zigReleaseEvidencePack;
    pub const zigApiBaselineInit = mcp_tools.release.zigApiBaselineInit;
    pub const zigApiCheck = mcp_tools.release.zigApiCheck;
    pub const zigApiDiffBaseline = mcp_tools.release.zigApiDiffBaseline;
    pub const zigApiDocsDiff = mcp_tools.release.zigApiDocsDiff;
    pub const zigDocsIndexBuild = mcp_tools.release.zigDocsIndexBuild;
    pub const zigDocsQuery = mcp_tools.release.zigDocsQuery;
    pub const zigStdSignature = mcp_tools.release.zigStdSignature;
    pub const zigLangrefItem = mcp_tools.release.zigLangrefItem;
    pub const zigAutodocIngest = mcp_tools.release.zigAutodocIngest;
    pub const zigProjectDocsQuery = mcp_tools.release.zigProjectDocsQuery;
    pub const zigDocExampleCheck = mcp_tools.release.zigDocExampleCheck;
    pub const zigSnippetCheck = mcp_tools.release.zigSnippetCheck;
    pub const zigReadmeCommandCheck = mcp_tools.release.zigReadmeCommandCheck;
    pub const zigDependencyUpdatePlan = mcp_tools.dependencies.zigDependencyUpdatePlan;
    pub const zigDependencyFetchCheck = mcp_tools.dependencies.zigDependencyFetchCheck;
    pub const zigDependencyLockAudit = mcp_tools.dependencies.zigDependencyLockAudit;
    pub const zigDependencyImpact = mcp_tools.dependencies.zigDependencyImpact;
    pub const zigSbom = mcp_tools.dependencies.zigSbom;
    pub const zigZatScan = mcp_tools.dependencies.zigZatScan;
    pub const zigOsvScan = mcp_tools.dependencies.zigOsvScan;
    pub const zigDependencySecurityReport = mcp_tools.dependencies.zigDependencySecurityReport;
    pub const zigDependencyProvenance = mcp_tools.dependencies.zigDependencyProvenance;
    pub const zigDependencyLicenseSummary = mcp_tools.dependencies.zigDependencyLicenseSummary;
    pub const zigGithubDependencySubmitPlan = mcp_tools.dependencies.zigGithubDependencySubmitPlan;
    pub const zigZonDepSync = mcp_tools.dependencies.zigZonDepSync;
    pub const zigDepsAdd = mcp_tools.dependencies.zigDepsAdd;
    pub const zigDepsRemove = mcp_tools.dependencies.zigDepsRemove;
    pub const zigDepsUpgrade = mcp_tools.dependencies.zigDepsUpgrade;
    pub const zigPkgSearch = mcp_tools.dependencies.zigPkgSearch;
    pub const zigPkgInfo = mcp_tools.dependencies.zigPkgInfo;
    pub const zigPkgVersions = mcp_tools.dependencies.zigPkgVersions;
    pub const zigPkgReadme = mcp_tools.dependencies.zigPkgReadme;
    pub const zigDependencyMigrate = mcp_tools.dependencies.zigDependencyMigrate;
};

/// Manifest lookup table for migrated static-analysis handlers.
const migrated_static_analysis = struct {
    pub const zigImportGraph = mcp_tools.static_analysis.zigImportGraph;
    pub const zigImportCycles = mcp_tools.static_analysis.zigImportCycles;
    pub const zigBuildGraph = mcp_tools.static_analysis.zigBuildGraph;
    pub const zigBuildTargets = mcp_tools.static_analysis.zigBuildTargets;
    pub const zigBuildOptions = mcp_tools.static_analysis.zigBuildOptions;
    pub const zigFileOwner = mcp_tools.static_analysis.zigFileOwner;
    pub const zigImportResolve = mcp_tools.static_analysis.zigImportResolve;
    pub const zigTestDiscover = mcp_tools.static_analysis.zigTestDiscover;
    pub const zigTestNameResolve = mcp_tools.static_analysis.zigTestNameResolve;
    pub const zigTestFixtureInventory = mcp_tools.static_analysis.zigTestFixtureInventory;
    pub const zigSafetySiteCatalog = mcp_tools.static_analysis.zigSafetySiteCatalog;
    pub const zigTestForSymbol = mcp_tools.static_analysis.zigTestForSymbol;
    pub const zigModuleSurface = mcp_tools.static_analysis.zigModuleSurface;
    pub const zigSymbolDossier = mcp_tools.static_analysis.zigSymbolDossier;
    pub const zigChangeRiskAudit = mcp_tools.static_analysis.zigChangeRiskAudit;
    pub const zigInsertionSites = mcp_tools.static_analysis.zigInsertionSites;
    pub const zigIoMigrationScan = mcp_tools.static_analysis.zigIoMigrationScan;
    pub const zigLeakTriage = mcp_tools.static_analysis.zigLeakTriage;
    pub const zigComptimeDiagnose = mcp_tools.static_analysis.zigComptimeDiagnose;
    pub const zigMemoryLayout = mcp_tools.static_analysis.zigMemoryLayout;
    pub const zigUnsafeOperationsAudit = mcp_tools.static_analysis.zigUnsafeOperationsAudit;
    pub const zigAbiLayoutDiff = mcp_tools.static_analysis.zigAbiLayoutDiff;
    pub const zigChangedFilesPlan = mcp_tools.static_analysis.zigChangedFilesPlan;
    pub const zigDependencyInspect = mcp_tools.static_analysis.zigDependencyInspect;
    pub const zigTargetMatrixPlan = mcp_tools.static_analysis.zigTargetMatrixPlan;
    pub const zigTestFailureTriage = mcp_tools.static_analysis.zigTestFailureTriage;
    pub const zigWorkspaceSymbolCache = mcp_tools.static_analysis.zigWorkspaceSymbolCache;
    pub const zigPackageCacheDoctor = mcp_tools.static_analysis.zigPackageCacheDoctor;
    pub const zigTestMap = mcp_tools.static_analysis.zigTestMap;
    pub const zigTestSelect = mcp_tools.static_analysis.zigTestSelect;
    pub const zigPublicApiDiff = mcp_tools.static_analysis.zigPublicApiDiff;
    pub const zigDeclSummary = mcp_tools.static_source_summary.zigDeclSummary;
    pub const zigAstImports = mcp_tools.static_source_summary.zigAstImports;
    pub const zigAstDeclSummary = mcp_tools.static_source_summary.zigAstDeclSummary;
    pub const zigAllocations = mcp_tools.static_source_summary.zigAllocations;
    pub const zigErrorSets = mcp_tools.static_source_summary.zigErrorSets;
    pub const zigPublicApi = mcp_tools.static_source_summary.zigPublicApi;
    pub const zigDeadDeclCandidates = mcp_tools.static_source_summary.zigDeadDeclCandidates;
    pub const zigAstTests = mcp_tools.static_source_summary.zigAstTests;
    pub const zigSemanticIndexBuild = mcp_tools.static_analysis.zigSemanticIndexBuild;
    pub const zigSemanticIndexStatus = mcp_tools.static_analysis.zigSemanticIndexStatus;
    pub const zigSemanticIndexRefresh = mcp_tools.static_analysis.zigSemanticIndexRefresh;
    pub const zigSemanticQuery = mcp_tools.static_analysis.zigSemanticQuery;
    pub const zigSemanticRefs = mcp_tools.static_analysis.zigSemanticRefs;
    pub const zigSemanticDecl = mcp_tools.static_analysis.zigSemanticDecl;
    pub const zigSemanticCallers = mcp_tools.static_analysis.zigSemanticCallers;
    pub const zigStaticFusion = mcp_tools.static_analysis.zigStaticFusion;
    pub const zigCodeIndexExport = mcp_tools.static_analysis.zigCodeIndexExport;
    pub const zigScipExport = mcp_tools.static_analysis.zigScipExport;
    pub const zigZlint = mcp_tools.static_analysis.zigZlint;
    pub const zigZlintSarif = mcp_tools.static_analysis.zigZlintSarif;
    pub const zigZlintRules = mcp_tools.static_analysis.zigZlintRules;
    pub const zigZlintFix = mcp_tools.static_analysis.zigZlintFix;
    pub const zigLintCompare = mcp_tools.static_analysis.zigLintCompare;
    pub const zigLintProfile = mcp_tools.static_analysis.zigLintProfile;
    pub const zigLintGate = mcp_tools.static_analysis.zigLintGate;
    pub const zigLintFixPlan = mcp_tools.static_analysis.zigLintFixPlan;
    pub const zigLintBaseline = mcp_tools.static_analysis.zigLintBaseline;
    pub const zigLintSuppressions = mcp_tools.static_analysis.zigLintSuppressions;
    pub const zigLintTrend = mcp_tools.static_analysis.zigLintTrend;
};
