//! Outbound delivery beyond the server transport, for the multi-client HTTP
//! transport: which transport the calling thread writes to (its call scope's
//! reply channel), whether that channel carries messages besides the
//! response, what the server advertises, delivery on a `call_scope.Channel`,
//! the HTTP runner's fanout and its teardown, and the HTTP part of log
//! routing. On stdio none of this applies and every function falls back to
//! the server transport and the stdio rules in server.zig.
//!
//! Functions take the server as `anytype` (always `*Server`) so this module
//! never imports server.zig.
const std = @import("std");
const mcp = @import("mcp");

const audit = @import("audit.zig");
const call_scope = @import("call_scope.zig");
const request_context = @import("request_context.zig");

const LogLevel = mcp.protocol.LogLevel;

/// Where `Server.forwardLog` sends a log line.
pub const LogRoute = enum {
    /// Nowhere.
    drop,
    /// To the legacy session, filtered by `logging/setLevel`.
    session,
    /// To the 2026-07-28 request running on the calling thread, which asked
    /// for it with `_meta["io.modelcontextprotocol/logLevel"]`.
    request,
};

fn isHttp(server: anytype) bool {
    return std.mem.eql(u8, server.transport_name, "http");
}

/// The transport the calling thread's messages go to: the reply channel of
/// its HTTP call scope, else the server transport.
pub fn outboundTransport(server: anytype) ?mcp.transport.Transport {
    if (call_scope.current(server)) |scope| return scope.sink;
    return server.transport;
}

/// Whether the reply channel of the request running on this thread carries
/// messages besides its response: always on stdio; over HTTP only for a
/// request answered with an SSE stream.
pub fn deliversNotifications(server: anytype) bool {
    if (!isHttp(server)) return true;
    const scope = call_scope.current(server) orelse return false;
    return scope.streams;
}

/// Whether the transport offers notification streams at all, which decides
/// the advertised capabilities: stdio always; HTTP once its runner serves SSE
/// streams (it installs the fanout).
pub fn advertisesStreams(server: anytype) bool {
    if (!isHttp(server)) return true;
    return server.fanout != null;
}

/// Installs the HTTP runner's fanout before serving starts.
pub fn beginFanout(server: anytype, fanout: call_scope.Fanout) void {
    server.fanout = fanout;
    server.fanout_active.store(true, .seq_cst);
}

/// Stops admitting fanout users and waits until none is left, so the runner
/// that owns the fanout may go away once this returns.
pub fn endFanout(server: anytype, io: std.Io) void {
    server.fanout_active.store(false, .seq_cst);
    while (server.fanout_users.load(.seq_cst) != 0) io.sleep(.fromMilliseconds(1), .awake) catch {};
    server.fanout = null;
}

/// The fanout, kept alive until `releaseFanout`; null while none is active.
fn acquireFanout(server: anytype) ?call_scope.Fanout {
    _ = server.fanout_users.fetchAdd(1, .seq_cst);
    if (server.fanout_active.load(.seq_cst)) return server.fanout;
    _ = server.fanout_users.fetchSub(1, .seq_cst);
    return null;
}

fn releaseFanout(server: anytype) void {
    _ = server.fanout_users.fetchSub(1, .seq_cst);
}

/// Serializes `message`, audits it, and queues it on `channel`.
pub fn deliverOn(server: anytype, channel: call_scope.Channel, io: std.Io, allocator: std.mem.Allocator, message: mcp.jsonrpc.Message) !void {
    const json = mcp.jsonrpc.serializeMessage(allocator, message) catch {
        server.logError(io, "Failed to serialize a stream message");
        return;
    };
    defer allocator.free(json);
    audit.appendAudit(server, allocator, audit.auditEventForOutboundMessage(server, message, json));
    channel.deliver(io, json);
}

/// The route of a 2025-era session log line at `level` over HTTP: a request
/// thread follows its session's own threshold (mirrored on the session link,
/// since the lifecycle may be swapped out while the thread waits), and a
/// thread that handles no request goes to every session that admits the
/// line. Null when the stdio rules apply.
pub fn sessionLogRoute(server: anytype, level: LogLevel) ?LogRoute {
    if (call_scope.current(server)) |scope| {
        const session = scope.session orelse return .drop;
        return if (session.admitsLog(level)) .session else .drop;
    }
    const fanout = acquireFanout(server) orelse return null;
    defer releaseFanout(server);
    return if (fanout.wants_log(fanout.context, level)) .session else .drop;
}

/// Delivers a forwarded log line (`json`, built by `Server.forwardLog`) over
/// HTTP. Returns false when the stdio rules apply. On an HTTP request
/// thread, a request-scoped line, or a session line while the request's SSE
/// stream is still open, rides that stream; any other session line goes to
/// the session's GET stream. A line from a thread that handles no request
/// goes to every session GET stream that admits it.
pub fn forwardLog(server: anytype, io: std.Io, route: LogRoute, level: LogLevel, json: []const u8) bool {
    if (call_scope.current(server)) |scope| {
        const answered = if (request_context.ownActiveRequest(server)) |active| active.responded else true;
        const on_request_stream = scope.streams and !answered;
        if (route == .request or on_request_stream) {
            if (on_request_stream) scope.sink.send(io, server.allocator, json) catch {};
            return true;
        }
        const session = scope.session orelse return true;
        if (session.channel) |channel| channel.deliver(io, json);
        return true;
    }
    if (route != .session) return false;
    const fanout = acquireFanout(server) orelse return false;
    defer releaseFanout(server);
    fanout.log(fanout.context, io, level, json);
    return true;
}
