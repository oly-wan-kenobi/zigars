//! Process-wide runtime state owned by bootstrap for the lifetime of the server.
//! App use cases receive a projected Context snapshot, never a direct pointer to App.
const std = @import("std");

const app_context = @import("../app/context.zig");
const app_ports = @import("../app/ports.zig");
const child_env_mod = @import("../infra/process/child_env.zig");
const config_mod = @import("config.zig");
const doctor = @import("../app/usecases/environment/doctor.zig");
const logging = @import("../infra/observability/logging.zig");
const observability = @import("../infra/observability/state.zig");
const runtime_ux = @import("../infra/runtime_ux/state.zig");
const static_cache = @import("../infra/backends/static_cache.zig");
const toolchain_env = @import("../infra/toolchain/env.zig");
const version_cache = @import("../infra/toolchain/version_cache.zig");
const workspace_mod = @import("../infra/workspace/workspace.zig");
const zls_session = @import("../infra/zls/session.zig");

/// Cached backend probe outcomes retained by bootstrap and exposed to app code as snapshots.
/// Each slot is null until the first probe for that backend has completed.
pub const BackendProbeCache = struct {
    zig: ?doctor.Probe = null,
    zls: ?doctor.Probe = null,
    zlint: ?doctor.Probe = null,
    zwanzig: ?doctor.Probe = null,
    zflame: ?doctor.Probe = null,
    diff_folded: ?doctor.Probe = null,
};

/// Process-wide mutable runtime state owned by bootstrap.
/// App use cases receive projected Context values and ports instead of mutating this directly.
/// MCP handlers must receive an App pointer through user_data, not through a process-global.
pub const App = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    logger: logging.Logger = .disabled(),
    config: config_mod.Config,
    workspace: workspace_mod.Workspace,
    zls_slots: zls_session.Slots = .{},
    zls: zls_session.State = .{},
    command_calls: usize = 0,
    zls_requests: usize = 0,
    tool_errors: usize = 0,
    backend_probe_cache: BackendProbeCache = .{},
    analysis_cache: static_cache.State = .{},
    semantic_index_cache: static_cache.State = .{},
    /// Cached `zig version` of the configured Zig, keyed by zig path, PATH,
    /// and executable identity (see src/infra/toolchain/version_cache.zig).
    toolchain_version_cache: version_cache.State = .{},
    /// Snapshot of the configured Zig's `zig env` output, keyed like the
    /// version cache. Taken at startup and re-taken after a command when the
    /// configured Zig changed; read-only docs tools only read it (see
    /// src/infra/toolchain/env.zig).
    toolchain_env_cache: toolchain_env.Cache = .{},
    observability: observability.State = .{},
    runtime_ux: runtime_ux.State = .{},
    protocol_client: ?app_ports.ProtocolClient = null,
    active_cancellation: ?app_ports.CancellationToken = null,
    /// Trace context of the MCP request being served (set per call by the MCP
    /// adapter when the request carried a valid `_meta.traceparent`); command
    /// runners hand it to spawned commands as `TRACEPARENT`/`TRACESTATE`.
    active_trace: ?app_ports.TraceEnvironment = null,
    /// Owned child-process environments built at startup from the parent
    /// environment and the shared allowlist (see src/domain/process_env.zig).
    /// Null in tests that do not wire it: managed commands then inherit the
    /// test process environment and untrusted commands get an empty one.
    child_env: ?child_env_mod.ChildEnv = null,
    temp_counter: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    /// HTTP bearer-token posture (mode, token source, token file path) for
    /// the trust manifest and HTTP status. Borrows bootstrap/http_auth.zig
    /// state that outlives the runtime; never holds the token.
    http_auth: app_context.HttpAuthView = .{},

    /// Releases runtime-owned caches, ZLS state, and parsed configuration.
    /// Deinit order matches reverse dependency: caches before ZLS state before config.
    pub fn deinit(self: *App) void {
        self.analysis_cache.deinit(self.allocator);
        self.semantic_index_cache.deinit(self.allocator);
        self.toolchain_version_cache.deinit(self.allocator);
        self.toolchain_env_cache.deinit(self.allocator);
        self.zls.deinit(self.allocator);
        if (self.child_env) |*env| env.deinit();
        self.config.deinit(self.allocator);
    }

    /// Borrowed child environments for spawned commands, or null when unset.
    pub fn childEnv(self: *const App) ?*const child_env_mod.ChildEnv {
        return if (self.child_env) |*env| env else null;
    }

    /// PATH that managed child processes resolve a bare `zig` against, or
    /// null when no child environment was built (tests).
    pub fn managedPath(self: *const App) ?[]const u8 {
        const env = self.childEnv() orelse return null;
        return env.allowlist_map.get("PATH");
    }
};
