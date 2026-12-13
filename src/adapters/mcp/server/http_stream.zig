//! Server-Sent Events streams of the Streamable HTTP transport.
//!
//! A `Stream` is one SSE response: the reply to a POST whose client accepts
//! `text/event-stream` (`post`), a 2025-11-25 session's standalone GET stream
//! (`get`), or the response of a 2026-07-28 `subscriptions/listen` (`listen`).
//! Messages are queued as SSE `message` events (`event: message` and one
//! `data:` line per JSON line) and written by exactly one thread, the one
//! answering the HTTP request, through a `Wire` whose writes the connection
//! watchdog bounds in time. A producer never touches the socket:
//!
//! - A POST stream is written by its own request thread, inline after each
//!   message while that thread holds no lock (`flush_inline`), and otherwise
//!   when the thread next releases the dispatch lock. A notification that
//!   does not fit `max_pending_bytes` is dropped; the response always fits.
//! - GET and listen streams take messages from any thread (resource updates,
//!   session log lines, the listen acknowledgment and closure) through the
//!   `Registry`, and their connection thread runs `serve`, which writes what
//!   is queued and an SSE comment after `keepalive_ms` of silence. A client
//!   that lets `max_pending_bytes` pile up is dropped.
//!
//! A stream dies when a write fails (the watchdog shut a slow socket down,
//! or the peer closed it), when the watchdog sees the peer close the
//! connection, or on overflow; a dead stream drops every later message and
//! runs its `on_dead` hook once (a 2026-07-28 request is cancelled there).
//! Streams carry no event ids: they are not resumable, and a `Last-Event-ID`
//! header is ignored.
const std = @import("std");
const mcp = @import("mcp");

const call_scope = @import("call_scope.zig");

const LogLevel = mcp.protocol.LogLevel;

/// What a stream answers.
pub const Kind = enum { post, get, listen };

/// Most queued notification bytes a stream holds for its client.
pub const max_pending_bytes: usize = 256 * 1024;

/// Silence after which an open GET or listen stream writes an SSE comment,
/// which keeps intermediaries from timing it out and finds a vanished client.
pub const keepalive_ms: u64 = 15_000;

/// Most long-lived streams (GET and listen) open at once. Each holds a
/// connection, so the rest of the connection slots stay free for requests.
pub const max_long_lived: usize = 16;

/// SSE comment written by `serve` after `keepalive_ms` of silence.
pub const keepalive_comment = ": keepalive\n\n";

/// The client side of a stream: writes bytes and flushes them.
pub const Wire = struct {
    context: *anyopaque,
    /// Fails when the client is gone or did not read in time.
    write: *const fn (context: *anyopaque, bytes: []const u8) error{WriteFailed}!void,
};

/// Callback run once when a stream dies.
pub const Hook = struct {
    context: *anyopaque,
    call: *const fn (context: *anyopaque) void,
};

/// One SSE response.
pub const Stream = struct {
    kind: Kind,
    /// Channel id of a listen stream; unique for the server's lifetime.
    uid: u64 = 0,
    io: std.Io,
    allocator: std.mem.Allocator,
    wire: Wire,
    /// The session a GET stream belongs to (pinned while the stream is open).
    session: ?*call_scope.SessionLink = null,
    /// POST only: write right after queuing, because the producing thread
    /// (the request's own) holds no lock. Touched only by that thread.
    flush_inline: bool = false,
    /// Runs once when the stream dies.
    on_dead: ?Hook = null,

    /// Guards `pending`, `closing`, `answered`, and `dropped`.
    mutex: std.Io.Mutex = .init,
    /// SSE-encoded bytes not yet written.
    pending: std.ArrayListUnmanaged(u8) = .empty,
    /// The server ends the stream once `pending` is written.
    closing: bool = false,
    /// A response went out on the stream: it carries nothing after it.
    answered: bool = false,
    /// Notifications dropped because they did not fit.
    dropped: u64 = 0,
    /// Bumped on every change `serve` waits for (futex word).
    events: std.atomic.Value(u32) = .init(0),
    /// No further byte reaches the client.
    dead: std.atomic.Value(bool) = .init(false),

    /// Frees queued bytes. The stream must be unregistered first.
    pub fn deinit(self: *Stream) void {
        self.pending.deinit(self.allocator);
    }

    /// The stream as a reply channel (`call_scope.Scope.sink`).
    pub fn transport(self: *Stream) mcp.transport.Transport {
        return .{ .ptr = self, .vtable = &.{ .send = sendVtable, .receive = receiveVtable, .close = closeVtable } };
    }

    /// Queues one JSON-RPC message; a POST stream writes it at once when
    /// `flush_inline` is set.
    pub fn send(self: *Stream, json: []const u8) void {
        self.enqueue(json, isResponse(self.allocator, json));
        if (self.kind == .post and self.flush_inline) self.flush();
    }

    /// Queues `json`; `response` marks the stream answered after it.
    pub fn enqueue(self: *Stream, json: []const u8, response: bool) void {
        if (self.dead.load(.acquire)) return;
        var overflow = false;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.answered or self.closing) return;
            if (!response and self.pending.items.len + json.len > max_pending_bytes) {
                self.dropped += 1;
                overflow = self.kind != .post;
            } else {
                appendEvent(&self.pending, self.allocator, json) catch {
                    self.dropped += 1;
                    overflow = self.kind != .post;
                };
                if (response) self.answered = true;
            }
        }
        if (overflow) return self.markDead();
        self.wake();
    }

    /// Queues the stream's response even after `close`, unless it already
    /// has one or is dead. Only the connection thread calls it, just before
    /// its last flush, for a response that serving stopping would otherwise
    /// leave undelivered (a listen stream's graceful closure, or a call
    /// refused at shutdown).
    pub fn enqueueFinal(self: *Stream, json: []const u8) void {
        if (self.dead.load(.acquire)) return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.answered) return;
        appendEvent(&self.pending, self.allocator, json) catch return;
        self.answered = true;
    }

    /// Ends the stream once what is queued has been written.
    pub fn close(self: *Stream) void {
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.closing = true;
        }
        self.wake();
    }

    /// Whether a response went out on the stream.
    pub fn isAnswered(self: *Stream) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.answered;
    }

    /// Stops all output and runs `on_dead` (first call only). Safe from any thread.
    pub fn markDead(self: *Stream) void {
        if (self.dead.swap(true, .acq_rel)) return;
        self.wake();
        if (self.on_dead) |hook| hook.call(hook.context);
    }

    /// Writes everything queued. Only the stream's writer thread calls this.
    pub fn flush(self: *Stream) void {
        while (!self.dead.load(.acquire)) {
            var batch = self.takePending();
            defer batch.deinit(self.allocator);
            if (batch.items.len == 0) return;
            self.writeOut(batch.items);
        }
    }

    /// Writes queued messages until the stream is closed or dies, with a
    /// keepalive comment after `keepalive_ms` of silence (GET and listen).
    pub fn serve(self: *Stream) void {
        var last_write_ms = nowMs(self.io);
        while (!self.dead.load(.acquire)) {
            const observed = self.events.load(.acquire);
            var batch = self.takePending();
            defer batch.deinit(self.allocator);
            if (batch.items.len > 0) {
                self.writeOut(batch.items);
                last_write_ms = nowMs(self.io);
                continue;
            }
            if (self.isClosing()) return;
            const idle_ms = nowMs(self.io) -| last_write_ms;
            if (idle_ms >= keepalive_ms) {
                self.writeOut(keepalive_comment);
                last_write_ms = nowMs(self.io);
                continue;
            }
            const timeout: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(@intCast(keepalive_ms - idle_ms)) } };
            self.io.futexWaitTimeout(u32, &self.events.raw, observed, timeout) catch {};
        }
    }

    fn isClosing(self: *Stream) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.closing;
    }

    fn takePending(self: *Stream) std.ArrayListUnmanaged(u8) {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const batch = self.pending;
        self.pending = .empty;
        return batch;
    }

    fn writeOut(self: *Stream, bytes: []const u8) void {
        self.wire.write(self.wire.context, bytes) catch self.markDead();
    }

    fn wake(self: *Stream) void {
        _ = self.events.fetchAdd(1, .release);
        self.io.futexWake(u32, &self.events.raw, std.math.maxInt(u32));
    }

    fn sendVtable(ptr: *anyopaque, _: std.Io, _: std.mem.Allocator, message: []const u8) mcp.transport.Transport.SendError!void {
        const self: *Stream = @ptrCast(@alignCast(ptr));
        self.send(message);
    }

    fn receiveVtable(_: *anyopaque, _: std.Io, _: std.mem.Allocator) mcp.transport.Transport.ReceiveError!?[]const u8 {
        return null;
    }

    fn closeVtable(_: *anyopaque) void {}
};

/// Appends `json` as one SSE `message` event; on failure `out` is left as it was.
pub fn appendEvent(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, json: []const u8) !void {
    const start = out.items.len;
    errdefer out.shrinkRetainingCapacity(start);
    try out.appendSlice(allocator, "event: message\n");
    var lines = std.mem.splitScalar(u8, json, '\n');
    while (lines.next()) |line| {
        try out.appendSlice(allocator, "data: ");
        try out.appendSlice(allocator, std.mem.trimEnd(u8, line, "\r"));
        try out.append(allocator, '\n');
    }
    try out.append(allocator, '\n');
}

/// Whether `json` is a JSON-RPC response or error response.
fn isResponse(allocator: std.mem.Allocator, json: []const u8) bool {
    const parsed = mcp.jsonrpc.parseTrustedMessage(allocator, json) catch return false;
    defer parsed.deinit();
    return switch (parsed.message) {
        .response, .error_response => true,
        .request, .notification => false,
    };
}

/// Long-lived streams (GET and listen) open on the server, and the channels
/// that reach them. Producers on any thread queue through it; a stream's
/// connection thread registers it before it is reachable and unregisters it
/// before the stream goes away, both under `mutex`, so a delivery never
/// touches a freed stream.
pub const Registry = struct {
    mutex: std.Io.Mutex = .init,
    streams: [max_long_lived]?*Stream = @splat(null),
    /// Last stream uid handed out.
    last_uid: std.atomic.Value(u64) = .init(0),
    /// Serving stopped: nothing registers any more.
    stopped: bool = false,

    pub const RegisterError = error{ Full, Conflict, Stopped };

    /// A fresh, never reused stream uid.
    pub fn nextUid(self: *Registry) u64 {
        return self.last_uid.fetchAdd(1, .monotonic) + 1;
    }

    /// Makes `stream` reachable. A session may have one GET stream
    /// (`error.Conflict`); at most `max_long_lived` streams are open.
    pub fn register(self: *Registry, io: std.Io, stream: *Stream) RegisterError!void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.stopped) return error.Stopped;
        var free: ?*?*Stream = null;
        for (&self.streams) |*slot| {
            const existing = slot.* orelse {
                if (free == null) free = slot;
                continue;
            };
            if (stream.kind == .get and existing.kind == .get and existing.session == stream.session) return error.Conflict;
        }
        const slot = free orelse return error.Full;
        slot.* = stream;
    }

    /// Makes `stream` unreachable; after this no producer touches it.
    pub fn unregister(self: *Registry, io: std.Io, stream: *Stream) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (&self.streams) |*slot| {
            if (slot.* == stream) slot.* = null;
        }
    }

    /// Number of registered streams.
    pub fn count(self: *Registry, io: std.Io) usize {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var open: usize = 0;
        for (self.streams) |slot| open += @intFromBool(slot != null);
        return open;
    }

    /// Channel to the listen stream with uid `uid`.
    pub fn streamChannel(self: *Registry, uid: u64) call_scope.Channel {
        return .{ .context = self, .id = uid, .deliver_fn = deliverToStream };
    }

    /// Channel to the GET stream of the session with uid `session_uid`.
    pub fn sessionChannel(self: *Registry, session_uid: u64) call_scope.Channel {
        return .{ .context = self, .id = session_uid, .deliver_fn = deliverToSession };
    }

    /// Ends the GET stream of a session (the session ended).
    pub fn closeSession(self: *Registry, io: std.Io, session_uid: u64) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.streams) |slot| {
            const stream = slot orelse continue;
            const session = stream.session orelse continue;
            if (stream.kind == .get and session.uid == session_uid) stream.close();
        }
    }

    /// Stops registrations and ends every stream once its queue is written.
    pub fn closeAll(self: *Registry, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.stopped = true;
        for (self.streams) |slot| {
            if (slot) |stream| stream.close();
        }
    }

    /// Whether a session GET stream would take a log line at `level`.
    pub fn wantsLog(self: *Registry, io: std.Io, level: LogLevel) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.streams) |slot| {
            const stream = slot orelse continue;
            const session = stream.session orelse continue;
            if (stream.kind == .get and session.admitsLog(level)) return true;
        }
        return false;
    }

    /// Queues a session log line on every GET stream whose session admits `level`.
    pub fn logToSessions(self: *Registry, io: std.Io, level: LogLevel, json: []const u8) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.streams) |slot| {
            const stream = slot orelse continue;
            const session = stream.session orelse continue;
            if (stream.kind == .get and session.admitsLog(level)) stream.enqueue(json, false);
        }
    }

    fn deliverToStream(context: *anyopaque, uid: u64, io: std.Io, json: []const u8) void {
        const self: *Registry = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.streams) |slot| {
            const stream = slot orelse continue;
            if (stream.uid != uid) continue;
            stream.enqueue(json, isResponse(stream.allocator, json));
            return;
        }
    }

    fn deliverToSession(context: *anyopaque, session_uid: u64, io: std.Io, json: []const u8) void {
        const self: *Registry = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.streams) |slot| {
            const stream = slot orelse continue;
            const session = stream.session orelse continue;
            if (stream.kind != .get or session.uid != session_uid) continue;
            stream.enqueue(json, false);
            return;
        }
    }
};

fn nowMs(io: std.Io) u64 {
    const ns = std.Io.Clock.now(.awake, io).nanoseconds;
    return std.math.cast(u64, @divTrunc(ns, std.time.ns_per_ms)) orelse 0;
}
