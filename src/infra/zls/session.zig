//! ZLS session management: start, stop, restart, and readiness gating.
//! Owns the lifecycle of ZlsProcess, LspClient, and DocumentState through
//! caller-provided optional slots so runtime composition retains ownership.
//! Every teardown is bounded: the client asks ZLS to shut down for a short
//! time, then the process tree is ended, so a ZLS that hangs during
//! `initialize` or ignores `shutdown` cannot hold up startup, a restart, or
//! server exit.
//! Individual std-library bindings are imported directly by name to avoid
//! a top-level namespace alias that release hygiene forbids in this file.
const logging = @import("../observability/logging.zig");
const observability = @import("../observability/state.zig");
const uri_util = @import("uri.zig");
const DocumentState = @import("documents.zig").DocumentState;
const LspClient = @import("client.zig").LspClient;
const ZlsProcess = @import("process.zig").ZlsProcess;

const Allocator = @import("std").mem.Allocator;
const fs = @import("std").fs;
const heap = @import("std").heap;
const Io = @import("std").Io;
const EnvironMap = @import("std").process.Environ.Map;
const mem = @import("std").mem;
const testing = @import("std").testing;

/// Optional storage pointers that let runtime composition own the ZLS objects.
/// A nil slot means the caller has not provided that storage; any session
/// function that needs it returns NotConnected.
pub const Slots = struct {
    process: ?*?ZlsProcess = null,
    client: ?*?LspClient = null,
    documents: ?*?DocumentState = null,

    /// Asserts that all three slots are non-nil; returns NotConnected otherwise.
    fn require(self: Slots) !RequiredSlots {
        return .{
            .process = self.process orelse return error.NotConnected,
            .client = self.client orelse return error.NotConnected,
            .documents = self.documents orelse return error.NotConnected,
        };
    }
};

/// Unwrapped slot pointers after require() confirms all three are present.
const RequiredSlots = struct {
    process: *?ZlsProcess,
    client: *?LspClient,
    documents: *?DocumentState,
};

/// Startup configuration and optional observer hooks for ZLS sessions.
/// All fields are read-only after `start`; the allocator must outlive the session.
pub const Config = struct {
    allocator: Allocator,
    io: Io,
    workspace_root: []const u8,
    zls_path: []const u8,
    /// The configured Zig executable. When absolute it is sent to ZLS as
    /// `initializationOptions.zig_exe_path`, so ZLS uses the project
    /// toolchain instead of the first `zig` on PATH (which matters when a
    /// zigars binary drives a project on another Zig release line).
    zig_path: ?[]const u8 = null,
    zls_timeout_ms: i64,
    logger: logging.Logger = .disabled(),
    observability: ?*observability.State = null,
    /// Borrowed child environment for the ZLS process; null inherits the
    /// server environment. Bootstrap passes the allowlisted map.
    environ_map: ?*const EnvironMap = null,
    /// Consecutive restart failures tolerated before the session gives up and
    /// returns `error.ZlsRestartLimitReached` rather than respawning again. A
    /// value of 0 disables the cap (unbounded retries, the pre-guard behavior).
    max_consecutive_failures: usize = 5,
};

/// Borrowed pointers to the live ZLS process, client, and document state.
/// The initialize_response is the only allocation owned by State; free it via deinit.
pub const State = struct {
    process: ?*ZlsProcess = null,
    client: ?*LspClient = null,
    documents: ?*DocumentState = null,
    status: []const u8 = "not started",
    initialize_response: ?[]const u8 = null,
    last_failure: ?[]const u8 = null,
    restart_attempts: usize = 0,
    /// Restart failures since the last successful start. Reset to zero on a
    /// successful `start`, so a session that recovers clears its failure budget;
    /// once it reaches `Config.max_consecutive_failures` the session stops
    /// respawning and `restart`/`ensureReady` return a deterministic
    /// `error.ZlsRestartLimitReached` instead of thrashing the child process.
    consecutive_failures: usize = 0,

    /// Frees the retained initialize response and resets pointers/status.
    pub fn deinit(self: *State, allocator: Allocator) void {
        if (self.initialize_response) |bytes| allocator.free(bytes);
        self.* = .{};
    }

    /// True when a client pointer exists and reports live pipes.
    pub fn running(self: State) bool {
        return if (self.client) |client| client.isRunning() else false;
    }
};

/// How long ZLS gets to exit by itself after it answered `shutdown` and was
/// sent `exit`, before its process tree is terminated.
const exit_grace_ms: i64 = 1000;

/// LspClient terminator: ends the ZLS process tree held in the process slot.
/// A ZLS that never acknowledged `shutdown` is terminated without the grace.
fn stopProcess(ptr: *anyopaque, exit_requested: bool) void {
    const slot: *?ZlsProcess = @ptrCast(@alignCast(ptr));
    if (slot.*) |*proc| proc.stop(if (exit_requested) exit_grace_ms else 0);
}

/// Tears down the client and the ZLS process tree in bounded time and clears
/// both slots. Document state stays in its slot so a later `start` replays it.
fn teardown(required_slots: RequiredSlots) void {
    if (required_slots.client.*) |*client| client.deinit();
    required_slots.client.* = null;
    if (required_slots.process.*) |*proc| proc.deinit();
    required_slots.process.* = null;
}

/// Stops the session for good (server shutdown): joins the client's reader
/// threads and ends the ZLS process tree, in bounded time. Afterwards nothing
/// from this session logs or touches the pipes. Idempotent.
pub fn stop(state: *State, slots: Slots) void {
    const required_slots = slots.require() catch return;
    teardown(required_slots);
    clear(state);
    state.status = "stopped";
}

/// Zeros the borrowed process/client/documents pointers without deinitializing them.
/// Called at the start of `start` to avoid dangling references during slot replacement.
pub fn clear(state: *State) void {
    state.process = null;
    state.client = null;
    state.documents = null;
}

/// Returns the Zig executable to hand ZLS as `zig_exe_path`: the configured
/// path when it is absolute, else null. ZLS rejects relative `zig_exe_path`
/// values, and a bare `zig` resolves through the same PATH either way.
pub fn zlsZigExePath(zig_path: ?[]const u8) ?[]const u8 {
    const path = zig_path orelse return null;
    if (path.len == 0 or !fs.path.isAbsolute(path)) return null;
    return path;
}

/// Starts a fresh ZLS session: spawns the process, connects the LSP client, and
/// creates or replays document state. On error, slots are restored to null.
/// If a DocumentState already exists in its slot, reopenAll is called after connect
/// to replay retained documents into the new session.
pub fn start(state: *State, slots: Slots, config: Config) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const required_slots = try slots.require();
    clear(state);
    required_slots.process.* = ZlsProcess.init(config.allocator, config.io, config.workspace_root, config.zls_path);
    required_slots.process.*.?.environ_map = config.environ_map;
    errdefer {
        if (required_slots.process.*) |*proc| proc.deinit();
        required_slots.process.* = null;
    }
    try required_slots.process.*.?.spawn();

    const stdin = required_slots.process.*.?.getStdin() orelse return error.ZlsPipeUnavailable;
    const stdout = required_slots.process.*.?.getStdout() orelse return error.ZlsPipeUnavailable;
    const stderr = required_slots.process.*.?.getStderr();

    required_slots.client.* = LspClient.initWithTimeout(config.allocator, config.io, config.zls_timeout_ms);
    required_slots.client.*.?.setLogger(config.logger);
    // The client ends the process before it joins its reader threads, so a
    // failed or timed-out handshake below returns without waiting for ZLS.
    required_slots.client.*.?.setTerminator(.{ .ptr = required_slots.process, .stop = stopProcess });
    errdefer {
        if (required_slots.client.*) |*client| client.deinit();
        required_slots.client.* = null;
    }
    // The client owns the pipes from here on, even when `connect` fails, so
    // the process must not close them a second time.
    required_slots.process.*.?.detachPipes();
    try required_slots.client.*.?.connect(stdin, stdout, stderr);

    const workspace_uri = try uri_util.pathToUri(config.allocator, config.workspace_root);
    defer config.allocator.free(workspace_uri);
    const response = try required_slots.client.*.?.initializeWithOptions(config.allocator, workspace_uri, .{
        .zig_exe_path = zlsZigExePath(config.zig_path),
    });
    defer config.allocator.free(response);
    // Dupe into a local first so a dupe OOM cannot leave initialize_response
    // pointing at already-freed memory (state.deinit would then double-free it).
    const copied = try config.allocator.dupe(u8, response);
    errdefer config.allocator.free(copied);
    if (state.initialize_response) |old| config.allocator.free(old);
    state.initialize_response = copied;

    const replay_existing_documents = required_slots.documents.* != null;
    if (required_slots.documents.* == null) {
        required_slots.documents.* = DocumentState.initWithIo(config.allocator, config.workspace_root, config.io);
    }
    required_slots.documents.*.?.setLogger(config.logger);

    state.process = &(required_slots.process.*.?);
    state.client = &(required_slots.client.*.?);
    state.documents = &(required_slots.documents.*.?);
    state.status = "connected";
    state.consecutive_failures = 0;
    recordStatus(state, config);

    if (replay_existing_documents) {
        const reopen_summary = required_slots.documents.*.?.reopenAll(&(required_slots.client.*.?));
        if (reopen_summary.failed > 0 or reopen_summary.skipped > 0) {
            config.logger.warn("session", "document reopen replay had failures: {d} attempted, {d} failed, {d} skipped", .{ reopen_summary.attempted, reopen_summary.failed, reopen_summary.skipped });
        }
    }
}

/// Tears down the current process and client, then starts a fresh ZLS session.
/// On start failure the status is set to the error name and the failure is re-returned.
pub fn restart(state: *State, slots: Slots, config: Config) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const required_slots = try slots.require();

    // Stop respawning once the consecutive-failure budget is exhausted. This
    // turns a persistently broken ZLS (bad binary, unwritable workspace) into a
    // deterministic terminal error instead of an unbounded restart storm that
    // races concurrent readiness checks. A successful start in `start` clears
    // the counter, so transient failures still self-heal.
    if (config.max_consecutive_failures > 0 and state.consecutive_failures >= config.max_consecutive_failures) {
        state.status = "restart limit reached";
        state.last_failure = "restart limit reached";
        recordStatus(state, config);
        return error.ZlsRestartLimitReached;
    }

    teardown(required_slots);

    clear(state);
    state.status = "restarting";
    state.restart_attempts += 1;
    recordStatus(state, config);
    config.logger.warn("session", "ZLS is not running; restarting it (restart {d})", .{state.restart_attempts});
    start(state, slots, config) catch |err| {
        state.consecutive_failures += 1;
        state.status = @errorName(err);
        state.last_failure = @errorName(err);
        recordStatus(state, config);
        config.logger.err("session", "ZLS restart failed: {s}", .{@errorName(err)});
        return err;
    };
}

/// Restarts ZLS if the session client is absent or its running flag is clear.
/// Returns immediately without error when the client reports it is still running.
pub fn ensureReady(state: *State, slots: Slots, config: Config) !void {
    if (state.client) |client| {
        if (client.isRunning()) return;
    }
    try restart(state, slots, config);
}

/// Pushes the current status, last failure, and restart count to the observability hook.
fn recordStatus(state: *const State, config: Config) void {
    if (config.observability) |target| {
        target.recordZlsStatus(state.status, state.last_failure, state.restart_attempts);
    }
}
