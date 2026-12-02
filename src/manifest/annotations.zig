//! MCP tool annotations derived from manifest risk metadata. The single source
//! for `readOnlyHint`, `destructiveHint`, `idempotentHint`, and
//! `openWorldHint`: tools/list, the catalog renderer, and the planning surfaces
//! all read these functions.
const aggregate = @import("aggregate.zig");
const types = @import("types.zig");
const derivations = @import("derivations.zig");

const ToolMeta = aggregate.ToolMeta;
const ToolEntry = aggregate.ToolEntry;

/// The four MCP behavior hints for one tool.
pub const Annotations = struct {
    read_only: bool,
    destructive: bool,
    idempotent: bool,
    open_world: bool,
};

/// Returns all four hints for a tool.
pub fn annotationsFor(spec: ToolMeta) Annotations {
    return .{
        .read_only = readOnlyHintFor(spec),
        .destructive = destructiveHintFor(spec),
        .idempotent = idempotentHintFor(spec),
        .open_world = openWorldHintFor(spec),
    };
}

/// Computes `readOnlyHint` ("the tool does not modify its environment").
///
/// A tool that writes, runs project or user code, or changes session or
/// explicit LSP document state is never read-only. MCP clients may
/// auto-approve read-only tools, so a tool that spawns a backend process per
/// call (zig, ZVM, a profiler, git) is not advertised as read-only either,
/// even when it changes nothing on disk. ZLS read requests are the one
/// exception: they query the long-lived language-server session zigars
/// manages, and their document sync only refreshes that session's memory.
pub fn readOnlyHintFor(spec: ToolMeta) bool {
    const entry = entryOf(spec);
    if (!spec.read_only) return false;
    const risk = entry.risk;
    if (risk.writes_source or risk.writes_artifacts or risk.executes_project_code or risk.executes_user_command or risk.mutates_session_state) return false;
    if (derivations.isZlsReadRequest(entry.plan)) return true;
    return !risk.mutates_lsp_state and !risk.executes_backend;
}

/// Computes `destructiveHint` ("the tool may perform destructive updates").
///
/// Capability dominates the default-preview convenience: a tool that writes
/// source, replaces files at a caller-chosen path, or executes project/user
/// code is destructive even when it is apply-gated, because the apply gate is
/// a runtime guard, not a reason to tell an agent the operation is only
/// additive. Only after capability has been ruled out does the apply-preview
/// default suppress the hint. Document sync for a ZLS read request and
/// session-state records (subscriptions, job bookkeeping) destroy nothing.
pub fn destructiveHintFor(spec: ToolMeta) bool {
    const entry = entryOf(spec);
    const risk = entry.risk;
    if (risk.writes_source or risk.overwrites_files or risk.executes_project_code or risk.executes_user_command) return true;
    if (risk.writes_require_apply and risk.preview_by_default) return false;
    if (risk.writes_artifacts) return true;
    if (risk.mutates_lsp_state and !derivations.isZlsReadRequest(entry.plan)) return true;
    if (risk.mutates_session_state) return false;
    return !spec.read_only;
}

/// Computes `idempotentHint` ("repeating the call with the same arguments has
/// no additional effect"). It is a per-tool declaration
/// (`ToolDefinition.idempotent`), independent of `readOnlyHint`: an
/// apply-gated formatter or an artifact export is idempotent though it
/// writes, while a job start or a decision-record append is not. Tools
/// without side effects are idempotent.
pub fn idempotentHintFor(spec: ToolMeta) bool {
    return entryOf(spec).idempotent;
}

/// Computes `openWorldHint` ("the tool may interact with external entities")
/// from `ToolRisk.open_world`, which the aggregate requires on every tool that
/// runs project code or a user command.
pub fn openWorldHintFor(spec: ToolMeta) bool {
    return entryOf(spec).risk.open_world;
}

/// Returns the manifest entry backing a tool's metadata.
fn entryOf(spec: ToolMeta) ToolEntry {
    return aggregate.entries[@backingInt(spec.id)];
}
