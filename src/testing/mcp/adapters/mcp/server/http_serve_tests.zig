//! End-to-end checks of the Streamable HTTP runner over a real loopback socket
//! on an ephemeral port: status codes (202 for notifications, 400 for a
//! missing session or bad protocol version, 404 for an unknown session, 403 for
//! a foreign Origin, 415 for a non-JSON media type, 406 for a GET that does not
//! accept SSE, 405 with Allow, 413), independent sessions with DELETE, chunked
//! bodies, idle-connection deadlines, backpressure at the connection cap, a
//! clean stop on `shutdown`, and the bearer-token gate (401 with
//! `WWW-Authenticate`) when authentication is on. SSE streams, live
//! cancellation, and concurrent dispatch are pinned in http_stream_tests.zig.

const std = @import("std");

const http_auth = @import("../../../../../adapters/mcp/server/http_auth.zig");
const http_runner = @import("../../../../../adapters/mcp/server/http_runner.zig");
const server_mod = @import("../../../../../adapters/mcp/server.zig");

const Server = server_mod.Server;
const Io = std.Io;

const initialize_body =
    \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}
;
const ping_body =
    \\{"jsonrpc":"2.0","id":2,"method":"ping"}
;

/// A server running `http_runner.serve` on its own task.
const Running = struct {
    server: Server,
    notice: http_runner.ListenNotice = .{},
    result: ?anyerror = null,
    task: ?Io.Future(void) = null,
    port: u16 = 0,
    /// Authentication the server enforces; most tests run without it.
    auth: http_runner.Auth = .disabled,
    /// Whole header lines `stop` sends with `shutdown` (the bearer token).
    stop_headers: []const u8 = "",
    /// Port the post-bind hook received.
    bound_port: u16 = 0,

    fn start(self: *Running, io: Io, timeouts: http_runner.Timeouts) !void {
        self.task = try io.concurrent(serveTask, .{ self, io, timeouts });
        try self.notice.event.wait(io);
        if (self.result) |err| return err;
        self.port = self.notice.port.load(.acquire);
    }

    fn serveTask(self: *Running, io: Io, timeouts: http_runner.Timeouts) void {
        defer self.notice.event.set(io);
        http_runner.serve(&self.server, io, std.testing.allocator, .{
            .host = "127.0.0.1",
            .port = 0,
            .auth = self.auth,
            .timeouts = timeouts,
            .on_bound = .{ .context = self, .call = onBound },
            .on_listen = &self.notice,
        }) catch |err| {
            self.result = err;
        };
    }

    fn onBound(context: *anyopaque, port: u16) anyerror!void {
        const self: *Running = @ptrCast(@alignCast(context));
        self.bound_port = port;
    }

    /// Cancels a server a failed test left running, so the test runner can exit.
    fn abort(self: *Running, io: Io) void {
        if (self.task) |*task| task.cancel(io);
        self.task = null;
    }

    /// Sends `shutdown` in `session` and waits for `serve` to return.
    fn stop(self: *Running, io: Io, session: []const u8) !void {
        var attempts: usize = 0;
        while (true) : (attempts += 1) {
            const reply = try post(io, self.port, session, self.stop_headers,
                \\{"jsonrpc":"2.0","id":99,"method":"shutdown"}
            );
            defer std.testing.allocator.free(reply);
            if (hasStatus(reply, 200)) break;
            if (attempts >= 50) return error.TestUnexpectedResult;
            try io.sleep(.fromMilliseconds(20), .awake);
        }
        if (self.task) |*task| task.await(io);
        self.task = null;
        if (self.result) |err| return err;
    }
};

fn roundTrip(io: Io, port: u16, request: []const u8) ![]u8 {
    const address = try Io.net.IpAddress.parse("127.0.0.1", port);
    const stream = try address.connect(io, .{ .mode = .stream, .protocol = .tcp });
    defer stream.close(io);
    var write_buffer: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    try writer.interface.writeAll(request);
    try writer.interface.flush();
    var read_buffer: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    return reader.interface.allocRemaining(std.testing.allocator, .limited(1 << 20));
}

/// POSTs a JSON body; `session` may be empty, `extra` holds whole header lines.
fn post(io: Io, port: u16, session: []const u8, extra: []const u8, body: []const u8) ![]u8 {
    const session_line = if (session.len == 0) "" else try std.fmt.allocPrint(std.testing.allocator, "Mcp-Session-Id: {s}\r\n", .{session});
    defer if (session.len != 0) std.testing.allocator.free(session_line);
    const request = try std.fmt.allocPrint(
        std.testing.allocator,
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nConnection: close\r\n{s}{s}Content-Length: {d}\r\n\r\n{s}",
        .{ port, session_line, extra, body.len, body },
    );
    defer std.testing.allocator.free(request);
    return roundTrip(io, port, request);
}

fn hasStatus(response: []const u8, status: u16) bool {
    var prefix: [16]u8 = undefined;
    const expected = std.fmt.bufPrint(&prefix, "HTTP/1.1 {d} ", .{status}) catch return false;
    return std.mem.startsWith(u8, response, expected);
}

fn expectStatus(response: []const u8, status: u16) !void {
    if (hasStatus(response, status)) return;
    std.debug.print("expected HTTP {d}, got:\n{s}\n", .{ status, response });
    return error.TestUnexpectedResult;
}

fn headerValue(response: []const u8, name: []const u8) ?[]const u8 {
    const head_end = std.mem.indexOf(u8, response, "\r\n\r\n") orelse return null;
    var lines = std.mem.splitSequence(u8, response[0..head_end], "\r\n");
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..colon], name)) return std.mem.trim(u8, line[colon + 1 ..], " ");
    }
    return null;
}

fn bodyOf(response: []const u8) []const u8 {
    const head_end = std.mem.indexOf(u8, response, "\r\n\r\n") orelse return "";
    return response[head_end + 4 ..];
}

/// Opens a session and returns its id (caller frees).
fn initialize(io: Io, port: u16) ![]u8 {
    const reply = try post(io, port, "", "", initialize_body);
    defer std.testing.allocator.free(reply);
    try expectStatus(reply, 200);
    const id = headerValue(reply, "Mcp-Session-Id") orelse return error.TestUnexpectedResult;
    return std.testing.allocator.dupe(u8, id);
}

fn expectPost(io: Io, port: u16, session: []const u8, extra: []const u8, payload: []const u8, status: u16) !void {
    const reply = try post(io, port, session, extra, payload);
    defer std.testing.allocator.free(reply);
    try expectStatus(reply, status);
}

test "http transport issues sessions and enforces the streamable http contract" {
    const io = std.testing.io;
    var running: Running = .{ .server = .init(std.testing.allocator, .{ .name = "test-server", .version = "1.0.0" }) };
    defer running.server.deinit();
    try running.start(io, .{ .idle_ms = 300, .body_ms = 2_000, .write_ms = 2_000 });
    defer running.abort(io);
    const port = running.port;

    const first = try initialize(io, port);
    defer std.testing.allocator.free(first);
    const second = try initialize(io, port);
    defer std.testing.allocator.free(second);
    try std.testing.expect(!std.mem.eql(u8, first, second));

    // Notifications are accepted with 202 and no body.
    {
        const reply = try post(io, port, first, "", "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 202);
        try std.testing.expectEqualStrings("", bodyOf(reply));
    }
    // Both sessions serve requests independently; responses echo the session.
    {
        const reply = try post(io, port, second, "MCP-Protocol-Version: 2025-11-25\r\n", ping_body);
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 200);
        try std.testing.expectEqualStrings(second, headerValue(reply, "Mcp-Session-Id").?);
        try std.testing.expect(std.mem.indexOf(u8, bodyOf(reply), "\"result\":{}") != null);
    }
    try expectPost(io, port, first, "", ping_body, 200);

    // Session and protocol-version gate.
    try expectPost(io, port, "", "", ping_body, 400);
    try expectPost(io, port, "0123456789abcdef0123456789abcdef", "", ping_body, 404);
    try expectPost(io, port, "not a session", "", ping_body, 400);
    try expectPost(io, port, first, "MCP-Protocol-Version: 1900-01-01\r\n", ping_body, 400);

    // Origin must be this server's own; Content-Type must be JSON.
    try expectPost(io, port, first, "Origin: http://localhost:5173\r\n", ping_body, 403);
    {
        const own_origin = try std.fmt.allocPrint(std.testing.allocator, "Origin: http://localhost:{d}\r\n", .{port});
        defer std.testing.allocator.free(own_origin);
        try expectPost(io, port, first, own_origin, ping_body, 200);
    }
    {
        const request = try std.fmt.allocPrint(std.testing.allocator, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: text/plain\r\nMcp-Session-Id: {s}\r\nConnection: close\r\nContent-Length: {d}\r\n\r\n{s}", .{ first, ping_body.len, ping_body });
        defer std.testing.allocator.free(request);
        const reply = try roundTrip(io, port, request);
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 415);
    }

    // GET opens a session stream only for a client that accepts SSE (406),
    // inside a session (400/404); other methods get 405 with Allow.
    {
        const reply = try roundTrip(io, port, "GET /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n");
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 406);
    }
    {
        const reply = try roundTrip(io, port, "GET /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept: text/event-stream\r\nConnection: close\r\n\r\n");
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 400);
        try std.testing.expect(std.mem.indexOf(u8, bodyOf(reply), "Mcp-Session-Id header is required") != null);
    }
    {
        const reply = try roundTrip(io, port, "PUT /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n");
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 405);
        try std.testing.expectEqualStrings("GET, POST, DELETE", headerValue(reply, "Allow").?);
    }
    // Chunked bodies are accepted; oversized and unframed bodies are not.
    {
        const request = try std.fmt.allocPrint(std.testing.allocator, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nMcp-Session-Id: {s}\r\nConnection: close\r\nTransfer-Encoding: chunked\r\n\r\n10\r\n{{\"jsonrpc\":\"2.0\"\r\n{x}\r\n{s}\r\n0\r\n\r\n", .{ first, ping_body.len - 16, ping_body[16..] });
        defer std.testing.allocator.free(request);
        const reply = try roundTrip(io, port, request);
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 200);
        try std.testing.expect(std.mem.indexOf(u8, bodyOf(reply), "\"id\":2") != null);
    }
    {
        const reply = try roundTrip(io, port, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: 4194305\r\n\r\n");
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 413);
    }
    {
        const reply = try roundTrip(io, port, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n");
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 411);
    }
    // A body that is not JSON-RPC gets the server's parse error with 400.
    {
        const reply = try post(io, port, first, "", "{ bad json");
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 400);
        try std.testing.expect(std.mem.indexOf(u8, bodyOf(reply), "-32700") != null);
    }

    // An idle connection neither blocks others nor lives past its deadline.
    {
        const address = try Io.net.IpAddress.parse("127.0.0.1", port);
        const idle = try address.connect(io, .{ .mode = .stream, .protocol = .tcp });
        defer idle.close(io);
        try expectPost(io, port, first, "", ping_body, 200);
        var read_buffer: [64]u8 = undefined;
        var reader = idle.reader(io, &read_buffer);
        const leftover = try reader.interface.allocRemaining(std.testing.allocator, .limited(64));
        defer std.testing.allocator.free(leftover);
        try std.testing.expectEqualStrings("", leftover);
    }

    // DELETE ends one session; the other keeps working.
    {
        const request = try std.fmt.allocPrint(std.testing.allocator, "DELETE /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nMcp-Session-Id: {s}\r\nConnection: close\r\n\r\n", .{second});
        defer std.testing.allocator.free(request);
        const reply = try roundTrip(io, port, request);
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 200);
    }
    try expectPost(io, port, second, "", ping_body, 404);
    try expectPost(io, port, first, "", ping_body, 200);

    try running.stop(io, first);
}

const modern_meta = "\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{}}";
const modern_tools_list = "{\"jsonrpc\":\"2.0\",\"id\":21,\"method\":\"tools/list\",\"params\":{" ++ modern_meta ++ "}}";
const modern_headers = "MCP-Protocol-Version: 2026-07-28\r\nMcp-Method: tools/list\r\n";

test "2026-07-28 requests are served without a session under the header rules" {
    const io = std.testing.io;
    var running: Running = .{ .server = .init(std.testing.allocator, .{ .name = "test-server", .version = "1.0.0" }) };
    defer running.server.deinit();
    try running.start(io, .{ .idle_ms = 300, .body_ms = 2_000, .write_ms = 2_000 });
    defer running.abort(io);
    const port = running.port;

    // Without the standard headers: 400 with a HeaderMismatch error carrying the id.
    {
        const reply = try post(io, port, "", "", modern_tools_list);
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 400);
        try std.testing.expect(std.mem.indexOf(u8, bodyOf(reply), "\"code\":-32020") != null);
        try std.testing.expect(std.mem.indexOf(u8, bodyOf(reply), "\"id\":21") != null);
        try std.testing.expect(headerValue(reply, "Mcp-Session-Id") == null);
    }
    // With them: served, stamped, and no session minted or echoed, even when
    // the client sends a session id.
    for ([_][]const u8{ "", "0123456789abcdef0123456789abcdef" }) |session| {
        const reply = try post(io, port, session, modern_headers, modern_tools_list);
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 200);
        try std.testing.expect(headerValue(reply, "Mcp-Session-Id") == null);
        try std.testing.expect(std.mem.indexOf(u8, bodyOf(reply), "\"resultType\":\"complete\"") != null);
    }
    // Mcp-Name is checked against params.name.
    {
        const call = "{\"jsonrpc\":\"2.0\",\"id\":22,\"method\":\"tools/call\",\"params\":{\"name\":\"missing_tool\"," ++ modern_meta ++ "}}";
        try expectPost(io, port, "", "MCP-Protocol-Version: 2026-07-28\r\nMcp-Method: tools/call\r\n", call, 400);
        try expectPost(io, port, "", "MCP-Protocol-Version: 2026-07-28\r\nMcp-Method: tools/call\r\nMcp-Name: other_tool\r\n", call, 400);
        // A matching header reaches the handler, whose error stays in-band.
        const reply = try post(io, port, "", "MCP-Protocol-Version: 2026-07-28\r\nMcp-Method: tools/call\r\nMcp-Name: =?base64?bWlzc2luZ190b29s?=\r\n", call);
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 200);
        try std.testing.expect(std.mem.indexOf(u8, bodyOf(reply), "Tool not found") != null);
    }
    // Modern errors keep their HTTP status: unsupported version 400, removed method 404.
    {
        const future = "{\"jsonrpc\":\"2.0\",\"id\":23,\"method\":\"tools/list\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2099-01-01\",\"io.modelcontextprotocol/clientCapabilities\":{}}}}";
        const reply = try post(io, port, "", "MCP-Protocol-Version: 2099-01-01\r\n", future);
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 400);
        try std.testing.expect(std.mem.indexOf(u8, bodyOf(reply), "-32022") != null);
        const ping = "{\"jsonrpc\":\"2.0\",\"id\":24,\"method\":\"ping\",\"params\":{" ++ modern_meta ++ "}}";
        try expectPost(io, port, "", "MCP-Protocol-Version: 2026-07-28\r\nMcp-Method: ping\r\n", ping, 404);
    }
    // A 2026-07-28 notification is accepted without headers or a session.
    try expectPost(io, port, "", "", "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":1," ++ modern_meta ++ "}}", 202);
    // One naming an unsupported version is refused with 400 and an id-less
    // -32022, not a 500 for the response it never produces.
    {
        const future = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":1,\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2099-01-01\",\"io.modelcontextprotocol/clientCapabilities\":{}}}}";
        const reply = try post(io, port, "", "", future);
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 400);
        try std.testing.expect(std.mem.indexOf(u8, bodyOf(reply), "\"code\":-32022") != null);
        try std.testing.expect(std.mem.indexOf(u8, bodyOf(reply), "\"id\":null") != null);
        try std.testing.expect(std.mem.indexOf(u8, bodyOf(reply), "\"requested\":\"2099-01-01\"") != null);
        try std.testing.expect(headerValue(reply, "Mcp-Session-Id") == null);
    }
    // 2025-era requests still need a session, and a session still works.
    try expectPost(io, port, "", "", ping_body, 400);
    const session = try initialize(io, port);
    defer std.testing.allocator.free(session);
    try expectPost(io, port, session, "", ping_body, 200);
    try running.stop(io, session);
}

test "connections beyond the cap wait for a slot instead of failing" {
    const io = std.testing.io;
    var running: Running = .{ .server = .init(std.testing.allocator, .{ .name = "test-server", .version = "1.0.0" }) };
    defer running.server.deinit();
    try running.start(io, .{ .idle_ms = 300 });
    defer running.abort(io);
    const port = running.port;
    const session = try initialize(io, port);
    defer std.testing.allocator.free(session);

    // Fill every slot with a silent connection; the next request queues in the
    // backlog and is served once the idle deadline frees a slot.
    const address = try Io.net.IpAddress.parse("127.0.0.1", port);
    var held: [http_runner.max_connections]Io.net.Stream = undefined;
    var opened: usize = 0;
    defer for (held[0..opened]) |stream| stream.close(io);
    while (opened < held.len) : (opened += 1) {
        held[opened] = try address.connect(io, .{ .mode = .stream, .protocol = .tcp });
    }
    try expectPost(io, port, session, "", ping_body, 200);
    try running.stop(io, session);
}

const test_token = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
const auth_line = "Authorization: Bearer " ++ test_token ++ "\r\n";

fn expectChallenge(response: []const u8, challenge: []const u8) !void {
    try expectStatus(response, 401);
    const value = headerValue(response, "WWW-Authenticate") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(challenge, value);
    try std.testing.expect(std.mem.indexOf(u8, bodyOf(response), "Unauthorized") != null);
}

test "http transport requires the bearer token on every request when auth is on" {
    const io = std.testing.io;
    var running: Running = .{
        .server = .init(std.testing.allocator, .{ .name = "test-server", .version = "1.0.0" }),
        .auth = .{ .bearer = .fromToken(test_token) },
        .stop_headers = auth_line,
    };
    defer running.server.deinit();
    try running.start(io, .{ .idle_ms = 300, .body_ms = 2_000, .write_ms = 2_000 });
    defer running.abort(io);
    const port = running.port;
    try std.testing.expectEqual(port, running.bound_port);

    // No credential: 401 with a bare challenge, before the method or body is looked at.
    {
        const reply = try post(io, port, "", "", initialize_body);
        defer std.testing.allocator.free(reply);
        try expectChallenge(reply, http_auth.challenge_missing);
    }
    {
        const request = try std.fmt.allocPrint(std.testing.allocator, "GET /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nConnection: close\r\n\r\n", .{port});
        defer std.testing.allocator.free(request);
        const reply = try roundTrip(io, port, request);
        defer std.testing.allocator.free(reply);
        try expectChallenge(reply, http_auth.challenge_missing);
    }
    // Another scheme counts as no bearer credential.
    {
        const reply = try post(io, port, "", "Authorization: Basic dXNlcjpwYXNz\r\n", initialize_body);
        defer std.testing.allocator.free(reply);
        try expectChallenge(reply, http_auth.challenge_missing);
    }
    // A wrong, empty, or repeated credential is an invalid token.
    const invalid_cases = [_][]const u8{
        "Authorization: Bearer " ++ test_token[0..63] ++ "0\r\n",
        "Authorization: Bearer " ++ test_token[1..] ++ "\r\n",
        "Authorization: Bearer\r\n",
        auth_line ++ auth_line,
    };
    for (invalid_cases) |extra| {
        const reply = try post(io, port, "", extra, initialize_body);
        defer std.testing.allocator.free(reply);
        try expectChallenge(reply, http_auth.challenge_invalid);
    }

    // The token opens a session; the scheme name is case-insensitive.
    const session = blk: {
        const reply = try post(io, port, "", "authorization: bearer " ++ test_token ++ "\r\n", initialize_body);
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 200);
        const id = headerValue(reply, "Mcp-Session-Id") orelse return error.TestUnexpectedResult;
        break :blk try std.testing.allocator.dupe(u8, id);
    };
    defer std.testing.allocator.free(session);
    try expectPost(io, port, session, auth_line, ping_body, 200);
    // Every request needs it, including ones inside an open session.
    try expectPost(io, port, session, "", ping_body, 401);
    // Host and Origin are still checked first.
    try expectPost(io, port, session, auth_line ++ "Origin: http://localhost:5173\r\n", ping_body, 403);
    // DELETE needs the token too.
    {
        const request = try std.fmt.allocPrint(std.testing.allocator, "DELETE /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nMcp-Session-Id: {s}\r\nConnection: close\r\n\r\n", .{ port, session });
        defer std.testing.allocator.free(request);
        const reply = try roundTrip(io, port, request);
        defer std.testing.allocator.free(reply);
        try expectChallenge(reply, http_auth.challenge_missing);
    }
    try running.stop(io, session);
}

test "a failing post-bind hook stops serve with its error" {
    const io = std.testing.io;
    var server: Server = .init(std.testing.allocator, .{ .name = "test-server", .version = "1.0.0" });
    defer server.deinit();
    const Hook = struct {
        fn fail(_: *anyopaque, _: u16) anyerror!void {
            return error.TokenFileUnwritable;
        }
    };
    var context: u8 = 0;
    try std.testing.expectError(error.TokenFileUnwritable, http_runner.serve(&server, io, std.testing.allocator, .{
        .host = "127.0.0.1",
        .port = 0,
        .auth = .disabled,
        .on_bound = .{ .context = &context, .call = Hook.fail },
    }));
}
