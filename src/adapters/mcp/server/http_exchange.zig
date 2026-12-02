//! One request/response exchange of the Streamable HTTP transport
//! (MCP 2025-11-25 sessions and 2026-07-28 session-less requests): the request
//! gate, body framing, session resolution, and the JSON-RPC dispatch.
//!
//! Gate order: loopback `Host` and same-origin `Origin` (403), the bearer
//! token (401 with `WWW-Authenticate`, see http_auth.zig), method (405 with
//! `Allow`), JSON media type (415), body framing and size (411/400/413). A POST
//! body that is not JSON-RPC is answered with the server's parse error (400).
//! A 2026-07-28 message (per-request `_meta`, or a 2026-07-28
//! `MCP-Protocol-Version`) is served without a session under the header and
//! status rules of http_modern.zig. Otherwise `initialize` always opens a new
//! session and returns its `Mcp-Session-Id`; every other message needs a
//! known session (400 when the header is missing, 404 when the session is
//! unknown) and, when present, a supported `MCP-Protocol-Version` (400).
//! Requests get their JSON-RPC response (200); notifications and responses
//! get 202 with no body. DELETE ends a session.
//!
//! Dispatch runs under the runner's dispatch lock with the session lifecycle
//! swapped into the server, so sessions share the tool runtime but each keeps
//! its own handshake state, client info, capabilities, and log level. A
//! 2026-07-28 request runs with no session swapped in: everything it declares
//! lives in its own `_meta`.
const std = @import("std");
const http = std.http;
const mcp = @import("mcp");

const http_modern = @import("http_modern.zig");
const http_policy = @import("http_policy.zig");
const http_sessions = @import("http_sessions.zig");
const HttpRequestTransport = @import("http_transport.zig").HttpRequestTransport;

/// Response header carrying the session id minted by `initialize`.
pub const session_header = "Mcp-Session-Id";

/// Methods the MCP endpoint serves, advertised in the 405 `Allow` header.
pub const allowed_methods = "POST, DELETE";

/// JSON-RPC error bodies (no `id`) for transport-level rejections.
pub const bodies = struct {
    pub const forbidden = rpcError(-32000, "Forbidden: Host must be a loopback host and Origin, when sent, must be this server's own origin");
    pub const unauthorized = rpcError(-32000, "Unauthorized: send Authorization: Bearer <token>; zigars prints the path of the file holding the token on stderr at startup");
    pub const method_not_allowed = rpcError(-32000, "Method Not Allowed: POST JSON-RPC messages and DELETE to end a session; this server offers no SSE stream");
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
    pub const no_response = rpcError(-32603, "Internal error: no JSON-RPC response was produced");
    pub const no_entropy = rpcError(-32603, "Internal error: could not generate a session id");
};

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
/// session table, the dispatch lock, and the connection phase hooks.
pub fn handle(runner: anytype, slot: anytype, request: *http.Server.Request) bool {
    const headers = http_policy.collect(request, runner.port, &runner.auth);
    if (!headers.host_ok or !headers.origin_ok) {
        return send(request, .{ .status = .forbidden, .body = bodies.forbidden, .keep_alive = false });
    }
    if (headers.auth.challenge()) |challenge| {
        return send(request, .{ .status = .unauthorized, .body = bodies.unauthorized, .www_authenticate = challenge, .keep_alive = false });
    }
    return switch (request.head.method) {
        .POST => handlePost(runner, slot, request, &headers),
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
    request.respond(reply.body, .{
        .status = reply.status,
        .keep_alive = reply.keep_alive,
        .extra_headers = extra[0..count],
    }) catch return false;
    return reply.keep_alive and request.head.keep_alive and request.server.reader.state == .ready;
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
    var transport: HttpRequestTransport = .{};
    defer transport.deinit(runner.allocator);
    var session_id: [http_sessions.id_len]u8 = undefined;
    const outcome = dispatchPost(runner, body, headers, &transport, &session_id);
    _ = runner.enterPhase(slot, .writing);
    const reusable = send(request, outcome.reply);
    if (outcome.stop) {
        runner.requestStop();
        return false;
    }
    return reusable;
}

fn handleDelete(runner: anytype, slot: anytype, request: *http.Server.Request, headers: *const http_policy.RequestHeaders) bool {
    const has_body = request.head.transfer_encoding != .none or (request.head.content_length orelse 0) > 0;
    if (!runner.enterPhase(slot, .dispatching)) {
        return send(request, .{ .status = .service_unavailable, .body = bodies.shutting_down, .keep_alive = false });
    }
    var reply: Reply = .{ .status = .ok };
    {
        runner.dispatch_mutex.lockUncancelable(runner.io);
        defer runner.dispatch_mutex.unlock(runner.io);
        switch (resolveSession(runner, headers)) {
            .reply => |rejection| reply = rejection,
            .found => |session| runner.sessions.remove(runner.server.allocator, session),
        }
    }
    reply.keep_alive = !has_body;
    _ = runner.enterPhase(slot, .writing);
    return send(request, reply);
}

const BodyError = error{ LengthRequired, Empty, TooLarge, ReadFailed, ExpectationFailed, OutOfMemory };

/// Reads the whole request body, framed by Content-Length or chunked transfer
/// encoding and bounded by `http_policy.max_body_size`.
fn readBody(allocator: std.mem.Allocator, request: *http.Server.Request, transfer_buffer: []u8) BodyError![]u8 {
    const content_length: ?usize = switch (request.head.transfer_encoding) {
        .chunked => null,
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
    const body = if (content_length) |len|
        reader.readAlloc(allocator, len) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.ReadFailed, error.EndOfStream => error.ReadFailed,
        }
    else
        // Reaching the limit fails, so allow one byte past the maximum body.
        reader.allocRemaining(allocator, .limited(http_policy.max_body_size + 1)) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.StreamTooLong => error.TooLarge,
            error.ReadFailed => error.ReadFailed,
        };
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
        error.ExpectationFailed => .{ .status = .expectation_failed, .body = bodies.expectation_failed, .keep_alive = false },
        error.ReadFailed, error.OutOfMemory => .{ .status = .bad_request, .body = bodies.read_failed, .keep_alive = false },
    };
}

/// What a POST body is, decided before taking the dispatch lock.
const Kind = union(enum) {
    /// Not a JSON-RPC message; the server answers with a parse error.
    invalid,
    /// An `initialize` request: opens a new session.
    initialize,
    /// Any other request: answered with its JSON-RPC response.
    request,
    /// A notification or a response to a server request: answered with 202.
    accepted,
    /// A 2026-07-28 message, served without a session with this status.
    modern: http.Status,
    /// A 2026-07-28 message refused before dispatch: this owned JSON-RPC
    /// error body, sent with 400 (null when it could not be allocated).
    modern_rejected: ?[]u8,
};

/// Classifies `body`; a `modern_rejected` body is owned by `allocator`.
fn classify(allocator: std.mem.Allocator, body: []const u8, headers: *const http_policy.RequestHeaders) Kind {
    const parsed = mcp.jsonrpc.parseMessage(allocator, body) catch return .invalid;
    defer parsed.deinit();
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
        .notification, .response, .error_response => .accepted,
    };
}

const PostOutcome = struct {
    reply: Reply,
    /// The message was `shutdown`: stop serving once the reply is written.
    stop: bool = false,
};

/// Routes one POST body through the server under the dispatch lock. Reply
/// bodies may borrow `transport`; `session_id` receives the id to echo.
fn dispatchPost(runner: anytype, body: []const u8, headers: *const http_policy.RequestHeaders, transport: *HttpRequestTransport, session_id: *[http_sessions.id_len]u8) PostOutcome {
    const kind = classify(runner.allocator, body, headers);
    if (kind == .modern_rejected) {
        const rejection = kind.modern_rejected orelse return .{ .reply = .{ .status = .internal_server_error, .body = bodies.no_response } };
        // The transport owns the body from here and frees it after the reply.
        transport.response_message = rejection;
        return .{ .reply = .{ .status = .bad_request, .body = rejection } };
    }
    runner.dispatch_mutex.lockUncancelable(runner.io);
    defer runner.dispatch_mutex.unlock(runner.io);
    if (runner.isStopping()) {
        return .{ .reply = .{ .status = .service_unavailable, .body = bodies.shutting_down, .keep_alive = false } };
    }
    switch (kind) {
        .modern_rejected => unreachable,
        .modern => |status| {
            // No session: a sent `Mcp-Session-Id` is ignored and none is echoed.
            runMessage(runner, body, transport);
            if (status == .accepted) return .{ .reply = .{ .status = .accepted } };
            const response = transport.response_message orelse {
                return .{ .reply = .{ .status = .internal_server_error, .body = bodies.no_response } };
            };
            return .{ .reply = .{ .status = status, .body = response } };
        },
        .invalid => {
            // Parsed outside any session: the parse-error path reads no lifecycle state.
            runMessage(runner, body, transport);
            return .{ .reply = .{ .status = .bad_request, .body = transport.response_message orelse bodies.no_response } };
        },
        .initialize => {
            const session = runner.sessions.create(runner.io, runner.server.allocator) catch {
                return .{ .reply = .{ .status = .internal_server_error, .body = bodies.no_entropy } };
            };
            runInSession(runner, &session.lifecycle, body, transport);
            const response = transport.response_message orelse {
                runner.sessions.remove(runner.server.allocator, session);
                return .{ .reply = .{ .status = .internal_server_error, .body = bodies.no_response } };
            };
            // A refused initialize leaves the lifecycle untouched: keep no session.
            if (session.lifecycle.state == .uninitialized) {
                runner.sessions.remove(runner.server.allocator, session);
                return .{ .reply = .{ .status = .ok, .body = response } };
            }
            session_id.* = session.id;
            return .{ .reply = .{ .status = .ok, .body = response, .session_id = session_id } };
        },
        .request, .accepted => {
            const session = switch (resolveSession(runner, headers)) {
                .reply => |rejection| return .{ .reply = rejection },
                .found => |found| found,
            };
            runInSession(runner, &session.lifecycle, body, transport);
            const stop = session.lifecycle.state == .shutting_down;
            if (kind == .accepted) return .{ .reply = .{ .status = .accepted }, .stop = stop };
            const response = transport.response_message orelse {
                return .{ .reply = .{ .status = .internal_server_error, .body = bodies.no_response }, .stop = stop };
            };
            session_id.* = session.id;
            return .{ .reply = .{ .status = .ok, .body = response, .session_id = session_id }, .stop = stop };
        },
    }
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

/// Dispatches `body` with `lifecycle` swapped into the server for the call.
fn runInSession(runner: anytype, lifecycle: anytype, body: []const u8, transport: *HttpRequestTransport) void {
    runner.server.swapLifecycle(lifecycle);
    defer runner.server.swapLifecycle(lifecycle);
    runMessage(runner, body, transport);
}

/// Dispatches `body` with `transport` capturing the server's reply.
fn runMessage(runner: anytype, body: []const u8, transport: *HttpRequestTransport) void {
    const server = runner.server;
    const previous = server.transport;
    server.transport = transport.transport();
    defer server.transport = previous;
    server.handleMessage(runner.io, runner.allocator, body) catch {
        server.logError(runner.io, "HTTP JSON-RPC dispatch failed");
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
