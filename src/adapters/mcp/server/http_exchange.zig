//! One request/response exchange of the Streamable HTTP transport
//! (MCP 2025-11-25 sessions and 2026-07-28 session-less requests): the request
//! gate, body framing, session resolution, the reply shape (one JSON body or
//! an SSE stream), and the JSON-RPC dispatch.
//!
//! Gate order: the line structure of the request head (400), exactly one
//! loopback `Host` and same-origin `Origin` (403), the bearer token (401 with
//! `WWW-Authenticate`, see http_auth.zig), method (405 with `Allow`), then per
//! method:
//!
//! - POST: JSON media type (415), body framing and size (411/400/413); a
//!   chunked body is decoded by http_chunked.zig, never by std. A body
//!   that is not JSON-RPC is answered with the server's parse error (400). A
//!   2026-07-28 message (per-request `_meta`, or a 2026-07-28
//!   `MCP-Protocol-Version`) is served without a session under the header and
//!   status rules of http_modern.zig. Otherwise `initialize` always opens a
//!   new session and returns its `Mcp-Session-Id`; every other message needs a
//!   known session (400 when the header is missing, 404 when the session is
//!   unknown) and, when present, a supported `MCP-Protocol-Version` (400).
//!   Notifications and client responses get 202 with no body. A request gets
//!   its JSON-RPC response with 200 as one JSON body or, for a `tools/call` or
//!   a 2026-07-28 `subscriptions/listen` whose `Accept` lists
//!   `text/event-stream`, as an SSE stream (http_stream.zig): the call's
//!   progress, its log lines, a 2025-era session's `elicitation/create`
//!   (answered by a separate POST), then the response, which ends the stream.
//!   A listen stream stays open with the acknowledgment and the resource
//!   updates. A client whose `Accept` does not list `text/event-stream` gets
//!   the same single JSON bodies as before streams existed.
//! - GET (no body, else 400; `Accept: text/event-stream`, else 406) opens a 2025-era session's
//!   standalone stream (400/404 for the session as above, 409 when the
//!   session already has one, 503 when too many streams are open) for
//!   messages that belong to no request: `notifications/resources/updated`
//!   for the session's subscriptions, and its log lines.
//! - DELETE ends a session: its GET stream closes and its tool calls are
//!   cancelled.
//!
//! Concurrency: the thread that handles a message holds the runner's dispatch
//! lock while server code runs, with the session's lifecycle swapped into the
//! server, so sessions share the tool runtime but each keeps its own
//! handshake state, client info, capabilities, and log level. It installs a
//! call scope (call_scope.zig) and runs as a `dispatch.Worker`, so the request
//! has its own reply channel, cancellation token, and progress reporter, and
//! every cooperative blocking wait (a subprocess, a ZLS request, a client
//! round trip) releases the lock: ping, list, read, cancel, and read-only tool
//! requests are answered while a command-backed call runs. Tool calls that
//! are not read-only, and `shutdown`, take turns FIFO through the runner's
//! tool gate, as on stdio. A session's `notifications/cancelled` cancels its
//! call, running or still waiting for its turn, without taking the lock; a
//! 2026-07-28 request answered with an SSE stream is cancelled when the client
//! closes the stream. A 2026-07-28 request runs with no session swapped in:
//! everything it declares lives in its own `_meta`.
const std = @import("std");
const http = std.http;
const mcp = @import("mcp");

const call_scope = @import("call_scope.zig");
const dispatch = @import("dispatch.zig");
const http_chunked = @import("http_chunked.zig");
const http_modern = @import("http_modern.zig");
const http_policy = @import("http_policy.zig");
const http_sessions = @import("http_sessions.zig");
const http_stream = @import("http_stream.zig");
const listen_mod = @import("listen.zig");
const HttpRequestTransport = @import("http_transport.zig").HttpRequestTransport;

/// Response header carrying the session id minted by `initialize`.
pub const session_header = "Mcp-Session-Id";

/// Methods the MCP endpoint serves, advertised in the 405 `Allow` header.
pub const allowed_methods = "GET, POST, DELETE";

/// Most POSTs of one session answered with an SSE stream at once; further
/// requests of that session get single JSON bodies until one ends.
pub const max_session_post_streams: u32 = 8;

/// JSON-RPC error bodies (no `id`) for transport-level rejections.
pub const bodies = struct {
    pub const malformed_head = rpcError(-32000, "Bad Request: malformed request head; every header line must be name: value and end with CRLF");
    pub const forbidden = rpcError(-32000, "Forbidden: exactly one Host header must name a loopback host and Origin, when sent, must be this server's own origin");
    pub const get_with_body = rpcError(-32000, "Bad Request: a GET request must not carry a body");
    pub const malformed_chunk = rpcError(-32000, "Bad Request: malformed chunked request body");
    pub const unauthorized = rpcError(-32000, "Unauthorized: send Authorization: Bearer <token>; zigars prints the path of the file holding the token on stderr at startup");
    pub const method_not_allowed = rpcError(-32000, "Method Not Allowed: POST JSON-RPC messages, GET a session's SSE stream, and DELETE to end a session");
    pub const not_acceptable = rpcError(-32000, "Not Acceptable: a GET stream needs Accept: text/event-stream");
    pub const no_get_stream = rpcError(-32000, "Method Not Allowed: this connection cannot hold an SSE stream; POST JSON-RPC messages instead");
    pub const stream_conflict = rpcError(-32000, "Conflict: this session already has an open GET stream");
    pub const streams_full = rpcError(-32000, std.fmt.comptimePrint("Service Unavailable: {d} long-lived streams are already open; close one and retry", .{http_stream.max_long_lived}));
    pub const unsupported_media_type = rpcError(-32000, "Unsupported Media Type: Content-Type must be application/json");
    pub const unsupported_encoding = rpcError(-32000, "Unsupported Media Type: Content-Encoding is not supported");
    pub const length_required = rpcError(-32000, "Length Required: send Content-Length or Transfer-Encoding: chunked");
    pub const empty_body = rpcError(-32600, "Bad Request: empty JSON-RPC payload");
    pub const too_large = rpcError(-32000, std.fmt.comptimePrint("Payload Too Large: request body exceeds {d} bytes", .{http_policy.max_body_size}));
    pub const read_failed = rpcError(-32000, "Bad Request: failed to read request body");
    pub const expectation_failed = rpcError(-32000, "Expectation Failed: only Expect: 100-continue is supported");
    pub const session_required = rpcError(-32000, "Bad Request: Mcp-Session-Id header is required; send initialize first");
    pub const session_malformed = rpcError(-32000, "Bad Request: Mcp-Session-Id must be 1-128 visible ASCII characters");
    pub const session_not_found = rpcError(-32001, "Session not found; send a new initialize request without Mcp-Session-Id");
    pub const unsupported_version = rpcError(-32000, "Bad Request: unsupported MCP-Protocol-Version (supported versions: " ++ supportedVersionList() ++ ")");
    pub const shutting_down = rpcError(-32000, "Service Unavailable: server is shutting down");
    pub const sessions_busy = rpcError(-32000, "Service Unavailable: every session is in use; retry when a request finishes");
    pub const no_response = rpcError(-32603, "Internal error: no JSON-RPC response was produced");
    pub const no_entropy = rpcError(-32603, "Internal error: could not generate a session id");
};

/// Message of the error answering a call cancelled before its turn came.
const cancelled_before_start = "Request cancelled before it started";
const shutting_down_message = "Server is shutting down";
const session_ended_reason = "the client ended the session";

/// Message of the error refusing a listen when the long-lived streams are full.
const streams_full_message = std.fmt.comptimePrint("Too many open streams (limit {d}); close a GET or subscriptions/listen stream first", .{http_stream.max_long_lived});

/// One HTTP reply.
pub const Reply = struct {
    status: http.Status,
    /// JSON body, or empty for none. Borrowed until the reply is sent.
    body: []const u8 = "",
    session_id: ?[]const u8 = null,
    /// Send the `Allow` header (405 replies).
    allow: bool = false,
    /// `WWW-Authenticate` challenge (401 replies).
    www_authenticate: ?[]const u8 = null,
    /// The connection may serve another request: false whenever the request
    /// body was not consumed, so a rejected upload is never read to its end.
    keep_alive: bool = true,
};

/// Serves one request whose head has been received. Returns whether the
/// connection may carry another request. `runner` provides the server, the
/// session table, the dispatch lock, the tool gate, the stream registry, and
/// the connection phase hooks.
pub fn handle(runner: anytype, slot: anytype, request: *http.Server.Request) bool {
    // std's head parser reports some heads complete that std's own header
    // iterator then aborts on, so nothing walks the head before this check.
    if (!http_policy.headWellFormed(request.head_buffer)) {
        return send(request, .{ .status = .bad_request, .body = bodies.malformed_head, .keep_alive = false });
    }
    const headers = http_policy.collect(request, runner.port, &runner.auth);
    if (!headers.host_ok or !headers.origin_ok) {
        return send(request, .{ .status = .forbidden, .body = bodies.forbidden, .keep_alive = false });
    }
    if (headers.auth.challenge()) |challenge| {
        return send(request, .{ .status = .unauthorized, .body = bodies.unauthorized, .www_authenticate = challenge, .keep_alive = false });
    }
    return switch (request.head.method) {
        .POST => handlePost(runner, slot, request, &headers),
        .GET => handleGet(runner, slot, request, &headers),
        .DELETE => handleDelete(runner, slot, request, &headers),
        else => send(request, .{ .status = .method_not_allowed, .body = bodies.method_not_allowed, .allow = true, .keep_alive = false }),
    };
}

/// Writes a minimal reply for a request head that could not be parsed; the
/// connection is closed afterwards.
pub fn rejectMalformedHead(writer: *std.Io.Writer, err: anyerror) void {
    const status = if (err == error.HttpHeadersOversize) "431 Request Header Fields Too Large" else "400 Bad Request";
    writer.print("HTTP/1.1 {s}\r\nconnection: close\r\ncontent-length: 0\r\n\r\n", .{status}) catch return;
    writer.flush() catch return;
}

/// Writes `reply`, returning whether the connection may be reused.
pub fn send(request: *http.Server.Request, reply: Reply) bool {
    // A rejection must not first grant an `Expect: 100-continue` upload.
    request.head.expect = null;
    var extra: [4]http.Header = undefined;
    var count: usize = 0;
    if (reply.body.len > 0) {
        extra[count] = .{ .name = "Content-Type", .value = "application/json" };
        count += 1;
    }
    if (reply.session_id) |id| {
        extra[count] = .{ .name = session_header, .value = id };
        count += 1;
    }
    if (reply.allow) {
        extra[count] = .{ .name = "Allow", .value = allowed_methods };
        count += 1;
    }
    if (reply.www_authenticate) |challenge| {
        extra[count] = .{ .name = "WWW-Authenticate", .value = challenge };
        count += 1;
    }
    const keep_alive = reply.keep_alive and !bodyUnread(request);
    request.respond(reply.body, .{
        .status = reply.status,
        .keep_alive = keep_alive,
        .extra_headers = extra[0..count],
    }) catch return false;
    return reusable(request, keep_alive);
}

fn reusable(request: *http.Server.Request, keep_alive: bool) bool {
    return keep_alive and request.head.keep_alive and request.server.reader.state == .ready;
}

/// The request head announces a body: any transfer encoding, or a nonzero
/// `Content-Length`.
fn declaresBody(request: *const http.Server.Request) bool {
    return request.head.transfer_encoding != .none or (request.head.content_length orelse 0) > 0;
}

/// True when the connection still holds request body bytes this exchange did
/// not read. Such a reply must close the connection. Asked to keep it alive,
/// std would first read the rest of the body from the socket: in whatever
/// phase the connection is in (so possibly with no deadline), through its own
/// chunked reader, and behind an assertion that the read succeeded, which
/// aborts the process when the peer hangs up instead.
fn bodyUnread(request: *const http.Server.Request) bool {
    return switch (request.server.reader.state) {
        .ready => false,
        .received_head => declaresBody(request),
        .body_none, .body_remaining_content_length, .body_remaining_chunk_len, .closing => true,
    };
}

fn handlePost(runner: anytype, slot: anytype, request: *http.Server.Request, headers: *const http_policy.RequestHeaders) bool {
    if (!headers.json_content_type) {
        return send(request, .{ .status = .unsupported_media_type, .body = bodies.unsupported_media_type, .keep_alive = false });
    }
    if (request.head.transfer_compression != .identity) {
        return send(request, .{ .status = .unsupported_media_type, .body = bodies.unsupported_encoding, .keep_alive = false });
    }
    if (!runner.enterPhase(slot, .reading)) return false;
    var transfer_buffer: [4096]u8 = undefined;
    const body = readBody(runner.allocator, request, &transfer_buffer) catch |err| return send(request, bodyErrorReply(err));
    defer runner.allocator.free(body);

    if (!runner.enterPhase(slot, .dispatching)) {
        return send(request, .{ .status = .service_unavailable, .body = bodies.shutting_down, .keep_alive = false });
    }
    const parsed: ?mcp.jsonrpc.ParsedMessage = mcp.jsonrpc.parseMessage(runner.allocator, body) catch null;
    defer if (parsed) |value| value.deinit();
    const kind = classify(runner.allocator, parsed, headers);
    return switch (kind) {
        .modern_rejected => |owned| {
            const rejection = owned orelse return send(request, .{ .status = .internal_server_error, .body = bodies.no_response });
            defer runner.allocator.free(rejection);
            return send(request, .{ .status = .bad_request, .body = rejection });
        },
        .invalid => serveUnscoped(runner, slot, request, body, .bad_request),
        .modern => |status| if (status == .accepted)
            serveUnscoped(runner, slot, request, body, .accepted)
        else
            serveRequest(runner, slot, request, body, parsed.?, headers, null, status),
        .initialize => serveInitialize(runner, slot, request, body, parsed.?),
        .request, .notification, .client_response => serveSessionMessage(runner, slot, request, body, parsed.?, headers, kind),
    };
}

fn handleGet(runner: anytype, slot: anytype, request: *http.Server.Request, headers: *const http_policy.RequestHeaders) bool {
    // A GET has nothing to say in a body, and this exchange has no read phase
    // for one: refuse it and close, so no later reply waits on those bytes.
    if (declaresBody(request)) return send(request, .{ .status = .bad_request, .body = bodies.get_with_body, .keep_alive = false });
    if (!headers.accepts_event_stream) return send(request, .{ .status = .not_acceptable, .body = bodies.not_acceptable });
    if (!runner.canHoldStream(slot) or request.head.version != .@"HTTP/1.1") {
        return send(request, .{ .status = .method_not_allowed, .body = bodies.no_get_stream, .allow = true, .keep_alive = false });
    }
    if (!runner.enterPhase(slot, .dispatching)) {
        return send(request, .{ .status = .service_unavailable, .body = bodies.shutting_down, .keep_alive = false });
    }
    const session = switch (openSession(runner, headers)) {
        .reply => |rejection| return send(request, rejection),
        .found => |found| found,
    };
    defer closeSession(runner, session, false);

    const Wire = SseWire(@TypeOf(runner), @TypeOf(slot));
    var wire: Wire = .{ .runner = runner, .slot = slot };
    var stream: http_stream.Stream = .{ .kind = .get, .io = runner.io, .allocator = runner.allocator, .wire = wire.wire(), .session = &session.link };
    defer stream.deinit();
    runner.streams.register(runner.io, &stream) catch |err| return send(request, switch (err) {
        error.Conflict => .{ .status = .conflict, .body = bodies.stream_conflict },
        error.Full => .{ .status = .service_unavailable, .body = bodies.streams_full },
        error.Stopped => .{ .status = .service_unavailable, .body = bodies.shutting_down, .keep_alive = false },
    });
    defer runner.streams.unregister(runner.io, &stream);
    // A DELETE that ran between pinning the session and registering the
    // stream found no stream to close; the session is gone for this client.
    if (sessionClosing(runner, session)) return send(request, .{ .status = .not_found, .body = bodies.session_not_found });
    runner.watchDisconnect(slot, .{ .context = &stream, .call = markStreamDead });
    defer runner.unwatchDisconnect(slot);

    // The pinned session's id stays valid while the headers are written.
    if (!wire.start(request, &session.id)) return false;
    stream.serve();
    return wire.finish(request, &stream);
}

fn handleDelete(runner: anytype, slot: anytype, request: *http.Server.Request, headers: *const http_policy.RequestHeaders) bool {
    const has_body = declaresBody(request);
    if (!runner.enterPhase(slot, .dispatching)) {
        return send(request, .{ .status = .service_unavailable, .body = bodies.shutting_down, .keep_alive = false });
    }
    var reply: Reply = .{ .status = .ok };
    {
        runner.dispatch_mutex.lockUncancelable(runner.io);
        defer runner.dispatch_mutex.unlock(runner.io);
        switch (resolveSession(runner, headers)) {
            .reply => |rejection| reply = rejection,
            .found => |session| {
                // Its GET stream closes and its calls stop; pinned work
                // finishes before the session is freed.
                runner.streams.closeSession(runner.io, session.link.uid);
                session.link.cancelAll(runner.io, session_ended_reason);
                _ = runner.sessions.remove(runner.server.allocator, session);
            },
        }
    }
    reply.keep_alive = !has_body;
    _ = runner.enterPhase(slot, .writing);
    return send(request, reply);
}

const BodyError = error{ LengthRequired, Empty, TooLarge, MalformedChunk, ReadFailed, ExpectationFailed, OutOfMemory };

/// Reads the whole request body, framed by Content-Length or chunked transfer
/// encoding and bounded by `http_policy.max_body_size`.
fn readBody(allocator: std.mem.Allocator, request: *http.Server.Request, transfer_buffer: []u8) BodyError![]u8 {
    const content_length: usize = switch (request.head.transfer_encoding) {
        .chunked => return readChunkedBody(allocator, request),
        .none => length: {
            const declared = request.head.content_length orelse return error.LengthRequired;
            if (declared == 0) return error.Empty;
            if (declared > http_policy.max_body_size) return error.TooLarge;
            break :length @intCast(declared);
        },
    };
    const reader = request.readerExpectContinue(transfer_buffer) catch |err| return switch (err) {
        error.HttpExpectationFailed => error.ExpectationFailed,
        error.WriteFailed => error.ReadFailed,
    };
    return reader.readAlloc(allocator, content_length) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.ReadFailed, error.EndOfStream => error.ReadFailed,
    };
}

/// Reads a chunked request body with the transport's own bounded decoder
/// (http_chunked.zig) straight from the connection, never through std's
/// chunked reader, which aborts the process on an oversized chunk length.
/// The connection is reusable only when the whole body, through its final
/// empty line, was consumed, and the head did not also carry Content-Length.
fn readChunkedBody(allocator: std.mem.Allocator, request: *http.Server.Request) BodyError![]u8 {
    const grant_continue = request.head.expect != null;
    request.writeExpectContinue() catch |err| return switch (err) {
        error.HttpExpectationFailed => error.ExpectationFailed,
        error.WriteFailed => error.ReadFailed,
    };
    if (grant_continue) request.server.out.flush() catch return error.ReadFailed;

    const reader = &request.server.reader;
    // Until the body is fully decoded the connection cannot carry another
    // request; every failure below leaves it in this state.
    reader.state = .closing;
    const body = http_chunked.readAll(allocator, reader.in, http_policy.max_body_size) catch |err| return switch (err) {
        error.Malformed => error.MalformedChunk,
        error.TooLarge => error.TooLarge,
        error.ReadFailed => error.ReadFailed,
        error.OutOfMemory => error.OutOfMemory,
    };
    // RFC 9112 section 6.3: a request that also declares a Content-Length is
    // framed by its chunked encoding, and the connection must close after the
    // reply, since the two framings may disagree on where a next request
    // would start.
    reader.state = if (request.head.content_length == null) .ready else .closing;
    if (body.len == 0) {
        allocator.free(body);
        return error.Empty;
    }
    return body;
}

fn bodyErrorReply(err: BodyError) Reply {
    return switch (err) {
        error.LengthRequired => .{ .status = .length_required, .body = bodies.length_required, .keep_alive = false },
        error.Empty => .{ .status = .bad_request, .body = bodies.empty_body, .keep_alive = false },
        error.TooLarge => .{ .status = .payload_too_large, .body = bodies.too_large, .keep_alive = false },
        error.MalformedChunk => .{ .status = .bad_request, .body = bodies.malformed_chunk, .keep_alive = false },
        error.ExpectationFailed => .{ .status = .expectation_failed, .body = bodies.expectation_failed, .keep_alive = false },
        error.ReadFailed, error.OutOfMemory => .{ .status = .bad_request, .body = bodies.read_failed, .keep_alive = false },
    };
}

/// What a POST body is.
const Kind = union(enum) {
    /// Not a JSON-RPC message; the server answers with a parse error.
    invalid,
    /// An `initialize` request: opens a new session.
    initialize,
    /// Any other request in a 2025-era session.
    request,
    /// A notification in a 2025-era session: answered with 202.
    notification,
    /// A response to a server request in a 2025-era session: answered with 202.
    client_response,
    /// A 2026-07-28 message, served without a session with this status.
    modern: http.Status,
    /// A 2026-07-28 message refused before dispatch: this owned JSON-RPC
    /// error body, sent with 400 (null when it could not be allocated).
    modern_rejected: ?[]u8,
};

/// Classifies a POST body; a `modern_rejected` body is owned by `allocator`.
fn classify(allocator: std.mem.Allocator, parsed_message: ?mcp.jsonrpc.ParsedMessage, headers: *const http_policy.RequestHeaders) Kind {
    const parsed = parsed_message orelse return .invalid;
    const modern_body: ?http_modern.Body, const id: ?mcp.types.RequestId = switch (parsed.message) {
        .request => |message| .{ .{ .method = message.method, .params = message.params, .is_request = true }, message.id },
        .notification => |message| .{ .{ .method = message.method, .params = message.params, .is_request = false }, null },
        .response, .error_response => .{ null, null },
    };
    if (modern_body) |message| switch (http_modern.decide(message, headers)) {
        .handshake => {},
        .serve => |status| return .{ .modern = status },
        .reject => |rejection| return .{ .modern_rejected = http_modern.rejectionBody(allocator, id, rejection) catch null },
    };
    return switch (parsed.message) {
        .request => |message| if (std.mem.eql(u8, message.method, "initialize")) .initialize else .request,
        .notification => .notification,
        .response, .error_response => .client_response,
    };
}

/// A message that runs with no session and no worker: a body that is not
/// JSON-RPC (answered 400 with the parse error), or a 2026-07-28
/// notification (202).
fn serveUnscoped(runner: anytype, slot: anytype, request: *http.Server.Request, body: []const u8, status: http.Status) bool {
    var capture: HttpRequestTransport = .{};
    defer capture.deinit(runner.allocator);
    var call: Call(@TypeOf(runner)) = .{ .runner = runner };
    if (!call.run(body, capture.transport(), false)) {
        return send(request, .{ .status = .service_unavailable, .body = bodies.shutting_down, .keep_alive = false });
    }
    _ = runner.enterPhase(slot, .writing);
    if (status == .accepted) return send(request, .{ .status = .accepted });
    return send(request, .{ .status = status, .body = capture.response_message orelse bodies.no_response });
}

fn serveInitialize(runner: anytype, slot: anytype, request: *http.Server.Request, body: []const u8, parsed: mcp.jsonrpc.ParsedMessage) bool {
    const session = created: {
        runner.dispatch_mutex.lockUncancelable(runner.io);
        defer runner.dispatch_mutex.unlock(runner.io);
        if (runner.isStopping()) return send(request, .{ .status = .service_unavailable, .body = bodies.shutting_down, .keep_alive = false });
        const session = runner.sessions.create(runner.io, runner.server.allocator) catch |err| return send(request, switch (err) {
            error.EntropyUnavailable => .{ .status = .internal_server_error, .body = bodies.no_entropy },
            error.TableFull => .{ .status = .service_unavailable, .body = bodies.sessions_busy },
        });
        session.link.channel = runner.streams.sessionChannel(session.link.uid);
        runner.sessions.pin(session);
        break :created session;
    };
    var capture: HttpRequestTransport = .{};
    defer capture.deinit(runner.allocator);
    var worker: dispatch.Worker = undefined;
    dispatch.prepareWorker(&worker, runner.server, runner.io, runner.allocator, body, parsed);
    var call: Call(@TypeOf(runner)) = .{ .runner = runner, .session = session, .worker = &worker };
    const served = call.run(body, capture.transport(), false);

    var reply: Reply = .{ .status = .ok };
    // The id is copied under the lock: once unpinned, a session may be
    // evicted before the reply is written.
    var id_copy: [http_sessions.id_len]u8 = undefined;
    {
        runner.dispatch_mutex.lockUncancelable(runner.io);
        defer runner.dispatch_mutex.unlock(runner.io);
        // A refused initialize leaves the lifecycle untouched: keep no session.
        const keep = served and capture.response_message != null and session.lifecycle.state != .uninitialized;
        if (!served) {
            reply = .{ .status = .service_unavailable, .body = bodies.shutting_down, .keep_alive = false };
        } else if (capture.response_message) |response| {
            id_copy = session.id;
            reply = .{ .status = .ok, .body = response, .session_id = if (keep) &id_copy else null };
        } else {
            reply = .{ .status = .internal_server_error, .body = bodies.no_response };
        }
        runner.sessions.unpin(runner.server.allocator, session);
        if (!keep) _ = runner.sessions.remove(runner.server.allocator, session);
    }
    _ = runner.enterPhase(slot, .writing);
    return send(request, reply);
}

fn serveSessionMessage(runner: anytype, slot: anytype, request: *http.Server.Request, body: []const u8, parsed: mcp.jsonrpc.ParsedMessage, headers: *const http_policy.RequestHeaders, kind: Kind) bool {
    const session = switch (openSession(runner, headers)) {
        .reply => |rejection| return send(request, rejection),
        .found => |found| found,
    };
    if (kind == .request) {
        // serveRequest takes over the pin.
        return serveRequest(runner, slot, request, body, parsed, headers, session, .ok);
    }
    defer closeSession(runner, session, false);
    var capture: HttpRequestTransport = .{};
    defer capture.deinit(runner.allocator);
    var call: Call(@TypeOf(runner)) = .{ .runner = runner, .session = session };
    switch (parsed.message) {
        // A client's answer to a server request completes the waiting call
        // (or clears its bookkeeping) without the lock: that call holds
        // nothing while it waits in its blocking section.
        .response, .error_response => call.runUnlocked(capture.transport(), RouteResponse{ .message = parsed.message, .frame = body }),
        .notification => |notification| {
            if (std.mem.eql(u8, notification.method, "notifications/cancelled")) {
                // Cancels a call of this session even while it holds the lock.
                call.runUnlocked(capture.transport(), HandleNotification{ .notification = notification, .frame = body });
            } else if (!call.run(body, capture.transport(), false)) {
                return send(request, .{ .status = .service_unavailable, .body = bodies.shutting_down, .keep_alive = false });
            }
        },
        .request => unreachable,
    }
    _ = runner.enterPhase(slot, .writing);
    return send(request, .{ .status = .accepted });
}

const RouteResponse = struct {
    message: mcp.jsonrpc.Message,
    frame: []const u8,

    fn run(self: RouteResponse, server: anytype, io: std.Io) void {
        dispatch.routeResponse(server, io, self.message, self.frame);
    }
};

const HandleNotification = struct {
    notification: mcp.jsonrpc.Notification,
    frame: []const u8,

    fn run(self: HandleNotification, server: anytype, io: std.Io) void {
        server.handleNotification(io, self.notification, self.frame) catch {
            server.logError(io, "HTTP notification handling failed");
        };
    }
};

/// Serves a JSON-RPC request in `session` (pinned; released here) or, when
/// null, a 2026-07-28 request answered with `modern_status` unless it streams.
fn serveRequest(runner: anytype, slot: anytype, request: *http.Server.Request, body: []const u8, parsed: mcp.jsonrpc.ParsedMessage, headers: *const http_policy.RequestHeaders, session: ?*SessionOf(@TypeOf(runner)), modern_status: http.Status) bool {
    const message = parsed.message.request;
    const server = runner.server;
    const io = runner.io;
    const is_tool_call = std.mem.eql(u8, message.method, "tools/call");
    const is_listen = session == null and std.mem.eql(u8, message.method, "subscriptions/listen");
    // Tool calls that may write or run commands, and shutdown, take turns. A
    // runtime control call (`zigars_job_cancel`) must reach a running call,
    // so like `tasks/cancel` it waits only for the dispatch lock.
    const barrier = (is_tool_call and !dispatch.readOnlyCall(server, message) and !dispatch.runtimeControlCall(message)) or std.mem.eql(u8, message.method, "shutdown");

    var worker: dispatch.Worker = undefined;
    dispatch.prepareWorker(&worker, server, io, runner.allocator, body, parsed);
    var capture: HttpRequestTransport = .{};
    defer capture.deinit(runner.allocator);
    const CallT = Call(@TypeOf(runner));
    var call: CallT = .{ .runner = runner, .session = session, .worker = &worker };
    const Outcome = enum { served, cancelled, stopped, refused };
    var outcome: Outcome = .served;

    // Reply shape: an SSE stream when the client accepts one and the request
    // can produce messages besides its response.
    const Wire = SseWire(@TypeOf(runner), @TypeOf(slot));
    var wire: Wire = .{ .runner = runner, .slot = slot };
    var stream: http_stream.Stream = .{ .kind = if (is_listen) .listen else .post, .io = io, .allocator = runner.allocator, .wire = wire.wire() };
    defer stream.deinit();
    stream.on_dead = .{ .context = &call, .call = CallT.onStreamDead };
    const wants_stream = headers.accepts_event_stream and request.head.version == .@"HTTP/1.1" and
        modern_status == .ok and (is_tool_call or is_listen) and runner.canHoldStream(slot);
    var post_stream_reserved = false;
    var streaming = false;
    var listen_registered = false;
    if (wants_stream) streaming: {
        if (session) |live| {
            post_stream_reserved = reservePostStream(runner, live);
            if (!post_stream_reserved) break :streaming;
        }
        if (is_listen) {
            stream.uid = runner.streams.nextUid();
            runner.streams.register(io, &stream) catch |err| {
                outcome = if (err == error.Stopped) .stopped else .refused;
                break :streaming;
            };
            listen_registered = true;
            call.listen_channel = runner.streams.streamChannel(stream.uid);
        }
        // The pinned session's id stays valid while the headers are written.
        if (!wire.start(request, if (session) |live| &live.id else null)) {
            if (listen_registered) runner.streams.unregister(io, &stream);
            if (session) |live| closeSession(runner, live, post_stream_reserved);
            return false;
        }
        streaming = true;
        call.stream = &stream;
        runner.watchDisconnect(slot, .{ .context = &call, .call = CallT.onDisconnect });
    }

    // A 2025-era session's tool call can be cancelled by request id.
    const tracked_call: call_scope.TrackedCall = .{ .request_id = worker.request_id, .cancellation = &worker.cancellation, .answered = &worker.answered, .done = &worker.done, .queued = &worker.queued };
    const tracked = if (session) |live| is_tool_call and live.link.addCall(io, &tracked_call) else false;
    // A DELETE that ran between pinning the session and tracking the call
    // found no call to cancel: cancel it here, as DELETE would have.
    if (tracked and sessionClosing(runner, session.?)) worker.cancellation.request(session_ended_reason);
    if (barrier and outcome == .served) {
        worker.queued.store(true, .release);
        outcome = switch (runner.gate.acquire(io, worker.cancellation.token())) {
            .acquired => .served,
            .cancelled => .cancelled,
            .stopped => .stopped,
        };
        worker.queued.store(false, .release);
    }
    if (outcome == .served) {
        if (!call.run(body, if (streaming) stream.transport() else capture.transport(), streaming)) outcome = .stopped;
        // A `shutdown` refuses the calls queued behind it before its turn
        // ends; serving stops once its reply is written (`requestStop`).
        if (call.stop) runner.gate.stop(io);
        if (barrier) runner.gate.release(io);
    }
    worker.done.store(true, .release);
    if (tracked) session.?.link.removeCall(io, &tracked_call);

    if (streaming) {
        // A listen stream that was registered stays open until the client
        // closes it or the server stops.
        if (is_listen and listen_mod.channelOpen(server, stream.uid)) {
            stream.serve();
            _ = listen_mod.closeChannel(server, stream.uid);
        }
        runner.unwatchDisconnect(slot);
        if (listen_registered) runner.streams.unregister(io, &stream);
        // A call refused because serving stops still gets its response (a
        // cancelled one gets none, as the cancellation contract allows).
        if (outcome == .stopped) {
            if (errorBody(runner.allocator, message.id, -32000, shutting_down_message)) |owned| {
                defer runner.allocator.free(owned);
                stream.enqueueFinal(owned);
            }
        }
        // A listen stream that ends because serving stops gets its graceful
        // closure here when `beginStop` did not deliver it first: the stream
        // may already have been unregistered or marked closing by then.
        if (is_listen and listen_registered and outcome == .served and runner.isStopping()) {
            if (listen_mod.closureJson(server, runner.allocator, message.id)) |owned| {
                defer runner.allocator.free(owned);
                stream.enqueueFinal(owned);
            } else |_| {}
        }
        stream.flush();
        const keep = wire.finish(request, &stream);
        if (session) |live| closeSession(runner, live, post_stream_reserved);
        if (call.stop) {
            runner.requestStop();
            return false;
        }
        return keep;
    }
    if (listen_registered) runner.streams.unregister(io, &stream);
    // The reply echoes the session id, copied while the session is pinned:
    // once unpinned it may be evicted before the reply is written.
    var id_copy: [http_sessions.id_len]u8 = undefined;
    const echoed_id: ?[]const u8 = if (session) |live| id: {
        id_copy = live.id;
        break :id &id_copy;
    } else null;
    if (session) |live| closeSession(runner, live, post_stream_reserved);

    var error_body: ?[]u8 = null;
    defer if (error_body) |owned| runner.allocator.free(owned);
    const reply: Reply = switch (outcome) {
        .stopped => .{ .status = .service_unavailable, .body = bodies.shutting_down, .keep_alive = false },
        .cancelled, .refused => refused: {
            const code: i32 = if (outcome == .cancelled) -32000 else mcp.jsonrpc.ErrorCode.INVALID_REQUEST;
            error_body = errorBody(runner.allocator, message.id, code, if (outcome == .cancelled) cancelled_before_start else streams_full_message);
            break :refused .{ .status = .ok, .body = error_body orelse bodies.no_response, .session_id = echoed_id };
        },
        .served => if (capture.response_message) |response|
            .{ .status = modern_status, .body = response, .session_id = echoed_id }
        else
            .{ .status = .internal_server_error, .body = bodies.no_response },
    };
    _ = runner.enterPhase(slot, .writing);
    const keep = send(request, reply);
    if (call.stop) {
        runner.requestStop();
        return false;
    }
    return keep;
}

/// A JSON-RPC error body for `id`, owned by `allocator`; null without memory.
fn errorBody(allocator: std.mem.Allocator, id: mcp.types.RequestId, code: i32, message: []const u8) ?[]u8 {
    return mcp.jsonrpc.serializeMessage(allocator, .{ .error_response = mcp.jsonrpc.createErrorResponse(id, code, message, null) }) catch null;
}

/// The session type of a runner.
fn SessionOf(comptime RunnerPtr: type) type {
    return std.meta.Child(RunnerPtr).Session;
}

fn SessionLookup(comptime SessionPtr: type) type {
    return union(enum) {
        found: SessionPtr,
        reply: Reply,
    };
}

/// Resolves the session named by `Mcp-Session-Id` and validates
/// `MCP-Protocol-Version`. Callers hold the dispatch lock.
fn resolveSession(runner: anytype, headers: *const http_policy.RequestHeaders) SessionLookup(*@TypeOf(runner.sessions).Session) {
    if (!headers.session_id.present) {
        return .{ .reply = .{ .status = .bad_request, .body = bodies.session_required } };
    }
    const id = headers.session_id.get() orelse return .{ .reply = .{ .status = .bad_request, .body = bodies.session_malformed } };
    if (!http_policy.sessionIdWellFormed(id)) {
        return .{ .reply = .{ .status = .bad_request, .body = bodies.session_malformed } };
    }
    const session = runner.sessions.find(id) orelse return .{ .reply = .{ .status = .not_found, .body = bodies.session_not_found } };
    // An absent header means the client predates it (2025-03-26 is assumed).
    if (headers.protocol_version.present) {
        const version = headers.protocol_version.get() orelse "";
        if (!http_policy.protocolVersionSupported(version)) {
            return .{ .reply = .{ .status = .bad_request, .body = bodies.unsupported_version } };
        }
    }
    return .{ .found = session };
}

/// Resolves and pins the request's session; `closeSession` releases it.
fn openSession(runner: anytype, headers: *const http_policy.RequestHeaders) SessionLookup(*@TypeOf(runner.sessions).Session) {
    runner.dispatch_mutex.lockUncancelable(runner.io);
    defer runner.dispatch_mutex.unlock(runner.io);
    if (runner.isStopping()) {
        return .{ .reply = .{ .status = .service_unavailable, .body = bodies.shutting_down, .keep_alive = false } };
    }
    const lookup = resolveSession(runner, headers);
    if (lookup == .found) runner.sessions.pin(lookup.found);
    return lookup;
}

/// Whether `session` (pinned) was ended by a DELETE.
fn sessionClosing(runner: anytype, session: anytype) bool {
    runner.dispatch_mutex.lockUncancelable(runner.io);
    defer runner.dispatch_mutex.unlock(runner.io);
    return session.closing;
}

/// Releases `openSession`'s pin and, with `post_stream`, the session's SSE
/// reply reservation.
fn closeSession(runner: anytype, session: anytype, post_stream: bool) void {
    runner.dispatch_mutex.lockUncancelable(runner.io);
    defer runner.dispatch_mutex.unlock(runner.io);
    if (post_stream) session.post_streams -= 1;
    runner.sessions.unpin(runner.server.allocator, session);
}

/// Takes one of the session's `max_session_post_streams` SSE reply slots.
fn reservePostStream(runner: anytype, session: anytype) bool {
    runner.dispatch_mutex.lockUncancelable(runner.io);
    defer runner.dispatch_mutex.unlock(runner.io);
    if (session.post_streams >= max_session_post_streams) return false;
    session.post_streams += 1;
    return true;
}

/// One message being served, on the handling thread's stack: what the call
/// scope's blocking hooks and the stream and disconnect hooks reach.
fn Call(comptime RunnerPtr: type) type {
    const Runner = std.meta.Child(RunnerPtr);
    return struct {
        runner: RunnerPtr,
        /// The 2025-era session (pinned by the caller), or null.
        session: ?*Runner.Session = null,
        /// The request's worker record, or null for a notification or a
        /// body that is not JSON-RPC.
        worker: ?*dispatch.Worker = null,
        /// The SSE reply, when the request is answered with one.
        stream: ?*http_stream.Stream = null,
        /// Channel of the listen stream this request answers.
        listen_channel: ?call_scope.Channel = null,
        /// The session's lifecycle reached `shutting_down` (a `shutdown`).
        stop: bool = false,

        const Self = @This();

        /// Dispatches `body` with the lock held and the session swapped in,
        /// writing to `sink`. Returns false, dispatching nothing, once the
        /// server is stopping.
        fn run(self: *Self, body: []const u8, sink: mcp.transport.Transport, streams: bool) bool {
            var scope = self.makeScope(sink, streams);
            const restore = call_scope.install(&scope);
            defer restore.restore();
            const adoption: ?dispatch.Adoption = if (self.worker) |worker| dispatch.adopt(worker) else null;
            defer if (adoption) |value| value.restore();
            self.acquire();
            if (self.runner.isStopping()) {
                self.release();
                return false;
            }
            const server = self.runner.server;
            server.handleMessage(self.runner.io, self.runner.allocator, body) catch {
                server.logError(self.runner.io, "HTTP JSON-RPC dispatch failed");
            };
            self.release();
            return true;
        }

        /// Runs `action` in the session's scope without the lock.
        fn runUnlocked(self: *Self, sink: mcp.transport.Transport, action: anytype) void {
            var scope = self.makeScope(sink, false);
            scope.blocking = null;
            const restore = call_scope.install(&scope);
            defer restore.restore();
            action.run(self.runner.server, self.runner.io);
        }

        fn makeScope(self: *Self, sink: mcp.transport.Transport, streams: bool) call_scope.Scope {
            return .{
                .server = self.runner.server,
                .sink = sink,
                .streams = streams,
                .session = if (self.session) |session| &session.link else null,
                .listen_channel = self.listen_channel,
                .blocking = .{ .context = self, .begin = blockingBegin, .end = blockingEnd },
            };
        }

        fn acquire(self: *Self) void {
            self.runner.dispatch_mutex.lockUncancelable(self.runner.io);
            if (self.session) |session| self.runner.server.swapLifecycle(&session.lifecycle);
            if (self.stream) |stream| stream.flush_inline = false;
        }

        fn release(self: *Self) void {
            if (self.session) |session| {
                self.runner.server.swapLifecycle(&session.lifecycle);
                session.link.mirror(session.lifecycle.log_level, session.lifecycle.state == .ready);
                if (session.lifecycle.state == .shutting_down) self.stop = true;
            }
            self.runner.dispatch_mutex.unlock(self.runner.io);
            // A POST reply has one writer, this thread, which now holds no lock.
            if (self.stream) |stream| {
                if (stream.kind == .post) {
                    stream.flush_inline = true;
                    stream.flush();
                }
            }
        }

        fn blockingBegin(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.release();
        }

        fn blockingEnd(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.acquire();
        }

        /// The SSE reply died. A 2026-07-28 request treats that as its
        /// cancellation; a 2025-era one keeps running ("Disconnection SHOULD
        /// NOT be interpreted as the client cancelling its request").
        fn onStreamDead(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            if (self.session != null) return;
            const worker = self.worker orelse return;
            worker.cancellation.request("the client closed the SSE stream");
        }

        /// The watchdog saw the client close the connection.
        fn onDisconnect(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            if (self.stream) |stream| return stream.markDead();
            onStreamDead(context);
        }
    };
}

fn markStreamDead(context: *anyopaque) void {
    const stream: *http_stream.Stream = @ptrCast(@alignCast(context));
    stream.markDead();
}

/// The response side of an SSE reply: headers, chunked writes bounded by the
/// connection's write deadline, and the closing chunk.
fn SseWire(comptime RunnerPtr: type, comptime SlotPtr: type) type {
    return struct {
        runner: RunnerPtr,
        slot: SlotPtr,
        body: http.BodyWriter = undefined,
        buffer: [1024]u8 = undefined,
        failed: bool = false,

        const Self = @This();

        fn wire(self: *Self) http_stream.Wire {
            return .{ .context = self, .write = write };
        }

        /// Sends the 200 head of an SSE response.
        fn start(self: *Self, request: *http.Server.Request, session_id: ?[]const u8) bool {
            if (!self.runner.enterPhase(self.slot, .writing)) return false;
            request.head.expect = null;
            var extra: [4]http.Header = .{
                .{ .name = "Content-Type", .value = "text/event-stream" },
                .{ .name = "Cache-Control", .value = "no-cache" },
                .{ .name = "X-Accel-Buffering", .value = "no" },
                undefined,
            };
            var count: usize = 3;
            if (session_id) |id| {
                extra[3] = .{ .name = session_header, .value = id };
                count = 4;
            }
            // As in `send`: std must never be left to read a request body while
            // it writes this head.
            self.body = request.respondStreaming(&self.buffer, .{ .respond_options = .{
                .status = .ok,
                .keep_alive = !bodyUnread(request),
                .extra_headers = extra[0..count],
            } }) catch return false;
            self.body.flush() catch return false;
            _ = self.runner.enterPhase(self.slot, .streaming);
            return true;
        }

        fn write(context: *anyopaque, bytes: []const u8) error{WriteFailed}!void {
            const self: *Self = @ptrCast(@alignCast(context));
            if (self.failed) return error.WriteFailed;
            if (!self.runner.enterPhase(self.slot, .writing)) {
                self.failed = true;
                return error.WriteFailed;
            }
            defer _ = self.runner.enterPhase(self.slot, .streaming);
            self.body.writer.writeAll(bytes) catch return self.fail();
            self.body.writer.flush() catch return self.fail();
            self.body.flush() catch return self.fail();
        }

        fn fail(self: *Self) error{WriteFailed} {
            self.failed = true;
            return error.WriteFailed;
        }

        /// Ends the response; returns whether the connection may be reused.
        fn finish(self: *Self, request: *http.Server.Request, stream: *http_stream.Stream) bool {
            if (self.failed or stream.dead.load(.acquire)) return false;
            if (!self.runner.enterPhase(self.slot, .writing)) return false;
            self.body.end() catch return false;
            return reusable(request, true);
        }
    };
}

fn rpcError(comptime code: i32, comptime message: []const u8) []const u8 {
    return std.fmt.comptimePrint("{{\"jsonrpc\":\"2.0\",\"error\":{{\"code\":{d},\"message\":\"{s}\"}},\"id\":null}}", .{ code, message });
}

fn supportedVersionList() []const u8 {
    comptime {
        var list: []const u8 = "";
        for (mcp.protocol.SUPPORTED_VERSIONS, 0..) |version, index| {
            list = list ++ (if (index == 0) "" else ", ") ++ version;
        }
        return list;
    }
}
