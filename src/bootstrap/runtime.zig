//! Bootstraps process-scoped dependencies and starts the selected MCP transport.
const std = @import("std");
const builtin = @import("builtin");

const config_mod = @import("config.zig");
const child_env_mod = @import("../infra/process/child_env.zig");
const audit = @import("../infra/observability/audit.zig");
const cli_adapter = @import("../adapters/cli/root.zig");
const command_mod = @import("../infra/process/command.zig");
const doctor_usecase = @import("../app/usecases/environment/doctor.zig");
const http_auth_mod = @import("http_auth.zig");
const logging = @import("../infra/observability/logging.zig");
const mcp_server = @import("../adapters/mcp/server.zig");
const runtime_mod = @import("runtime_state.zig");
const mcp_registration = @import("../adapters/mcp/registration.zig");
const mcp_prompts = @import("../adapters/mcp/prompts.zig");
const mcp_resources = @import("../adapters/mcp/resources.zig");
const trust_usecase = @import("../app/usecases/environment/trust.zig");
const version_cache = @import("../infra/toolchain/version_cache.zig");
const runtime_ports_mod = @import("runtime_ports.zig");
const workspace_mod = @import("../infra/workspace/workspace.zig");
const workspace_scope = @import("../domain/workspace_scope.zig");
const LspClient = @import("../infra/zls/client.zig").LspClient;
const DocumentState = @import("../infra/zls/documents.zig").DocumentState;
const version = @import("../manifest/version.zig").string;
const ZlsProcess = @import("../infra/zls/process.zig").ZlsProcess;
const zls_session = @import("../infra/zls/session.zig");

const App = runtime_mod.App;

/// `serverInfo.icons` advertised in `initialize`.
const server_icons = [_]mcp_server.Icon{.{
    .src = config_mod.server_icon_data_uri,
    .mimeType = "image/svg+xml",
    .sizes = &.{"any"},
}};

/// Routes runtime log lines into the MCP server, which sends the ones the
/// client's `logging/setLevel` admits as `notifications/message`.
const ServerLogBridge = struct {
    server: *mcp_server.Server,
    io: std.Io,

    fn target(self: *ServerLogBridge) logging.Forwarder.Target {
        return .{ .context = self, .wants = wants, .emit = emit };
    }

    fn wants(context: *anyopaque, level: logging.Level) bool {
        const self: *ServerLogBridge = @ptrCast(@alignCast(context));
        return self.server.wantsLog(protocolLevel(level));
    }

    fn emit(context: *anyopaque, level: logging.Level, component: []const u8, message: []const u8) void {
        const self: *ServerLogBridge = @ptrCast(@alignCast(context));
        self.server.forwardLog(self.io, protocolLevel(level), component, message);
    }

    fn protocolLevel(level: logging.Level) mcp_server.LogLevel {
        return switch (level) {
            .debug => .debug,
            .info => .info,
            .warn => .warning,
            .err, .off => .@"error",
        };
    }
};

/// Initializes runtime state and serves either explicit CLI mode or the default MCP transport.
pub fn run(init: std.process.Init) !cli_adapter.ExitCode {
    const allocator = init.gpa;
    var args_arena_state = std.heap.ArenaAllocator.init(allocator);
    defer args_arena_state.deinit();
    const args_arena = args_arena_state.allocator();
    const args = try init.minimal.args.toSlice(args_arena);
    if (cli_adapter.isInvocation(args)) return runCli(init, args);

    var startup = StartupTimeline.init(init.io);

    const config_started = startup.begin();
    var cfg = config_mod.parse(allocator, init.io, args) catch |err| return handleConfigParseError(init.io, err);
    startup.end("config_parse", config_started);
    // Every copy of the logger (runtime, ZLS session, document state) shares
    // this forwarder; the MCP server attaches once it exists, so runtime log
    // lines also reach the client as `notifications/message`.
    var log_forwarder: logging.Forwarder = .{};
    const logger = logging.Logger.stderr(init.io).withForwarder(&log_forwarder);
    var cfg_owned = true;
    defer if (cfg_owned) cfg.deinit(allocator);

    const workspace_started = startup.begin();
    if (try refuseBroadWorkspaceToStderr(allocator, init.io, homeDirectory(init.environ_map), &cfg)) |exit_code| return exit_code;
    var ws = workspace_mod.Workspace.init(allocator, init.io, cfg.workspace, cfg.cache_dir) catch |err| {
        logger.warn("main", "workspace resolution failed for `{s}`: {}", .{ cfg.workspace, err });
        return err;
    };
    startup.end("workspace_resolution", workspace_started);
    defer ws.deinit();

    // HTTP bearer auth is resolved before anything slow starts, so a bad
    // --http-token-file fails at once. The token file itself is written only
    // after the listener binds (see http_auth.zig).
    var http_auth: ?http_auth_mod.HttpAuth = null;
    defer if (http_auth) |*auth| auth.deinit();
    if (cfg.transport == .http) {
        http_auth = prepareHttpAuthToStderr(allocator, init.io, &cfg, ws.cache_root) catch |err| switch (err) {
            error.InvalidHttpTokenFile => return .invalid_args,
            else => |e| return e,
        };
    }

    // ZLS process/client/document state are infra-owned and must outlive app runtime references.
    // The nullable optionals start nil; zls_session.start fills them on first successful connect.
    // Slots pass pointers-to-optionals so the session layer can replace them on restart.
    var zls_proc: ?ZlsProcess = null;
    defer if (zls_proc) |*proc| proc.deinit();
    var lsp_client: ?LspClient = null;
    defer if (lsp_client) |*client| client.deinit();
    var doc_state: ?DocumentState = null;
    defer if (doc_state) |*docs_state| docs_state.deinit();

    // App captures shared runtime state; deinit closes caches/sessions in reverse dependency order.
    // cfg_owned tracks whether App.deinit or this scope is responsible for cfg.deinit.
    const runtime_started = startup.begin();
    var runtime = App{
        .allocator = allocator,
        .io = init.io,
        .logger = logger,
        .config = cfg,
        .workspace = ws,
        // Spawned commands get the allowlisted environment (or, with
        // --inherit-env, the full one for zigars-managed commands only).
        .child_env = try child_env_mod.ChildEnv.init(allocator, init.environ_map, if (cfg.inherit_env) .inherit else .allowlist),
        .zls_slots = .{
            .process = &zls_proc,
            .client = &lsp_client,
            .documents = &doc_state,
        },
        // Runtime jobs stamp wall-clock creation/update times so MCP task
        // `createdAt`/`lastUpdatedAt` are real RFC 3339 timestamps.
        .runtime_ux = .{ .wall_clock = .{ .io = init.io } },
        .http_auth = if (http_auth) |*auth| auth.view() else .{},
    };
    startup.end("runtime_state_init", runtime_started);
    cfg_owned = false;
    defer runtime.deinit();
    startup.replay(&runtime.observability);

    var audit_writer: ?audit.Writer = null;
    defer if (audit_writer) |*writer| writer.deinit(allocator);
    if (runtime.config.audit_log_path) |audit_path| {
        const audit_started = startup.begin();
        // The audit log is generated output: it may not replace or extend
        // protected source or anything under `.git/`.
        const resolved_audit_path = try runtime.workspace.resolveArtifactOutput(audit_path);
        defer allocator.free(resolved_audit_path);
        if (runtime.config.audit_log_mode == .full) {
            try stderrPrint(init.io, "zigars: WARNING: --audit-log-mode full records raw MCP payloads, including user prompts and tool arguments. Use only for intentional local forensic debugging.\n", .{});
        }
        audit_writer = try audit.Writer.init(allocator, init.io, resolved_audit_path, runtime.config.audit_log_mode);
        runtime.observability.recordAuditEnabled(runtime.config.audit_log_mode.text(), audit_writer.?.path);
        startup.end("audit_log_setup", audit_started);
        runtime.observability.recordStartupPhase("audit_log_setup", startup.lastStartMs(), startup.lastDurationMs());
    }

    runtime.logger.info("main", "workspace: {s}", .{ws.root});
    const preflight_started = startup.begin();
    warnOnZigVersionPreflight(&runtime);
    startup.end("zig_version_preflight", preflight_started);
    runtime.observability.recordStartupPhase("zig_version_preflight", startup.lastStartMs(), startup.lastDurationMs());
    const zls_started = startup.begin();
    zls_session.start(&runtime.zls, runtime.zls_slots, .{
        .allocator = runtime.allocator,
        .io = runtime.io,
        .workspace_root = runtime.workspace.root,
        .zls_path = runtime.config.zls_path,
        .zig_path = runtime.config.zig_path,
        .zls_timeout_ms = runtime.config.zls_timeout_ms,
        .logger = runtime.logger,
        .observability = &runtime.observability,
        .environ_map = if (runtime.childEnv()) |env| env.forManagedCommands() else null,
    }) catch |err| {
        runtime.zls.status = @errorName(err);
        runtime.zls.last_failure = @errorName(err);
        runtime.observability.recordZlsStatus(runtime.zls.status, runtime.zls.last_failure, runtime.zls.restart_attempts);
        runtime.logger.warn("main", "zls disabled: {}", .{err});
    };
    startup.end("zls_spawn_initialize", zls_started);
    runtime.observability.recordStartupPhase("zls_spawn_initialize", startup.lastStartMs(), startup.lastDurationMs());
    logZlsSession(runtime.logger, runtime.zls.client != null, runtime.zls.status);

    const server_started = startup.begin();
    var server = mcp_server.Server.init(allocator, .{
        .name = "zigars",
        .version = version,
        .title = "Zigars",
        .description = "Comprehensive deterministic MCP server for Zig application development.",
        .icons = &server_icons,
        .instructions = config_mod.serverInstructions(runtime.config.profile),
        .trustManifestUri = trust_usecase.trust_manifest_uri,
    });
    defer server.deinit();
    server.setObservability(runtime.observability.recorder());
    server.setStartupStart(startup.started_ns);
    if (audit_writer) |*writer| server.setAuditSink(writer.sink());
    startup.end("server_state_init", server_started);
    runtime.observability.recordStartupPhase("server_state_init", startup.lastStartMs(), startup.lastDurationMs());

    const registration_started = startup.begin();
    server.enableLogging();
    try mcp_registration.registerTools(&server, &runtime, runtime_ports_mod.RuntimePorts, runtime_ports_mod.Options, recordMcpToolCall);
    startup.end("manifest_tool_registration", registration_started);
    runtime.observability.recordStartupPhase("manifest_tool_registration", startup.lastStartMs(), startup.lastDurationMs());

    const resource_prompt_started = startup.begin();
    var runtime_ports = runtime_ports_mod.RuntimePorts.init(&runtime, .{ .workspace_read_resolution = .input });
    try mcp_resources.registerResources(&server, &runtime_ports);
    try mcp_prompts.registerPrompts(&server, &runtime_ports);
    startup.end("resource_prompt_registration", resource_prompt_started);
    runtime.observability.recordStartupPhase("resource_prompt_registration", startup.lastStartMs(), startup.lastDurationMs());

    const capability_started = startup.begin();
    server.enableCompletions();
    server.enableResourceSubscriptions();
    server.enableTasks(&runtime.runtime_ux);
    var log_bridge: ServerLogBridge = .{ .server = &server, .io = init.io };
    log_forwarder.attach(log_bridge.target());
    // Runs before `server.deinit` (defers unwind in reverse).
    defer log_forwarder.detach();
    startup.end("server_ready", capability_started);
    runtime.observability.recordStartupPhase("server_ready", startup.lastStartMs(), startup.lastDurationMs());

    // Transport selection is the final bootstrap contract boundary before entering request serving.
    switch (cfg.transport) {
        .stdio => try server.run(init.io, allocator, .stdio),
        .http => {
            // Resolved above for every HTTP run.
            const auth = &http_auth.?;
            try server.run(init.io, allocator, .{ .http = .{
                .host = cfg.host,
                .port = cfg.port,
                .auth = auth.auth,
                .on_bound = auth.boundHook(),
            } });
        },
    }
    return .success;
}

/// Executes explicit CLI mode as a one-shot JSON reporting surface over app use cases.
fn runCli(init: std.process.Init, args: []const []const u8) !cli_adapter.ExitCode {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const allocator = init.gpa;
    const invocation = cli_adapter.parse(args) catch |err| {
        cli_adapter.writeParseDiagnostic(init.io, err) catch {};
        return cli_adapter.parseErrorExitCode(err);
    };

    var cfg = configFromCli(allocator, init.io, invocation) catch |err| {
        cli_adapter.stderrPrint(init.io, "zigars cli: invalid configuration: {s}\n", .{@errorName(err)}) catch {};
        return cliConfigExitCode(err);
    };
    var cfg_owned = true;
    defer if (cfg_owned) cfg.deinit(allocator);

    var ws = workspace_mod.Workspace.init(allocator, init.io, cfg.workspace, cfg.cache_dir) catch |err| {
        cli_adapter.stderrPrint(init.io, "zigars cli: workspace error: {s}\n", .{@errorName(err)}) catch {};
        return cliWorkspaceExitCode(err);
    };
    defer ws.deinit();

    var runtime = App{
        .allocator = allocator,
        .io = init.io,
        .logger = logging.Logger.disabled(),
        .config = cfg,
        .workspace = ws,
        .runtime_ux = .{ .wall_clock = .{ .io = init.io } },
        .child_env = try child_env_mod.ChildEnv.init(allocator, init.environ_map, if (cfg.inherit_env) .inherit else .allowlist),
    };
    cfg_owned = false;
    defer runtime.deinit();

    var runtime_ports = runtime_ports_mod.RuntimePorts.init(&runtime, .{ .workspace_read_resolution = .input });
    var json_arena_state = std.heap.ArenaAllocator.init(allocator);
    defer json_arena_state.deinit();
    const json_allocator = json_arena_state.allocator();

    const value = cli_adapter.renderValue(json_allocator, runtime_ports.context(), invocation) catch |err| {
        cli_adapter.stderrPrint(init.io, "zigars cli: fatal internal error while rendering {s}: {s}\n", .{ invocation.command.label(), @errorName(err) }) catch {};
        return .fatal_internal;
    };
    const bytes = cli_adapter.stringifyAlloc(json_allocator, value) catch |err| {
        cli_adapter.stderrPrint(init.io, "zigars cli: fatal internal error while serializing {s}: {s}\n", .{ invocation.command.label(), @errorName(err) }) catch {};
        return .fatal_internal;
    };
    cli_adapter.stdoutWrite(init.io, bytes) catch |err| {
        cli_adapter.stderrPrint(init.io, "zigars cli: fatal internal error while writing stdout: {s}\n", .{@errorName(err)}) catch {};
        return .fatal_internal;
    };
    return .success;
}

/// `http_auth_mod.prepare` with its diagnostics written to stderr.
fn prepareHttpAuthToStderr(allocator: std.mem.Allocator, io: std.Io, cfg: *const config_mod.Config, cache_root: []const u8) http_auth_mod.PrepareError!http_auth_mod.HttpAuth {
    var buffer: [2048]u8 = undefined;
    var writer = std.Io.File.stderr().writerStreaming(io, &buffer);
    defer writer.interface.flush() catch {};
    return http_auth_mod.prepare(allocator, io, cfg, cache_root, &writer.interface);
}

/// The user's home directory as the environment reports it: `USERPROFILE`
/// (then `HOME`) on Windows, `HOME` elsewhere. Null when unset.
fn homeDirectory(environ_map: *const std.process.Environ.Map) ?[]const u8 {
    if (builtin.os.tag == .windows) {
        if (environ_map.get("USERPROFILE")) |profile| if (profile.len > 0) return profile;
    }
    return environ_map.get("HOME");
}

/// `refuseBroadWorkspace` with its diagnostic written to stderr.
fn refuseBroadWorkspaceToStderr(allocator: std.mem.Allocator, io: std.Io, home: ?[]const u8, cfg: *const config_mod.Config) !?cli_adapter.ExitCode {
    var buffer: [2048]u8 = undefined;
    var writer = std.Io.File.stderr().writerStreaming(io, &buffer);
    defer writer.interface.flush() catch {};
    return refuseBroadWorkspace(allocator, io, home, cfg, &writer.interface);
}

/// Refuses to serve a workspace that is too broad (src/domain/workspace_scope.zig):
/// a filesystem root, the home directory, or a directory containing it. Writes
/// the reason to `diagnostics` and returns the exit code to stop with, or null
/// to continue. `--allow-broad-workspace` turns a home-directory refusal into
/// a warning; a filesystem root is always refused. A root that does not
/// canonicalize is left to Workspace.init, which reports it.
fn refuseBroadWorkspace(allocator: std.mem.Allocator, io: std.Io, home: ?[]const u8, cfg: *const config_mod.Config, diagnostics: *std.Io.Writer) !?cli_adapter.ExitCode {
    const root = workspace_mod.canonicalRoot(allocator, io, cfg.workspace) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer allocator.free(root);
    const scope = (try workspace_mod.broadScope(allocator, io, root, home)) orelse return null;
    const serve = broadWorkspaceAllowed(scope, cfg.allow_broad_workspace);
    writeBroadWorkspaceMessage(diagnostics, scope, root, home, serve) catch {};
    return if (serve) null else .workspace_error;
}

/// Whether a broad workspace is served: only an overridable scope, and only
/// with `--allow-broad-workspace`.
fn broadWorkspaceAllowed(scope: workspace_scope.BroadWorkspace, allow_broad_workspace: bool) bool {
    return allow_broad_workspace and scope.overridable();
}

/// Writes the stderr diagnostic for a broad workspace: a refusal naming the
/// remedy, or, when `served`, a warning that the override is in effect.
fn writeBroadWorkspaceMessage(writer: *std.Io.Writer, scope: workspace_scope.BroadWorkspace, root: []const u8, home: ?[]const u8, served: bool) !void {
    const what: []const u8 = switch (scope) {
        .filesystem_root => "a filesystem root",
        .home_directory => "your home directory",
        .contains_home_directory => "a directory that contains your home directory",
    };
    if (served) {
        try writer.print("zigars: WARNING: serving `{s}`, {s}, because --allow-broad-workspace is set; every file under it (SSH keys, credentials, shell history, dotfiles) is inside the workspace sandbox.\n", .{ root, what });
        return;
    }
    try writer.print("zigars: refusing to serve `{s}` as the workspace: it is {s}", .{ root, what });
    if (scope == .contains_home_directory) {
        if (home) |home_dir| try writer.print(" (`{s}`)", .{home_dir});
    }
    try writer.writeAll(", so every file under it (SSH keys, credentials, shell history, dotfiles) would be inside the workspace sandbox.\n");
    if (scope.overridable()) {
        try writer.writeAll("zigars: pass --workspace <your Zig project directory>, or --allow-broad-workspace to serve it anyway.\n");
    } else {
        try writer.writeAll("zigars: pass --workspace <your Zig project directory>; --allow-broad-workspace does not apply to filesystem roots.\n");
    }
}

/// Reuses the server config parser for shared CLI process configuration.
fn configFromCli(allocator: std.mem.Allocator, io: std.Io, invocation: cli_adapter.Invocation) !config_mod.Config {
    var config_args: std.ArrayList([]const u8) = .empty;
    defer config_args.deinit(allocator);
    try cli_adapter.appendConfigArgs(allocator, &config_args, invocation);
    return config_mod.parse(allocator, io, config_args.items);
}

fn cliConfigExitCode(err: anyerror) cli_adapter.ExitCode {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return switch (err) {
        error.MissingValue,
        error.UnknownArgument,
        error.UnexpectedFlagValue,
        error.InvalidPort,
        error.InvalidTimeout,
        error.InvalidTransport,
        error.InvalidAuditLogMode,
        error.InvalidAuditLogPath,
        error.InvalidProfile,
        error.EmptyFlagValue,
        error.UnsafeHttpHost,
        error.ConflictingHttpAuth,
        error.UnexpandedPlaceholder,
        => .invalid_args,
        else => .fatal_internal,
    };
}

fn cliWorkspaceExitCode(err: anyerror) cli_adapter.ExitCode {
    return switch (err) {
        error.OutOfMemory => .fatal_internal,
        else => .workspace_error,
    };
}

// Lightweight startup phase recorder. Phases are buffered and replayed into the
// observability state once the runtime is fully initialised, so early-startup
// timing does not require the observability state to be ready yet.
const StartupTimeline = struct {
    io: std.Io,
    started_ns: i128,
    // Fixed-size ring; phases beyond the limit are silently dropped.
    phases: [16]Phase = @splat(.{}),
    phase_count: usize = 0,
    last_start_ms: u64 = 0,
    last_duration_ms: u64 = 0,

    const Phase = struct {
        name: []const u8 = "",
        start_ms: u64 = 0,
        duration_ms: u64 = 0,
    };

    fn init(io: std.Io) StartupTimeline {
        return .{
            .io = io,
            .started_ns = monotonicNowNs(io),
        };
    }

    fn begin(self: *StartupTimeline) i128 {
        return monotonicNowNs(self.io);
    }

    fn end(self: *StartupTimeline, name: []const u8, phase_started_ns: i128) void {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const now_ns = monotonicNowNs(self.io);
        const phase = Phase{
            .name = name,
            .start_ms = elapsedMs(self.started_ns, phase_started_ns),
            .duration_ms = elapsedMs(phase_started_ns, now_ns),
        };
        self.last_start_ms = phase.start_ms;
        self.last_duration_ms = phase.duration_ms;
        if (self.phase_count < self.phases.len) {
            self.phases[self.phase_count] = phase;
            self.phase_count += 1;
        }
    }

    fn replay(self: *const StartupTimeline, state: anytype) void {
        for (self.phases[0..self.phase_count]) |phase| {
            state.recordStartupPhase(phase.name, phase.start_ms, phase.duration_ms);
        }
    }

    fn lastStartMs(self: *const StartupTimeline) u64 {
        return self.last_start_ms;
    }

    fn lastDurationMs(self: *const StartupTimeline) u64 {
        return self.last_duration_ms;
    }
};

fn monotonicNowNs(io: std.Io) i128 {
    return std.Io.Clock.now(.awake, io).nanoseconds;
}

// Saturates at maxInt rather than panicking; startup phases taking longer than ~584 million years
// are treated as "very long" rather than causing an overflow trap in ReleaseSafe.
fn elapsedMs(start_ns: i128, end_ns: i128) u64 {
    if (end_ns <= start_ns) return 0;
    const milliseconds = @divTrunc(end_ns - start_ns, std.time.ns_per_ms);
    return std.math.cast(u64, milliseconds) orelse std.math.maxInt(u64);
}

/// Emits a startup warning when the configured Zig cannot satisfy build.zig.zon.
fn warnOnZigVersionPreflight(runtime: *App) void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const build_zon = runtime.workspace.readFileAlloc(runtime.io, "build.zig.zon", 256 * 1024) catch |err| switch (err) {
        error.FileNotFound, error.PathOutsideWorkspace, error.EmptyPath, error.UnsafeWindowsPath => return,
        else => {
            runtime.logger.warn("main", "zig_version_preflight unavailable: could not read build.zig.zon ({s})", .{@errorName(err)});
            return;
        },
    };
    defer runtime.allocator.free(build_zon);
    const required_minimum = doctor_usecase.minimumZigVersionFromBuildZon(build_zon) orelse return;

    var result = command_mod.runWithOutputLimitCancellableEnv(
        runtime.allocator,
        runtime.io,
        runtime.workspace.root,
        &.{ runtime.config.zig_path, "version" },
        @min(runtime.config.timeout_ms, 5000),
        64 * 1024,
        64 * 1024,
        null,
        if (runtime.childEnv()) |env| env.forManagedCommands() else null,
    ) catch |err| {
        const preflight = doctor_usecase.zigVersionPreflight(runtime.allocator, .{
            .zig_path = runtime.config.zig_path,
            .required_minimum = required_minimum,
            .unavailable_reason = @errorName(err),
        }) catch return;
        defer preflight.deinit(runtime.allocator);
        runtime.logger.warn("main", "zig_version_preflight {s}: {s}", .{ preflight.status, preflight.resolution });
        return;
    };
    defer result.deinit(runtime.allocator);
    // Seed the parser/toolchain version cache so parser-backed tools and
    // cache-only readers (workspace info, resources) know the project Zig
    // without running `zig version` again.
    if (result.succeeded()) version_cache.seed(runtime.allocator, &runtime.toolchain_version_cache, runtime.io, runtime.config.zig_path, runtime.managedPath(), result.stdout) catch {};

    const stderr_reason = std.mem.trim(u8, if (result.stderr.len > 0) result.stderr else termName(result.term), " \t\r\n");
    const preflight = doctor_usecase.zigVersionPreflight(runtime.allocator, .{
        .zig_path = runtime.config.zig_path,
        .observed_version = std.mem.trim(u8, result.stdout, " \t\r\n"),
        .required_minimum = required_minimum,
        .unavailable_reason = if (result.succeeded()) null else stderr_reason,
    }) catch return;
    defer preflight.deinit(runtime.allocator);
    const should_warn = if (preflight.ok) |ok| !ok else true;
    if (should_warn) {
        runtime.logger.warn("main", "zig_version_preflight {s}: {s}", .{ preflight.status, preflight.resolution });
    }
}

/// Stable process termination label for startup preflight diagnostics.
fn termName(term: std.process.Child.Term) []const u8 {
    return switch (term) {
        .exited => "exited",
        .signal => "signal",
        .stopped => "stopped",
        .unknown => "unknown",
    };
}

/// MCP tool callbacks update runtime observability counters without crossing into app use-case logic.
fn recordMcpToolCall(runtime: *App, name: []const u8, duration_ms: u64, is_error: bool, correlation: anytype) void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (correlation) |context| {
        runtime.observability.recordToolCallWithCorrelation(name, duration_ms, is_error, .{
            .mcp_request_id_type = context.request_id.typeName(),
            .mcp_request_id_value = context.request_id.valueString(),
            .trace_id = context.traceId(),
            .span_id = context.spanId(),
            .parent_span_id = context.parent_span_id,
            .tool_call_id = context.toolCallId(),
        });
        return;
    }
    runtime.observability.recordToolCall(name, duration_ms, is_error);
}

/// Config parse exits are normalized at the process boundary so transports never start on invalid startup state.
fn handleConfigParseError(io: std.Io, err: anyerror) !cli_adapter.ExitCode {
    // Translate internal outcomes into protocol-facing responses without leaking internal details.
    switch (err) {
        error.HelpRequested => {
            try stderrPrint(io, "{s}", .{config_mod.usage()});
            return .success;
        },
        error.VersionRequested => {
            try stderrPrint(io, "zigars " ++ version ++ "\n", .{});
            return .success;
        },
        else => {
            if (config_mod.parseErrorHint(err)) |hint| {
                try stderrPrint(io, "zigars: {s}: {s}\n\n{s}", .{ @errorName(err), hint, config_mod.usage() });
            } else {
                try stderrPrint(io, "zigars: {s}\n\n{s}", .{ @errorName(err), config_mod.usage() });
            }
            return err;
        },
    }
}

/// Runtime logs only successful ZLS session state to avoid duplicate "disabled" logs from startup failures.
fn logZlsSession(logger: logging.Logger, client_present: bool, status: []const u8) void {
    if (client_present) {
        logger.info("main", "zls session: {s}", .{status});
    }
}

/// Writes directly to stderr so startup diagnostics remain visible before server logging is fully active.
fn stderrPrint(io: std.Io, comptime fmt: []const u8, args: anytype) !void {
    var buffer: [4096]u8 = undefined;
    var writer = std.Io.File.stderr().writerStreaming(io, &buffer);
    try writer.interface.print(fmt, args);
    try writer.interface.flush();
}

test "bootstrap runtime handles config parse exits" {
    try std.testing.expectEqual(cli_adapter.ExitCode.success, try handleConfigParseError(std.testing.io, error.HelpRequested));
    try std.testing.expectEqual(cli_adapter.ExitCode.success, try handleConfigParseError(std.testing.io, error.VersionRequested));
    try std.testing.expectError(error.UnknownArgument, handleConfigParseError(std.testing.io, error.UnknownArgument));
}

test "bootstrap cli maps configuration and workspace failures to stable exit codes" {
    try std.testing.expectEqual(cli_adapter.ExitCode.invalid_args, cliConfigExitCode(error.InvalidTimeout));
    try std.testing.expectEqual(cli_adapter.ExitCode.fatal_internal, cliConfigExitCode(error.OutOfMemory));
    try std.testing.expectEqual(cli_adapter.ExitCode.workspace_error, cliWorkspaceExitCode(error.PathOutsideWorkspace));
    try std.testing.expectEqual(cli_adapter.ExitCode.workspace_error, cliWorkspaceExitCode(error.FileNotFound));
    try std.testing.expectEqual(cli_adapter.ExitCode.fatal_internal, cliWorkspaceExitCode(error.OutOfMemory));
}

test "bootstrap runtime zls session logging helper is side-effect safe when disabled" {
    logZlsSession(logging.Logger.disabled(), false, "disabled");
    logZlsSession(logging.Logger.disabled(), true, "connected");
}

test "bootstrap runtime stderr printer flushes formatted text" {
    try stderrPrint(std.testing.io, "zigars runtime stderr smoke {d}\n", .{@as(u8, 1)});
}

test "bootstrap refuses broad workspaces unless the home-directory override applies" {
    try std.testing.expect(!broadWorkspaceAllowed(.home_directory, false));
    try std.testing.expect(broadWorkspaceAllowed(.home_directory, true));
    try std.testing.expect(broadWorkspaceAllowed(.contains_home_directory, true));
    try std.testing.expect(!broadWorkspaceAllowed(.filesystem_root, true));
    try std.testing.expect(!broadWorkspaceAllowed(.filesystem_root, false));
    try std.testing.expectEqual(cli_adapter.ExitCode.invalid_args, cliConfigExitCode(error.UnexpandedPlaceholder));
}

test "bootstrap broad workspace diagnostics name the root and the remedy" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    try writeBroadWorkspaceMessage(&aw.writer, .home_directory, "/home/me", "/home/me", false);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "refusing to serve `/home/me` as the workspace: it is your home directory") != null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "--allow-broad-workspace to serve it anyway") != null);
    aw.clearRetainingCapacity();

    try writeBroadWorkspaceMessage(&aw.writer, .contains_home_directory, "/home", "/home/me", false);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "contains your home directory (`/home/me`)") != null);
    aw.clearRetainingCapacity();

    try writeBroadWorkspaceMessage(&aw.writer, .filesystem_root, "/", null, false);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "it is a filesystem root") != null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "does not apply to filesystem roots") != null);
    aw.clearRetainingCapacity();

    try writeBroadWorkspaceMessage(&aw.writer, .home_directory, "/home/me", "/home/me", true);
    try std.testing.expect(std.mem.startsWith(u8, aw.written(), "zigars: WARNING: serving `/home/me`, your home directory, because --allow-broad-workspace is set"));
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "refusing") == null);
}

test "bootstrap refuseBroadWorkspace refuses a home workspace and honors the override" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/proj");
    const base = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(base);
    const home = try std.fs.path.join(allocator, &.{ base, "home" });
    defer allocator.free(home);
    const project = try std.fs.path.join(allocator, &.{ home, "proj" });
    defer allocator.free(project);

    var diagnostics: std.Io.Writer.Allocating = .init(allocator);
    defer diagnostics.deinit();

    var home_cfg = try config_mod.parse(allocator, io, &.{ "zigars", "--workspace", home });
    defer home_cfg.deinit(allocator);
    try std.testing.expectEqual(@as(?cli_adapter.ExitCode, .workspace_error), try refuseBroadWorkspace(allocator, io, home, &home_cfg, &diagnostics.writer));
    try std.testing.expect(std.mem.indexOf(u8, diagnostics.written(), "refusing to serve") != null);
    try std.testing.expect(std.mem.indexOf(u8, diagnostics.written(), home) != null);
    diagnostics.clearRetainingCapacity();

    // Without a known home directory only filesystem roots are refused.
    try std.testing.expectEqual(@as(?cli_adapter.ExitCode, null), try refuseBroadWorkspace(allocator, io, null, &home_cfg, &diagnostics.writer));
    try std.testing.expectEqual(@as(usize, 0), diagnostics.written().len);

    var allowed_cfg = try config_mod.parse(allocator, io, &.{ "zigars", "--workspace", home, "--allow-broad-workspace" });
    defer allowed_cfg.deinit(allocator);
    try std.testing.expectEqual(@as(?cli_adapter.ExitCode, null), try refuseBroadWorkspace(allocator, io, home, &allowed_cfg, &diagnostics.writer));
    try std.testing.expect(std.mem.startsWith(u8, diagnostics.written(), "zigars: WARNING: serving"));
    diagnostics.clearRetainingCapacity();

    var project_cfg = try config_mod.parse(allocator, io, &.{ "zigars", "--workspace", project });
    defer project_cfg.deinit(allocator);
    try std.testing.expectEqual(@as(?cli_adapter.ExitCode, null), try refuseBroadWorkspace(allocator, io, home, &project_cfg, &diagnostics.writer));
    try std.testing.expectEqual(@as(usize, 0), diagnostics.written().len);

    var root_cfg = try config_mod.parse(allocator, io, &.{ "zigars", "--workspace", "/", "--allow-broad-workspace" });
    defer root_cfg.deinit(allocator);
    try std.testing.expectEqual(@as(?cli_adapter.ExitCode, .workspace_error), try refuseBroadWorkspace(allocator, io, home, &root_cfg, &diagnostics.writer));
    try std.testing.expect(std.mem.indexOf(u8, diagnostics.written(), "does not apply to filesystem roots") != null);
    diagnostics.clearRetainingCapacity();

    // A workspace that does not exist is left to Workspace.init to report.
    const missing = try std.fs.path.join(allocator, &.{ base, "missing" });
    defer allocator.free(missing);
    var missing_cfg = try config_mod.parse(allocator, io, &.{ "zigars", "--workspace", missing });
    defer missing_cfg.deinit(allocator);
    try std.testing.expectEqual(@as(?cli_adapter.ExitCode, null), try refuseBroadWorkspace(allocator, io, home, &missing_cfg, &diagnostics.writer));
    try std.testing.expectEqual(@as(usize, 0), diagnostics.written().len);
}
