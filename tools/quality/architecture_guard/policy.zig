//! Policy tables of the hexagonal architecture guard: the stable rule ids and
//! their diagnostic names, the layers, the allowlist entry shape (the
//! allowlist itself stays empty), the per-file scan state, the allowed root
//! files and aliases, the retired paths, and the effect and retired-surface
//! tokens each wall looks for.

/// Stable identifiers for every architecture rule enforced by diagnostics.
pub const RuleId = enum {
    domain_import_wall,
    domain_no_effects,
    app_import_wall,
    app_ports_only_effects,
    mcp_adapter_import_wall,
    mcp_adapter_no_business_effects,
    adapter_other_import_wall,
    infra_no_mcp,
    infra_no_runtime_dispatch,
    infra_port_wrapper_only,
    manifest_no_runtime_handler,
    testing_fakes_no_effects,
    no_production_testing_import,
    no_target_imports_retired_common,
    no_handler_to_handler,
    bootstrap_only_composition,
    root_file_allowlist,
    root_public_alias,
    retired_source_path,
    no_retired_surface,
    allowlist_has_owner,
    unclassified_src_layer,
    import_cycle,
};

/// Coarse architectural layer assigned from a `src/` path.
pub const Layer = enum {
    other,
    domain,
    app,
    adapter_mcp,
    adapter_other,
    infra,
    bootstrap,
    manifest,
    testing_fakes,
    testing,
};

/// Explicit temporary exception shape for an architecture rule.
const AllowlistEntry = struct {
    rule_id: RuleId,
    source_path: []const u8,
    pattern: []const u8,
    owner_task: []const u8,
    reason: []const u8,
    retirement_condition: []const u8,
    verification_command: []const u8,
};

/// Text token that signals direct effect usage in a guarded layer.
const EffectToken = struct {
    token: []const u8,
    reason: []const u8,
};

/// Mutable per-file scan state shared across line-level rule checks.
pub const FileScan = struct {
    source_path: []const u8,
    layer: Layer,
    is_test_file: bool,
    imports_adapter: bool = false,
    imports_infra: bool = false,
};

pub const allowlist = [_]AllowlistEntry{};

pub const retired_static_analysis_filename = "leg" ++ "acy" ++ "_analysis.zig";

pub const allowed_root_zig_files = [_][]const u8{
    "src/main.zig",
    "src/root.zig",
};

pub const allowed_root_public_aliases = [_][]const u8{
    "adapters",
    "app",
    "bootstrap",
    "domain",
    "infra",
    "manifest",
};

pub const retired_source_paths = [_][]const u8{
    "src/analysis.zig",
    "src/analysis_contract.zig",
    "src/app/usecases/static_analysis/" ++ retired_static_analysis_filename,
    "src/artifacts.zig",
    "src/backend_contracts.zig",
    "src/backend_catalog.zig",
    "src/catalog.zig",
    "src/command.zig",
    "src/command_output.zig",
    "src/config.zig",
    "src/docs.zig",
    "src/doctor.zig",
    "src/evidence.zig",
    "src/json_result.zig",
    "src/logging.zig",
    "src/mcp_server.zig",
    "src/observability.zig",
    "src/resource_errors.zig",
    "src/result_shape.zig",
    "src/runtime.zig",
    "src/runtime_ux.zig",
    "src/server.zig",
    "src/sync.zig",
    "src/tool_errors.zig",
    "src/tool_handlers.zig",
    "src/tool_manifest.zig",
    "src/tool_metadata.zig",
    "src/tool_registry.zig",
    "src/tooling.zig",
    "src/trust.zig",
    "src/version.zig",
    "src/workspace.zig",
};

pub const retired_source_prefixes = [_][]const u8{
    "src/backend_catalog/",
    "src/docs/",
    "src/lsp/",
    "src/mcp_server/",
    "src/state/",
    "src/tool_manifest/",
    "src/tools/",
    "src/types/",
    "src/zls/",
};

pub const direct_effect_tokens = [_]EffectToken{
    .{ .token = "std.process.", .reason = "process execution must go through an app port and infra implementation" },
    .{ .token = "std.Io.Dir.cwd()", .reason = "workspace IO must go through a workspace port" },
    .{ .token = "Io.Dir.cwd()", .reason = "workspace IO must go through a workspace port" },
    .{ .token = ".writeFile(", .reason = "filesystem writes must go through a workspace or artifact port" },
    .{ .token = ".deleteTree(", .reason = "filesystem mutation must go through an effect port" },
    .{ .token = ".makePath(", .reason = "filesystem mutation must go through an effect port" },
    .{ .token = ".createFile(", .reason = "filesystem mutation must go through an effect port" },
    .{ .token = "command.run", .reason = "command execution must go through a command runner port" },
    .{ .token = "runWithOutputLimit(", .reason = "command execution must go through a command runner port" },
    .{ .token = "writeRegistry(", .reason = "artifact writes must go through an artifact store port" },
    .{ .token = "loadRegistry(", .reason = "artifact persistence must go through an artifact store port" },
    .{ .token = "LspClient", .reason = "ZLS/LSP calls must go through a ZLS gateway port" },
    .{ .token = "sendRequest", .reason = "ZLS/LSP calls must go through a ZLS gateway port" },
    .{ .token = "zls_session.", .reason = "ZLS runtime state must go through a ZLS gateway port" },
    .{ .token = "probeBackend", .reason = "backend probing must go through a backend probe port" },
    .{ .token = "backendProbe", .reason = "backend probing must go through a backend probe port" },
    .{ .token = "recordCommand", .reason = "observability mutation must go through an observability port" },
    .{ .token = "recordTool", .reason = "observability mutation must go through an observability port" },
    .{ .token = "observability.", .reason = "observability mutation must go through an observability port" },
};

pub const adapter_effect_port_tokens = [_]EffectToken{
    .{ .token = "context.workspace_store", .reason = "MCP adapters must call app use cases instead of workspace ports directly" },
    .{ .token = "context.command_runner", .reason = "MCP adapters must call app use cases instead of command ports directly" },
    .{ .token = "context.workspace_scanner", .reason = "MCP adapters must call app use cases instead of scanner ports directly" },
    .{ .token = "context.backend_probe", .reason = "MCP adapters must call app use cases instead of backend probe ports directly" },
    .{ .token = "context.artifact_store", .reason = "MCP adapters must call app use cases instead of artifact ports directly" },
    .{ .token = "context.zls_gateway", .reason = "MCP adapters must call app use cases instead of ZLS gateway ports directly" },
    .{ .token = "runner.run", .reason = "MCP adapters must not execute command runners directly" },
};

pub const retired_surface_tokens = [_]EffectToken{
    .{ .token = "Leg" ++ "acy", .reason = "production code must not expose retired compatibility naming" },
    .{ .token = "leg" ++ "acy", .reason = "production code must not expose retired compatibility naming" },
    .{ .token = "sh" ++ "im", .reason = "production code must not keep retired bridge terminology" },
    .{ .token = "compat_", .reason = "production code must not expose shorthand compatibility helpers" },
    .{ .token = "compatibility " ++ "fac" ++ "ade", .reason = "production code must not describe retired compatibility surfaces" },
    .{ .token = "compatibility " ++ "layer", .reason = "production code must not describe retired compatibility surfaces" },
    .{ .token = "compatibility " ++ "sh" ++ "im", .reason = "production code must not describe retired compatibility surfaces" },
    .{ .token = "backward compat", .reason = "production code must not keep backward-compatibility terminology" },
    .{ .token = "trans" ++ "itional", .reason = "production code must not carry migration-state terminology" },
};

/// Converts a rule id to the kebab-case diagnostic name.
pub fn ruleName(rule_id: RuleId) []const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return switch (rule_id) {
        .domain_import_wall => "domain-import-wall",
        .domain_no_effects => "domain-no-effects",
        .app_import_wall => "app-import-wall",
        .app_ports_only_effects => "app-ports-only-effects",
        .mcp_adapter_import_wall => "mcp-adapter-import-wall",
        .mcp_adapter_no_business_effects => "mcp-adapter-no-business-effects",
        .adapter_other_import_wall => "adapter-other-import-wall",
        .infra_no_mcp => "infra-no-mcp",
        .infra_no_runtime_dispatch => "infra-no-runtime-dispatch",
        .infra_port_wrapper_only => "infra-port-wrapper-only",
        .manifest_no_runtime_handler => "manifest-no-runtime-handler",
        .testing_fakes_no_effects => "testing-fakes-no-effects",
        .no_production_testing_import => "no-production-testing-import",
        .no_target_imports_retired_common => "no-target-imports-retired-common",
        .no_handler_to_handler => "no-handler-to-handler",
        .bootstrap_only_composition => "bootstrap-only-composition",
        .root_file_allowlist => "root-file-allowlist",
        .root_public_alias => "root-public-alias",
        .retired_source_path => "retired-source-path",
        .no_retired_surface => "no-retired-surface",
        .allowlist_has_owner => "allowlist-has-owner",
        .unclassified_src_layer => "unclassified-src-layer",
        .import_cycle => "import-cycle",
    };
}
