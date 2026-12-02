//! Per-thread delivery scope of a request served by a multi-client transport
//! (the built-in Streamable HTTP transport, see http_exchange.zig).
//!
//! stdio has one client and one outbound channel, so the server writes every
//! message to `Server.transport`. Over HTTP each request has its own reply
//! channel: a single JSON body, or an SSE stream that also carries the
//! request's progress, log lines, and server-to-client requests. The thread
//! that handles a request installs a `Scope` naming that channel (`sink`), the
//! 2025-era session the request belongs to (`session`, null for a 2026-07-28
//! request), and the owner's blocking hooks. `Server.sendResponse` writes to
//! the scope's sink instead of the server transport, and `dispatch.beginBlocking`
//! / `endBlocking` run the scope's hooks so the HTTP transport releases its
//! dispatch lock around every cooperative blocking wait (a subprocess, a ZLS
//! request, a client round trip), whatever code opens it.
//!
//! Messages that belong to no request on the calling thread reach a client
//! through a `Channel`: a session's GET stream, or the stream of one
//! `subscriptions/listen`. A `Fanout` installed on the server by the HTTP
//! runner delivers session log lines from threads that handle no request and
//! lists every session's resource subscriptions with its channel.
//!
//! Functions take the server as `anytype` (always `*Server`) so this module
//! never imports server.zig.
const std = @import("std");
const mcp = @import("mcp");
const cancellation = @import("cancellation");

const correlation = @import("../correlation.zig");
const subscription_table = @import("subscription_table.zig");

const LogLevel = mcp.protocol.LogLevel;

/// Delivers one serialized JSON-RPC message to a client stream that is not
/// the reply channel of the calling thread's request. Delivery never blocks
/// on the network: the stream queues the message and its own writer sends
/// it. A channel whose stream is gone drops the message.
pub const Channel = struct {
    context: *anyopaque,
    /// Stream (or session) the message is for; never reused.
    id: u64,
    deliver_fn: *const fn (context: *anyopaque, id: u64, io: std.Io, json: []const u8) void,

    /// Queues `json` (copied) on the channel's stream, if it is still open.
    pub fn deliver(self: Channel, io: std.Io, json: []const u8) void {
        self.deliver_fn(self.context, self.id, io, json);
    }
};

/// Most requests of one session tracked for cancellation at once.
pub const max_session_calls = 32;

/// Where a `notifications/cancelled` was applied.
pub const CancelRoute = enum {
    /// Flipped the running call's token.
    running,
    /// Dropped a call that was still waiting for its turn.
    queued,
    /// The call had already written its response.
    answered,
};

/// A tool call a session can cancel by request id: borrowed views of the
/// handling thread's worker record (`dispatch.Worker`).
pub const TrackedCall = struct {
    request_id: correlation.RequestId,
    cancellation: *cancellation.State,
    /// Set just before the call writes its response.
    answered: *const std.atomic.Value(bool),
    /// Set once the call has ended.
    done: *const std.atomic.Value(bool),
    /// Set while the call waits for its turn.
    queued: *const std.atomic.Value(bool),
};

/// What a 2025-era HTTP session exposes outside the dispatch lock: the
/// fields a thread reads while the session's lifecycle is not swapped into
/// the server, the session's resource subscriptions, and its running tool
/// calls (for `notifications/cancelled`).
pub const SessionLink = struct {
    /// Stable id, never reused; the session channel delivers by it.
    uid: u64 = 0,
    /// The session's GET stream (drops messages while none is open).
    channel: ?Channel = null,
    /// Mirror of the session's `logging/setLevel` threshold (the level's
    /// integer value), refreshed each time the lifecycle is swapped out.
    log_level: std.atomic.Value(u8) = .init(@backingInt(LogLevel.info)),
    /// Mirror of "the handshake completed" (lifecycle state `ready`).
    ready: std.atomic.Value(bool) = .init(false),
    /// Resources the session subscribed to (`resources/subscribe`).
    /// Guarded by the dispatch bookkeeping (protocol) lock.
    subscriptions: subscription_table.Table = .{},
    /// Guards `calls`.
    calls_mutex: std.Io.Mutex = .init,
    /// Tool calls of this session that are running or waiting for their
    /// turn; each lives on the handling thread's stack.
    calls: [max_session_calls]?*const TrackedCall = @splat(null),

    /// Tracks `call` for cancellation; false when the table is full (the
    /// call then runs but cannot be cancelled by request id).
    pub fn addCall(self: *SessionLink, io: std.Io, call: *const TrackedCall) bool {
        self.calls_mutex.lockUncancelable(io);
        defer self.calls_mutex.unlock(io);
        for (&self.calls) |*slot| {
            if (slot.* != null) continue;
            slot.* = call;
            return true;
        }
        return false;
    }

    /// Stops tracking `call`; no cancel touches it afterwards.
    pub fn removeCall(self: *SessionLink, io: std.Io, call: *const TrackedCall) void {
        self.calls_mutex.lockUncancelable(io);
        defer self.calls_mutex.unlock(io);
        for (&self.calls) |*slot| {
            if (slot.* == call) slot.* = null;
        }
    }

    /// Applies a `notifications/cancelled` to this session's call `target`.
    pub fn cancelCall(self: *SessionLink, io: std.Io, target: correlation.RequestId, reason: []const u8) ?CancelRoute {
        self.calls_mutex.lockUncancelable(io);
        defer self.calls_mutex.unlock(io);
        for (self.calls) |slot| {
            const call = slot orelse continue;
            if (!call.request_id.eql(target)) continue;
            if (call.answered.load(.acquire) or call.done.load(.acquire)) return .answered;
            const queued = call.queued.load(.acquire);
            call.cancellation.request(reason);
            return if (queued) .queued else .running;
        }
        return null;
    }

    /// Cancels every tracked call (the session ended).
    pub fn cancelAll(self: *SessionLink, io: std.Io, reason: []const u8) void {
        self.calls_mutex.lockUncancelable(io);
        defer self.calls_mutex.unlock(io);
        for (self.calls) |slot| {
            if (slot) |call| call.cancellation.request(reason);
        }
    }

    /// Whether a session log line at `level` passes the session's threshold
    /// once its handshake completed.
    pub fn admitsLog(self: *const SessionLink, level: LogLevel) bool {
        if (!self.ready.load(.acquire)) return false;
        return @backingInt(level) >= self.log_level.load(.acquire);
    }

    /// Refreshes the mirrors from the session's lifecycle values.
    pub fn mirror(self: *SessionLink, level: LogLevel, ready: bool) void {
        self.log_level.store(@backingInt(level), .release);
        self.ready.store(ready, .release);
    }
};

/// Owner callbacks around a cooperative blocking wait of the scope's thread.
pub const Blocking = struct {
    context: *anyopaque,
    /// Releases what the thread holds (the HTTP dispatch lock).
    begin: *const fn (context: *anyopaque) void,
    /// Takes it back.
    end: *const fn (context: *anyopaque) void,
};

/// Delivery scope of the request the calling thread handles.
pub const Scope = struct {
    /// The `*Server` this scope belongs to, type-erased.
    server: *const anyopaque,
    /// Reply channel: every message the thread sends goes here.
    sink: mcp.transport.Transport,
    /// `sink` carries notifications and server-to-client requests besides
    /// the response (an SSE stream).
    streams: bool = false,
    /// The 2025-era session of the request; null for a 2026-07-28 request.
    session: ?*SessionLink = null,
    /// Channel a `subscriptions/listen` handled on this thread registers;
    /// the stream that carries the listen request's own reply.
    listen_channel: ?Channel = null,
    /// Owner hooks run around blocking waits.
    blocking: ?Blocking = null,
    /// `blocking.begin` ran and `blocking.end` has not yet.
    released: bool = false,
};

threadlocal var tls_scope: ?*Scope = null;

/// The scope installed on the calling thread for `server`, or null (stdio,
/// tests that call handlers directly, threads that handle no request).
pub fn current(server: anytype) ?*Scope {
    const scope = tls_scope orelse return null;
    return if (scope.server == @as(*const anyopaque, @ptrCast(server))) scope else null;
}

/// The scope installed on the calling thread, whatever server it is for.
pub fn installed() ?*Scope {
    return tls_scope;
}

/// Installs `scope` on the calling thread until the returned value's `restore`.
pub fn install(scope: *Scope) Restore {
    const saved: Restore = .{ .previous = tls_scope };
    tls_scope = scope;
    return saved;
}

/// Puts back the scope a matching `install` replaced.
pub const Restore = struct {
    previous: ?*Scope,

    pub fn restore(self: Restore) void {
        tls_scope = self.previous;
    }
};

/// Runs the scope's `begin` hook before a blocking wait (no-op without a
/// scope, without hooks, or when already released).
pub fn beginBlocking(server: anytype) void {
    const scope = current(server) orelse return;
    const hook = scope.blocking orelse return;
    if (scope.released) return;
    scope.released = true;
    hook.begin(hook.context);
}

/// Runs the scope's `end` hook after a wait opened by `beginBlocking`.
pub fn endBlocking(server: anytype) void {
    const scope = current(server) orelse return;
    const hook = scope.blocking orelse return;
    if (!scope.released) return;
    scope.released = false;
    hook.end(hook.context);
}

/// One session's legacy subscription table and the channel its updates use.
pub const Subscriber = struct {
    table: *subscription_table.Table,
    channel: ?Channel,
};

/// Delivery the HTTP runner installs on the server (`Server.fanout`) for
/// messages that belong to no request.
pub const Fanout = struct {
    context: *anyopaque,
    /// Whether some session would take a session log line at `level`.
    wants_log: *const fn (context: *anyopaque, level: LogLevel) bool,
    /// Queues a session log line on every session GET stream that admits
    /// `level`.
    log: *const fn (context: *anyopaque, io: std.Io, level: LogLevel, json: []const u8) void,
    /// Fills `out` with every session's subscription table and channel and
    /// returns how many it wrote. The caller holds the dispatch lock, which
    /// keeps the sessions alive.
    subscribers: *const fn (context: *anyopaque, out: []Subscriber) usize,
};

test "scopes are per thread and per server" {
    var server_a: u8 = 0;
    var server_b: u8 = 0;
    var scope: Scope = .{ .server = &server_a, .sink = undefined };
    try std.testing.expect(current(&server_a) == null);
    const saved = install(&scope);
    try std.testing.expect(current(&server_a) == &scope);
    try std.testing.expect(current(&server_b) == null);
    saved.restore();
    try std.testing.expect(installed() == null);
}

test "blocking hooks run once per section" {
    const Counter = struct {
        begins: usize = 0,
        ends: usize = 0,
        fn begin(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.begins += 1;
        }
        fn end(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.ends += 1;
        }
    };
    var server: u8 = 0;
    var counter: Counter = .{};
    var scope: Scope = .{ .server = &server, .sink = undefined, .blocking = .{ .context = &counter, .begin = Counter.begin, .end = Counter.end } };
    // Without an installed scope nothing runs.
    beginBlocking(&server);
    endBlocking(&server);
    try std.testing.expectEqual(@as(usize, 0), counter.begins);
    const saved = install(&scope);
    defer saved.restore();
    beginBlocking(&server);
    beginBlocking(&server);
    endBlocking(&server);
    endBlocking(&server);
    try std.testing.expectEqual(@as(usize, 1), counter.begins);
    try std.testing.expectEqual(@as(usize, 1), counter.ends);
}

test "session links admit log lines once ready and at the threshold" {
    var link: SessionLink = .{};
    try std.testing.expect(!link.admitsLog(.emergency));
    link.ready.store(true, .release);
    try std.testing.expect(link.admitsLog(.info));
    try std.testing.expect(!link.admitsLog(.debug));
    link.mirror(.@"error", true);
    try std.testing.expect(!link.admitsLog(.warning));
    try std.testing.expect(link.admitsLog(.critical));
}
