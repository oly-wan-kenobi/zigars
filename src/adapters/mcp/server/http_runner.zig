//! Built-in local Streamable HTTP transport runner (MCP 2025-11-25 sessions
//! and 2026-07-28 session-less requests).
//!
//! The accept loop hands every connection to its own task, so an idle or slow
//! client never blocks the others. A watchdog enforces per-phase deadlines by
//! shutting down the socket of a connection that overstays: waiting for a
//! request head (including keep-alive idle time), reading a body, or writing a
//! response or one SSE write. Dispatch and an open SSE stream have no deadline
//! because tools may run long and streams stay open; while a request streams,
//! the watchdog also notices (POSIX) when the client closes the connection.
//!
//! Server code runs under one dispatch lock, which also guards the session
//! table (see http_exchange.zig and http_sessions.zig); a request releases it
//! around every cooperative blocking wait, so command-backed tool calls never
//! hold it while their subprocess runs. Tool calls that are not read-only,
//! and `shutdown`, take turns FIFO through the tool gate. Long-lived SSE
//! streams (session GET streams and `subscriptions/listen` responses) are
//! bounded by `http_stream.max_long_lived` and registered in a stream
//! registry, through which the server's fanout delivers messages that belong
//! to no request. A `shutdown` request stops the loop once its response has
//! been written: queued tool calls are refused, every listen stream gets its
//! graceful-closure result, and every stream ends. Unless `RunConfig.auth` is
//! `.disabled`, every request must carry the per-launch bearer token
//! (http_auth.zig).
const std = @import("std");
const builtin = @import("builtin");
const mcp = @import("mcp");
const cancellation = @import("cancellation");

const call_scope = @import("call_scope.zig");
const delivery = @import("delivery.zig");
const dispatch_mod = @import("dispatch.zig");
const http_auth = @import("http_auth.zig");
const http_exchange = @import("http_exchange.zig");
const http_listener = @import("http_listener.zig");
const http_policy = @import("http_policy.zig");
const http_sessions = @import("http_sessions.zig");
const http_stream = @import("http_stream.zig");
const listen_mod = @import("listen.zig");

/// Maximum accepted JSON-RPC POST body size for the built-in HTTP transport.
pub const max_body_size: usize = http_policy.max_body_size;

/// Connections served at once. Further connections wait in the kernel backlog
/// until a slot frees, which the per-phase deadlines bound for every phase but
/// dispatch and an open stream. Long-lived streams take at most
/// `http_stream.max_long_lived` of them.
pub const max_connections: usize = 32;

comptime {
    // Pinned sessions (one per busy connection at most) can never fill the
    // session table, so `initialize` always finds a session to evict.
    std.debug.assert(http_sessions.max_sessions > max_connections);
    std.debug.assert(http_stream.max_long_lived < max_connections);
}

/// Per-phase connection deadlines, in milliseconds.
pub const Timeouts = struct {
    /// Waiting for a request head, on a new or a kept-alive connection.
    idle_ms: u64 = 15_000,
    /// Reading one request body after its head.
    body_ms: u64 = 30_000,
    /// Writing one response.
    write_ms: u64 = 30_000,
    /// Draining unread request bytes before closing (see `lingerClose`).
    drain_ms: u64 = 2_000,
};

/// Most unread request bytes discarded before a connection is closed.
const max_drain_bytes: usize = 2 * max_body_size;

/// Authentication the HTTP transport enforces (see http_auth.zig).
pub const Auth = http_auth.Auth;

/// Options for running the HTTP server.
///
/// The built-in HTTP transport is loopback-only by design: its bearer token
/// keeps other local processes and users out, but it is a local secret, not
/// network authentication, so the server must never be exposed to a network.
/// `host` defaults to `localhost` (resolved to `127.0.0.1`). Binding any
/// non-loopback address requires `allow_non_loopback_bind = true`, an explicit
/// operator opt-in that acknowledges the exposure.
pub const RunConfig = struct {
    port: u16 = 8080,
    host: []const u8 = "localhost",
    /// Required, so every caller decides: the per-launch bearer token, or
    /// `.disabled` for `--http-no-auth` and in-process tests.
    auth: Auth,
    /// Opt-in escape hatch to bind a non-loopback host. Off by default so a
    /// misconfigured `host` (e.g. `0.0.0.0`) cannot silently expose the server.
    allow_non_loopback_bind: bool = false,
    timeouts: Timeouts = .{},
    /// Runs once the listener is bound, before the first connection is
    /// accepted. Bootstrap publishes the token file here, so a server that
    /// cannot bind its port never replaces another server's token file. An
    /// error stops `serve` with that error.
    on_bound: ?BoundHook = null,
    /// Receives the bound port once the listener is up (port 0 binds an
    /// ephemeral port, which in-process tests use).
    on_listen: ?*ListenNotice = null,
};

/// Callback run with the bound port before serving starts.
pub const BoundHook = struct {
    context: *anyopaque,
    call: *const fn (context: *anyopaque, port: u16) anyerror!void,
};

/// Signals that the listener is accepting and which port it bound.
pub const ListenNotice = struct {
    port: std.atomic.Value(u16) = .init(0),
    event: std.Io.Event = .unset,
};

/// Resolves the literal host to bind from configuration (`localhost` -> the
/// loopback IPv4 literal so `resolve` cannot pick a non-loopback record).
pub fn bindHostFor(config: RunConfig) []const u8 {
    return if (std.mem.eql(u8, config.host, "localhost")) "127.0.0.1" else config.host;
}

/// Whether a bind must be refused: a non-loopback host without the explicit
/// opt-in. The bearer token is a local secret sent in clear text, so a
/// non-loopback bind is a network-exposure risk (MEDIUM-3); loopback-only is
/// the default contract.
pub fn bindRefused(config: RunConfig) bool {
    return !http_policy.isLoopbackHost(bindHostFor(config)) and !config.allow_non_loopback_bind;
}

/// Serves MCP over HTTP until a `shutdown` request arrives. Request and server
/// allocations from the connection tasks go through lock-guarded wrappers, as
/// in the stdio dispatcher.
pub fn serve(server: anytype, io: std.Io, base_allocator: std.mem.Allocator, config: RunConfig) !void {
    if (bindRefused(config)) return error.NonLoopbackBindRefused;
    const bind_started_ns = monotonicNowNs(io);
    const address = std.Io.net.IpAddress.resolve(io, bindHostFor(config), config.port) catch {
        return error.AddressResolutionError;
    };
    var listener = try http_listener.listen(io, &address);
    defer listener.deinit(io);
    if (config.on_bound) |hook| try hook.call(hook.context, listener.socket.address.getPort());
    server.transport_name = "http";
    server.recordStartupPhaseRange("transport_bind", bind_started_ns, monotonicNowNs(io));

    var request_wrapper: dispatch_mod.ThreadSafeAllocator = .{ .child_allocator = base_allocator, .io = io };
    var server_wrapper: dispatch_mod.ThreadSafeAllocator = .{ .child_allocator = server.allocator, .io = io };
    const allocator = request_wrapper.allocator();
    const saved_server_allocator = server.allocator;
    server.allocator = if (dispatch_mod.sameAllocator(base_allocator, saved_server_allocator)) allocator else server_wrapper.allocator();
    defer server.allocator = saved_server_allocator;
    defer server.state = .stopped;

    var runner: Runner(@TypeOf(server)) = .{
        .server = server,
        .io = io,
        .allocator = allocator,
        .port = listener.socket.address.getPort(),
        .auth = config.auth,
        .timeouts = config.timeouts,
        .listener = &listener,
    };
    defer runner.sessions.deinit(server.allocator);
    delivery.beginFanout(server, runner.fanout());
    // Every connection task has ended when serving returns; no other thread
    // reaches the runner after this.
    defer delivery.endFanout(server, io);
    if (config.on_listen) |notice| {
        notice.port.store(runner.port, .release);
        notice.event.set(io);
    }
    runner.serveUntilStopped();
}

/// What a connection is doing; the phase decides its deadline.
pub const Phase = enum {
    /// Waiting for the next request head (the first or a keep-alive reuse).
    idle,
    /// Reading a request body.
    reading,
    /// Waiting for or running the JSON-RPC dispatch: no deadline.
    dispatching,
    /// An SSE response is open: between two writes, or waiting for its
    /// request's dispatch. No deadline.
    streaming,
    /// Writing the response, or one write of an SSE response.
    writing,
    /// Discarding unread request bytes after the final reply, before close.
    draining,
};

/// One accepted connection tracked by the runner.
pub const Slot = struct {
    in_use: bool = false,
    stream: std.Io.net.Stream = undefined,
    phase: Phase = .idle,
    deadline_ns: i128 = 0,
    /// Set once the watchdog shut the socket down; the connection then ends.
    expired: bool = false,
    /// The connection runs on the accept thread (no concurrent task was
    /// available), so it must never hold a stream open.
    inline_task: bool = false,
    /// Run once by the watchdog when the client closes the connection while
    /// this is set (an SSE response is open).
    on_disconnect: ?http_stream.Hook = null,
};

/// FIFO turns for tool calls that are not read-only, and `shutdown`: at most
/// one runs at a time, as on the stdio dispatcher. A waiting call leaves the
/// line when it is cancelled or serving stops.
pub const ToolGate = struct {
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    busy: bool = false,
    stopped: bool = false,
    /// Tickets of waiting calls, oldest first.
    line: [max_connections]u64 = undefined,
    waiting: usize = 0,
    next_ticket: u64 = 0,

    pub const Outcome = enum { acquired, cancelled, stopped };

    /// How often a waiting call re-checks its cancellation token.
    const poll_ms: i64 = 50;

    /// Waits for this call's turn. `token` cancels the wait.
    pub fn acquire(self: *ToolGate, io: std.Io, token: cancellation.Token) Outcome {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.stopped) return .stopped;
        if (!self.busy and self.waiting == 0) {
            self.busy = true;
            return .acquired;
        }
        if (self.waiting == self.line.len) return .stopped;
        const ticket = self.next_ticket;
        self.next_ticket += 1;
        self.line[self.waiting] = ticket;
        self.waiting += 1;
        while (true) {
            if (self.stopped or token.isCancelled()) {
                self.leave(ticket);
                self.cond.broadcast(io);
                return if (self.stopped) .stopped else .cancelled;
            }
            if (!self.busy and self.line[0] == ticket) {
                self.leave(ticket);
                self.busy = true;
                return .acquired;
            }
            self.cond.waitTimeout(io, &self.mutex, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(poll_ms) } }) catch {};
        }
    }

    /// Ends the running call's turn.
    pub fn release(self: *ToolGate, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.busy = false;
        self.cond.broadcast(io);
    }

    /// Refuses every waiting and later call.
    pub fn stop(self: *ToolGate, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.stopped = true;
        self.cond.broadcast(io);
    }

    fn leave(self: *ToolGate, ticket: u64) void {
        const index = std.mem.indexOfScalar(u64, self.line[0..self.waiting], ticket) orelse return;
        std.mem.copyForwards(u64, self.line[index .. self.waiting - 1], self.line[index + 1 .. self.waiting]);
        self.waiting -= 1;
    }
};

/// Connection bookkeeping and dispatch state for one `serve` call.
pub fn Runner(comptime ServerPtr: type) type {
    const Server = std.meta.Child(ServerPtr);
    const Sessions = http_sessions.Table(Server.Lifecycle);
    return struct {
        server: ServerPtr,
        io: std.Io,
        allocator: std.mem.Allocator,
        /// Port the listener bound; a present `Origin` must name it.
        port: u16,
        /// Bearer-token check applied to every request.
        auth: Auth,
        timeouts: Timeouts,
        listener: *std.Io.net.Server,
        /// Held while a thread runs server code for a message (released
        /// around blocking waits); guards `sessions`.
        dispatch_mutex: std.Io.Mutex = .init,
        sessions: Sessions = .{},
        /// Turns of tool calls that are not read-only.
        gate: ToolGate = .{},
        /// Open GET and listen streams.
        streams: http_stream.Registry = .{},
        /// Guards `slots` and `stopping`. Taken after `dispatch_mutex` when both are held.
        table_mutex: std.Io.Mutex = .init,
        /// Signaled when a slot frees or serving stops (waited on under `table_mutex`).
        slot_freed: std.Io.Condition = .init,
        slots: [max_connections]Slot = @splat(.{}),
        stopping: bool = false,

        const Self = @This();
        const watchdog_interval_ms: i64 = 100;

        /// One live HTTP session.
        pub const Session = Sessions.Session;

        fn serveUntilStopped(self: *Self) void {
            var watchdog: ?std.Io.Future(std.Io.Cancelable!void) = self.io.concurrent(watchdogTask, .{self}) catch blk: {
                self.server.logError(self.io, "HTTP connection watchdog unavailable; connection deadlines are not enforced");
                break :blk null;
            };
            var group: std.Io.Group = .init;
            self.acceptLoop(&group);
            // Serving ends here whatever ended the loop: refuse queued calls
            // and close every stream, then let busy connections finish.
            self.beginStop();
            self.shutDownIdleConnections();
            group.await(self.io) catch {};
            if (watchdog) |*task| task.cancel(self.io) catch {};
        }

        fn acceptLoop(self: *Self, group: *std.Io.Group) void {
            while (self.waitForFreeSlot()) {
                const stream = self.listener.accept(self.io) catch |err| switch (err) {
                    error.SocketNotListening, error.Canceled => return,
                    error.ConnectionAborted => continue,
                    else => {
                        if (self.isStopping()) return;
                        self.server.logError(self.io, "HTTP accept failed");
                        self.io.sleep(.fromMilliseconds(watchdog_interval_ms), .awake) catch return;
                        continue;
                    },
                };
                // Only this thread claims slots, so the one it waited for is still free.
                const slot = self.claimSlot(stream) orelse {
                    stream.close(self.io);
                    return;
                };
                group.concurrent(self.io, connectionTask, .{ self, slot }) catch {
                    // Served on this thread: it must not hold a stream open.
                    self.markInline(slot);
                    self.connectionTask(slot);
                };
            }
        }

        /// Serves requests on one connection until it closes, expires, or the
        /// server stops.
        fn connectionTask(self: *Self, slot: *Slot) void {
            defer self.releaseSlot(slot);
            var recv_buffer: [8 * 1024]u8 = undefined;
            var send_buffer: [4 * 1024]u8 = undefined;
            var connection_reader = slot.stream.reader(self.io, &recv_buffer);
            var connection_writer = slot.stream.writer(self.io, &send_buffer);
            var http_server: std.http.Server = .init(&connection_reader.interface, &connection_writer.interface);
            while (self.enterPhase(slot, .idle)) {
                var request = http_server.receiveHead() catch |err| switch (err) {
                    error.HttpHeadersInvalid, error.HttpHeadersOversize => {
                        http_exchange.rejectMalformedHead(&connection_writer.interface, err);
                        return self.lingerClose(slot, &connection_reader.interface);
                    },
                    else => return,
                };
                if (!http_exchange.handle(self, slot, &request)) return self.lingerClose(slot, &connection_reader.interface);
            }
        }

        /// Ends a connection whose last reply asked to close it. Closing a
        /// socket with unread request bytes (a rejected upload) makes the kernel
        /// send RST, which can destroy the reply before the client reads it; so
        /// the send side is shut first and the input drained, bounded in bytes
        /// and by `Timeouts.drain_ms`.
        fn lingerClose(self: *Self, slot: *Slot, reader: *std.Io.Reader) void {
            if (!self.enterPhase(slot, .draining)) return;
            slot.stream.shutdown(self.io, .send) catch return;
            var drained: usize = 0;
            while (drained < max_drain_bytes) {
                drained += reader.discard(.limited(max_drain_bytes - drained)) catch return;
            }
        }

        /// Moves `slot` to `phase` and arms its deadline. Returns false when the
        /// connection must end instead: its deadline already expired, or the
        /// server is stopping and the connection would start new work.
        pub fn enterPhase(self: *Self, slot: *Slot, phase: Phase) bool {
            self.table_mutex.lockUncancelable(self.io);
            defer self.table_mutex.unlock(self.io);
            if (slot.expired) return false;
            if (self.stopping and (phase == .idle or phase == .dispatching)) return false;
            slot.phase = phase;
            const timeout_ms: u64 = switch (phase) {
                .idle => self.timeouts.idle_ms,
                .reading => self.timeouts.body_ms,
                .dispatching, .streaming => 0,
                .writing => self.timeouts.write_ms,
                .draining => self.timeouts.drain_ms,
            };
            slot.deadline_ns = if (timeout_ms == 0) 0 else monotonicNowNs(self.io) + @as(i128, timeout_ms) * std.time.ns_per_ms;
            return true;
        }

        /// Whether a `shutdown` request (or a listener failure) ended serving.
        pub fn isStopping(self: *Self) bool {
            self.table_mutex.lockUncancelable(self.io);
            defer self.table_mutex.unlock(self.io);
            return self.stopping;
        }

        /// Stops accepting connections; called after the `shutdown` reply is written.
        pub fn requestStop(self: *Self) void {
            self.beginStop();
            http_listener.wakeAccept(self.io, self.listener);
        }

        /// Stops serving new work: no connection starts a request, queued
        /// tool calls are refused, every listen stream gets its
        /// graceful-closure result, and every stream ends once its queue is
        /// written. Idempotent.
        fn beginStop(self: *Self) void {
            {
                self.table_mutex.lockUncancelable(self.io);
                defer self.table_mutex.unlock(self.io);
                self.stopping = true;
                self.slot_freed.broadcast(self.io);
            }
            self.gate.stop(self.io);
            // The closure must be queued before the streams stop taking messages.
            listen_mod.closeAll(self.server, self.io, self.allocator);
            self.streams.closeAll(self.io);
        }

        /// Whether `slot`'s connection may hold an SSE stream open.
        pub fn canHoldStream(self: *Self, slot: *Slot) bool {
            self.table_mutex.lockUncancelable(self.io);
            defer self.table_mutex.unlock(self.io);
            return !slot.inline_task;
        }

        fn markInline(self: *Self, slot: *Slot) void {
            self.table_mutex.lockUncancelable(self.io);
            defer self.table_mutex.unlock(self.io);
            slot.inline_task = true;
        }

        /// Runs `hook` once when the client closes `slot`'s connection, until
        /// `unwatchDisconnect`.
        pub fn watchDisconnect(self: *Self, slot: *Slot, hook: http_stream.Hook) void {
            self.table_mutex.lockUncancelable(self.io);
            defer self.table_mutex.unlock(self.io);
            slot.on_disconnect = hook;
        }

        /// Clears `watchDisconnect`; once it returns the hook is never run.
        pub fn unwatchDisconnect(self: *Self, slot: *Slot) void {
            self.table_mutex.lockUncancelable(self.io);
            defer self.table_mutex.unlock(self.io);
            slot.on_disconnect = null;
        }

        /// The server's fanout over this runner's sessions and streams.
        fn fanout(self: *Self) call_scope.Fanout {
            return .{ .context = self, .wants_log = fanoutWantsLog, .log = fanoutLog, .subscribers = fanoutSubscribers };
        }

        fn fanoutWantsLog(context: *anyopaque, level: mcp.protocol.LogLevel) bool {
            const self: *Self = @ptrCast(@alignCast(context));
            return self.streams.wantsLog(self.io, level);
        }

        fn fanoutLog(context: *anyopaque, io: std.Io, level: mcp.protocol.LogLevel, json: []const u8) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.streams.logToSessions(io, level, json);
        }

        /// Every open session's subscription table and channel. The caller
        /// holds the dispatch lock.
        fn fanoutSubscribers(context: *anyopaque, out: []call_scope.Subscriber) usize {
            const self: *Self = @ptrCast(@alignCast(context));
            var count: usize = 0;
            for (&self.sessions.slots) |*slot| {
                const session = &(slot.* orelse continue);
                if (session.closing or count == out.len) continue;
                out[count] = .{ .table = &session.link.subscriptions, .channel = session.link.channel };
                count += 1;
            }
            return count;
        }

        /// Blocks while every slot is in use. Returns false once serving stops.
        fn waitForFreeSlot(self: *Self) bool {
            self.table_mutex.lockUncancelable(self.io);
            defer self.table_mutex.unlock(self.io);
            while (!self.stopping) {
                for (self.slots) |slot| {
                    if (!slot.in_use) return true;
                }
                self.slot_freed.waitUncancelable(self.io, &self.table_mutex);
            }
            return false;
        }

        /// Claims a free slot for `stream`; null (and the stream is the
        /// caller's to close) when serving stopped meanwhile.
        fn claimSlot(self: *Self, stream: std.Io.net.Stream) ?*Slot {
            self.table_mutex.lockUncancelable(self.io);
            defer self.table_mutex.unlock(self.io);
            if (self.stopping) return null;
            for (&self.slots) |*slot| {
                if (slot.in_use) continue;
                slot.* = .{ .in_use = true, .stream = stream };
                return slot;
            }
            return null;
        }

        /// Frees `slot` before closing its socket, so the watchdog can never
        /// shut down a descriptor number the OS has already reused.
        fn releaseSlot(self: *Self, slot: *Slot) void {
            const stream = slot.stream;
            {
                self.table_mutex.lockUncancelable(self.io);
                defer self.table_mutex.unlock(self.io);
                slot.in_use = false;
                slot.on_disconnect = null;
                self.slot_freed.signal(self.io);
            }
            stream.close(self.io);
        }

        fn watchdogTask(self: *Self) std.Io.Cancelable!void {
            while (true) {
                try self.io.sleep(.fromMilliseconds(watchdog_interval_ms), .awake);
                self.expireOverdue();
            }
        }

        /// Shuts down the socket of every connection past its deadline; its
        /// blocked read or write then fails and the connection task ends.
        /// Runs the disconnect hook of a streaming connection whose client
        /// closed it.
        fn expireOverdue(self: *Self) void {
            const now = monotonicNowNs(self.io);
            self.table_mutex.lockUncancelable(self.io);
            defer self.table_mutex.unlock(self.io);
            for (&self.slots) |*slot| {
                if (!slot.in_use or slot.expired) continue;
                if (slot.on_disconnect) |hook| {
                    if (peerClosed(slot.stream)) {
                        slot.on_disconnect = null;
                        hook.call(hook.context);
                    }
                }
                if (slot.deadline_ns == 0 or now < slot.deadline_ns) continue;
                slot.expired = true;
                slot.stream.shutdown(self.io, .both) catch {};
            }
        }

        /// On stop, ends connections that are only waiting for input or
        /// draining; those dispatching, streaming, or writing finish their
        /// current reply (streams were told to end by `beginStop`).
        fn shutDownIdleConnections(self: *Self) void {
            self.table_mutex.lockUncancelable(self.io);
            defer self.table_mutex.unlock(self.io);
            self.stopping = true;
            for (&self.slots) |*slot| {
                if (!slot.in_use or slot.expired) continue;
                if (slot.phase == .dispatching or slot.phase == .writing or slot.phase == .streaming) continue;
                slot.expired = true;
                slot.stream.shutdown(self.io, .both) catch {};
            }
        }
    };
}

fn monotonicNowNs(io: std.Io) i128 {
    return std.Io.Clock.now(.awake, io).nanoseconds;
}

/// Whether the client closed its side of `stream`: a non-blocking peek reads
/// end of stream or a reset. Bytes waiting (a pipelined request) mean it did
/// not. Implemented where sockets support `MSG_PEEK | MSG_DONTWAIT` (Linux
/// and the BSD family); elsewhere a vanished client is found by the next
/// write, which the keepalive comments of long-lived streams make periodic.
fn peerClosed(stream: std.Io.net.Stream) bool {
    if (comptime !peek_supported) return false;
    var byte: [1]u8 = undefined;
    const posix = std.posix;
    const rc = posix.system.recvfrom(stream.socket.handle, &byte, 1, posix.MSG.PEEK | posix.MSG.DONTWAIT, null, null);
    return switch (posix.errno(rc)) {
        .SUCCESS => rc == 0,
        .AGAIN, .INTR => false,
        else => true,
    };
}

const peek_supported = switch (builtin.os.tag) {
    .linux, .macos, .ios, .tvos, .watchos, .visionos, .freebsd, .netbsd, .openbsd => true,
    else => false,
};

/// Test-only access to the request policy so the MEDIUM-3 defenses can be
/// exercised without a live socket. Kept out of the production surface.
pub const TestAccess = struct {
    pub fn isLoopbackHost(host: []const u8) bool {
        return http_policy.isLoopbackHost(host);
    }

    pub fn originMatchesServer(origin: []const u8, port: u16) bool {
        return http_policy.originMatchesServer(origin, port);
    }

    pub fn hostHeaderIsLoopback(authority: []const u8) bool {
        return http_policy.hostHeaderIsLoopback(authority);
    }

    /// The host part of a strictly parsed authority, or null when the value
    /// is not `host[:port]`.
    pub fn hostWithoutPort(authority: []const u8) ?[]const u8 {
        const parsed = http_policy.parseAuthority(authority) orelse return null;
        return parsed.host;
    }
};
