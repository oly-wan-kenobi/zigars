//! Schema vocabulary for manifest tool definitions: groups, risk flags,
//! planning policies, and the canonical ToolDefinition shape.
//! Definition files import this module and never import tooling.zig directly.
const std = @import("std");
/// Schema helpers re-exported for manifest definition files.
pub const tooling = @import("tooling.zig");
const command_timeouts = @import("../domain/command_timeouts.zig");

/// Default-timeout class of a tool: `standard` uses the server `--timeout-ms`;
/// `long_running` defaults to 300000 ms (or the server default when larger).
pub const TimeoutClass = command_timeouts.Class;
/// Largest accepted per-call `timeout_ms` (1 hour), for explicit field hints.
pub const max_timeout_ms = command_timeouts.max_timeout_ms;

/// User-facing grouping used for catalog navigation and keyword routing.
pub const ToolGroup = enum {
    discovery,
    agent_workflows,
    core_zig,
    formatting_and_edits,
    zls,
    docs,
    static_analysis,
    ci_artifacts,
    zwanzig,
    profiling,
    artifact_registry,
    observability,
    trust_safety,
    result_contracts,
    release_drift,
    environment_profiles,
    runtime_ux,
    release_intelligence,
    api_lifecycle,
    dependency_security,
    performance_workflows,
    runtime_diagnostics,
    public_rollout,
};

/// Evidence quality tier advertised for static-analysis tools.
pub const StaticAnalysisTier = enum {
    advisory_orientation,
    parser_backed,
    compiler_backed,
    zls_backed,
    zlint_backed,
    zwanzig_backed,
};

/// Side-effect capabilities used to derive MCP hints and safety policy.
/// All flags default to false (read-only, no side effects).
/// Combinations are evaluated by `riskLevel` in mod.zig and by the MCP hint
/// derivations in annotations.zig; changing a flag here may affect the
/// computed MCP annotations.
pub const ToolRisk = struct {
    /// Tool modifies tracked source files in the workspace.
    writes_source: bool = false,
    /// Tool writes non-source artifacts (zig-out, coverage, etc.).
    writes_artifacts: bool = false,
    /// Source/artifact writes require apply=true; without it the tool previews only.
    writes_require_apply: bool = false,
    /// Tool defaults to preview mode even when apply=true is not required.
    preview_by_default: bool = false,
    /// Tool issues LSP requests that alter ZLS document state.
    mutates_lsp_state: bool = false,
    /// Tool spawns the project's own build or test binary.
    executes_project_code: bool = false,
    /// Tool runs an arbitrary user-supplied command; highest trust boundary.
    executes_user_command: bool = false,
    /// Tool invokes an optional backend (zls, zlint, zwanzig, zflame, etc.).
    executes_backend: bool = false,
    /// Tool writes to a caller-chosen path (an `output`-style argument) and
    /// replaces a file that already exists there. Such a tool is advertised
    /// with destructiveHint=true even when its writes are apply-gated.
    /// Required whenever a writing tool declares an output-path field.
    overwrites_files: bool = false,
    /// Tool may reach the network or other systems outside the workspace that
    /// zigars does not control: a package fetch (`zig fetch`, or a `zig build`
    /// that downloads missing dependencies), a remote capture endpoint, or
    /// project/user code whose reach zigars cannot bound. Required whenever
    /// the tool executes project code or a user command. Drives the MCP
    /// `openWorldHint`.
    open_world: bool = false,
    /// Tool changes only zigars' own process-local session state (resource
    /// subscriptions, job bookkeeping, workspace-root selection): nothing on
    /// disk and no process. Such a tool is not read-only, but it destroys
    /// nothing, so it is advertised with destructiveHint=false.
    mutates_session_state: bool = false,
};

/// Exact argv alternatives for commands that may accept an optional file.
pub const FileCommandPlan = struct {
    file_args: []const []const u8,
    fallback_args: []const []const u8,
};

/// Exact command shapes that can be planned without inspecting runtime input.
pub const CommandPlan = union(enum) {
    /// Fixed argv; no file or path argument is accepted.
    argv: []const []const u8,
    /// Two argv forms: one with a file argument, one without.
    optional_file: FileCommandPlan,
    /// Single argv template where a required file argument is appended.
    required_file: []const []const u8,
    /// Single argv template where a required path argument is appended.
    required_path: []const []const u8,
};

/// ZLS request metadata, including sync and state-mutation requirements.
pub const ZlsPlan = struct {
    method: []const u8,
    requires_document_sync: bool = false,
    mutates_document_state: bool = false,
    required_capability: ?[]const u8 = null,
};

/// Plan sentence shared by parser-backed tools: they compare zigars' parser
/// release with the project's Zig and cross-check syntax with the project
/// toolchain on a mismatch (src/app/usecases/static_analysis/toolchain_awareness.zig).
pub const parser_toolchain_plan_note = " Runs the configured `zig version` (cached per zig path and PATH) and, only when the project's Zig release differs from the parser's, `zig ast-check` on the analyzed files; never runs builds, tests, or project code.";

/// Planning contract for a tool, from exact argv to advisory-only analysis.
pub const PlanPolicy = union(enum) {
    /// Argv is fully known at definition time; planners may pre-fill it.
    exact_command: CommandPlan,
    /// Argv is runtime-determined; payload is a human-readable reason.
    dynamic_command: []const u8,
    /// Dispatched as an LSP protocol request; no subprocess argv.
    zls_request: ZlsPlan,
    /// Mutation is gated behind apply=true; planners must prompt before invoking.
    apply_gated_mutation: []const u8,
    /// Produces a workspace artifact without mutating tracked source.
    workspace_artifact: []const u8,
    /// Read-only analysis; no commands or artifacts produced.
    pure_analysis: []const u8,
    /// Cannot be pre-planned; planners should treat the tool as opaque.
    not_plannable: []const u8,
};

/// Source-of-truth declaration for one MCP tool in the manifest.
/// Fields must remain consistent with the corresponding entry in tool_catalog.json
/// and the aggregate module that derives ToolEntry from this shape.
pub const ToolDefinition = struct {
    /// Human-readable display name surfaced as the tools/list `title`. Null
    /// derives a reviewed title from the tool id (`generatedTitle`); the
    /// core-profile tools declare a hand-written one.
    title: ?[]const u8 = null,
    /// Human-readable tool description surfaced in tools/list responses.
    description: []const u8,
    /// MCP input schema; defaults to an empty schema (no arguments).
    input_schema: tooling.SchemaSpec = schema(&.{}),
    /// Optional output schema family used by tools/list outputSchema projection.
    output_schema: ?tooling.OutputSchemaSpec = null,
    /// True when the tool never writes source, artifacts, or LSP state.
    /// Validated at startup; inconsistency with risk flags is a compile-time error.
    read_only: bool = true,
    /// Navigation group shown in catalog output and used for keyword routing.
    group: ToolGroup,
    /// Capability flags for MCP hint derivation and safety policy.
    risk: ToolRisk = .{},
    /// Planner contract describing how the tool is invoked.
    plan: PlanPolicy,
    /// Evidence quality tier; required for static_analysis and zwanzig groups, null otherwise.
    static_analysis_tier: ?StaticAnalysisTier = null,
    /// Default-timeout class. Null derives it from risk: tools that execute
    /// project code are `long_running`, all others `standard`. Set it
    /// explicitly for slow tools that do not run project code (for example a
    /// cold `zig translate-c` or a network `zig fetch`).
    timeout_class: ?TimeoutClass = null,
    /// Whether repeating a call with the same arguments has no additional
    /// effect (MCP `idempotentHint`). Null means true and is only allowed on a
    /// tool without side effects (see `hasSideEffects`): every tool that
    /// writes, runs project or user code, or changes session state declares
    /// it explicitly, so the hint is a per-tool decision rather than a
    /// by-product of `read_only`.
    idempotent: ?bool = null,
};

/// True for a ZLS request that only reads (hover, definition, references,
/// completion, symbols, diagnostics, rename and code-action previews). Its
/// document sync refreshes zigars' in-memory ZLS session; it changes nothing
/// in the user's environment.
pub fn isZlsReadRequest(plan: PlanPolicy) bool {
    return switch (plan) {
        .zls_request => |zls| !zls.mutates_document_state,
        else => false,
    };
}

/// True when a call can change something a repeated call could compound:
/// source or artifact writes, project or user code, session state, explicit
/// LSP document state, or any tool not declared read-only. Running a
/// configured backend for a read (a version probe, a ZLS query) is not a side
/// effect here.
pub fn hasSideEffects(definition: ToolDefinition) bool {
    const risk = definition.risk;
    return !definition.read_only or
        risk.writes_source or
        risk.writes_artifacts or
        risk.executes_project_code or
        risk.executes_user_command or
        risk.mutates_session_state or
        (risk.mutates_lsp_state and !isZlsReadRequest(definition.plan));
}

/// Id words rendered in a fixed spelling by `generatedTitle`.
const title_words = [_]struct { []const u8, []const u8 }{
    .{ "abi", "ABI" },           .{ "afl", "AFL" },             .{ "api", "API" },
    .{ "ast", "AST" },           .{ "c", "C" },                 .{ "ci", "CI" },
    .{ "deps", "Dependencies" }, .{ "dev", "Dev" },             .{ "env", "Environment" },
    .{ "github", "GitHub" },     .{ "http", "HTTP" },           .{ "io", "I/O" },
    .{ "junit", "JUnit" },       .{ "libfuzzer", "libFuzzer" }, .{ "lldb", "LLDB" },
    .{ "mcp", "MCP" },           .{ "microzig", "MicroZig" },   .{ "osv", "OSV" },
    .{ "qemu", "QEMU" },         .{ "readme", "README" },       .{ "sbom", "SBOM" },
    .{ "scip", "SCIP" },         .{ "semver", "SemVer" },       .{ "std", "Std" },
    .{ "zat", "ZAT" },           .{ "zigars", "Zigars" },       .{ "zlint", "ZLint" },
    .{ "zls", "ZLS" },           .{ "zon", "ZON" },             .{ "zvm", "ZVM" },
};

/// Derives a display title from a tool id: words split on `_`, known
/// acronyms and product names spelled as in `title_words`, every other word
/// capitalized (`zig_build_graph` -> "Zig Build Graph").
pub fn generatedTitle(comptime id: []const u8) []const u8 {
    comptime {
        var title: []const u8 = "";
        var words = std.mem.splitScalar(u8, id, '_');
        while (words.next()) |word| {
            if (word.len == 0) continue;
            const rendered = for (title_words) |pair| {
                if (std.mem.eql(u8, pair[0], word)) break pair[1];
            } else [_]u8{std.ascii.toUpper(word[0])} ++ word[1..];
            title = if (title.len == 0) rendered else title ++ " " ++ rendered;
        }
        return title;
    }
}

/// Resolves a definition's display title (see `ToolDefinition.title`).
pub fn titleOf(comptime id: []const u8, comptime definition: ToolDefinition) []const u8 {
    return definition.title orelse generatedTitle(id);
}

/// Resolves a definition's idempotency (see `ToolDefinition.idempotent`).
pub fn idempotentOf(definition: ToolDefinition) bool {
    return definition.idempotent orelse true;
}

/// Resolves a definition's timeout class, deriving it from risk when unset.
pub fn timeoutClassOf(definition: ToolDefinition) TimeoutClass {
    if (definition.timeout_class) |class| return class;
    return if (definition.risk.executes_project_code) .long_running else .standard;
}

/// Keywords attached to a tool group for discovery and client matching.
pub const GroupSpec = struct {
    group: ToolGroup,
    keywords: []const []const u8,
};

/// Builds a schema spec from comptime field triples.
pub fn schema(comptime fields: []const tooling.SchemaField) tooling.SchemaSpec {
    return tooling.schema(fields);
}

/// Builds a schema spec with per-field metadata overrides.
pub fn schemaWithHints(comptime fields: []const tooling.SchemaField, comptime field_hints: []const tooling.SchemaFieldHint) tooling.SchemaSpec {
    return tooling.schemaWithHints(fields, field_hints);
}

/// Marks named fields of a shared schema required (see `tooling.withRequired`).
pub fn withRequired(comptime spec: tooling.SchemaSpec, comptime names: []const []const u8) tooling.SchemaSpec {
    return tooling.withRequired(spec, names);
}

/// Requires at least one field of each group (see `tooling.withRequireAny`).
pub fn withRequireAny(comptime spec: tooling.SchemaSpec, comptime groups: []const []const []const u8) tooling.SchemaSpec {
    return tooling.withRequireAny(spec, groups);
}

/// Builds a shared output schema declaration.
pub fn outputSchema(shape: tooling.OutputSchemaShape) tooling.OutputSchemaSpec {
    return tooling.outputSchema(shape);
}

/// Creates a field-hint override for a named schema field.
pub fn fieldHint(comptime field_name: []const u8, comptime hint: tooling.FieldHint) tooling.SchemaFieldHint {
    return .{ .field_name = field_name, .hint = hint };
}

/// Marker helper that keeps tool definitions visually uniform.
/// Acts as a no-op pass-through so definition files read as `tool(.{ ... })`
/// rather than a bare struct literal, making the list scannable.
pub fn tool(definition: ToolDefinition) ToolDefinition {
    return definition;
}
