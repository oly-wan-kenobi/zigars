//! Streamable HTTP SSE channel and live cancellation, end to end over a real
//! loopback socket: a `tools/call` whose client accepts `text/event-stream`
//! is answered with an SSE stream that carries its progress and log lines and
//! ends with the response, while a JSON-only client keeps single JSON bodies;
//! ping and read-only calls are answered while a call waits in a blocking
//! section; `notifications/cancelled` stops a running call and drops a queued
//! one; a session GET stream receives resource updates and session log lines
//! (one per session, 409 for a second, closed by DELETE); an elicitation
//! request rides the call's stream and its answer arrives on another POST;
//! `subscriptions/listen` is a long-lived stream that gets the graceful
//! closure at shutdown; and a 2026-07-28 call is cancelled when its stream is
//! closed. Unit checks cover the stream queue, the stream registry, the
//! session pins, and the Accept header parser.

const std = @import("std");
const builtin = @import("builtin");
const mcp = @import("mcp");

const call_scope = @import("../../../../../adapters/mcp/server/call_scope.zig");
const http_policy = @import("../../../../../adapters/mcp/server/http_policy.zig");
const http_runner = @import("../../../../../adapters/mcp/server/http_runner.zig");
const http_sessions = @import("../../../../../adapters/mcp/server/http_sessions.zig");
const http_stream = @import("../../../../../adapters/mcp/server/http_stream.zig");
const server_mod = @import("../../../../../adapters/mcp/server.zig");

const Server = server_mod.Server;
const Io = std.Io;
const ToolResult = mcp.tools.ToolResult;
const ToolError = mcp.tools.ToolError;

/// Upper bound for every wait in this file; a regression fails instead of hanging.
const wait_budget_ms: u64 = 10_000;

const initialize_body =
    \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{"elicitation":{"form":{}}},"clientInfo":{"name":"t","version":"1"}}}
;
const initialized_body =
    \\{"jsonrpc":"2.0","method":"notifications/initialized"}
;
const sse_accept = "Accept: application/json, text/event-stream\r\n";
const modern_meta = "\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{}}";

/// Shared state of the fixture tools and resource.
const Fixture = struct {
    /// Calls of `wait_cancel` that started.
    started: std.atomic.Value(u32) = .init(0),
    /// Calls of `wait_cancel` that saw their token flip.
    observed: std.atomic.Value(u32) = .init(0),
    /// Rendered by `test://counter`; bumped by `bump`.
    counter: std.atomic.Value(u32) = .init(0),
    /// Token of the latest `wait_cancel` call, set before `started` counts it.
    job_token: ?@import("cancellation").Token = null,
};

fn fixtureFrom(user_data: ?*anyopaque) *Fixture {
    return @ptrCast(@alignCast(user_data.?));
}

fn textResult(comptime text: []const u8) ToolResult {
    const content = comptime [_]mcp.types.ContentBlock{.{ .text = .{ .text = text } }};
    return .{ .content = &content };
}

/// Reports four subprocess samples from blocking sections and logs one line
/// from handler code, the way the command runner and ZLS do.
fn progressTool(_: ?*anyopaque, server: *Server, io: Io, _: std.mem.Allocator, _: ?std.json.Value) ToolError!ToolResult {
    const token = server.currentCancellationToken() orelse return textResult("no-token");
    server.forwardLog(io, .warning, "test", "tool log line");
    for (0..4) |index| {
        token.beginBlocking();
        token.reportProgress(.{ .argv = &.{ "zig", "build" }, .elapsed_ms = index * 10, .stderr_lines = index });
        sleepMs(io, 10);
        token.endBlocking();
    }
    return textResult("progress-done");
}

/// Waits in a blocking section until its token is cancelled.
fn waitCancelTool(user_data: ?*anyopaque, server: *Server, io: Io, _: std.mem.Allocator, _: ?std.json.Value) ToolError!ToolResult {
    const fixture = fixtureFrom(user_data);
    const token = server.currentCancellationToken() orelse return textResult("no-token");
    fixture.job_token = token;
    _ = fixture.started.fetchAdd(1, .acq_rel);
    token.beginBlocking();
    defer token.endBlocking();
    const started = nowMs(io);
    while (nowMs(io) - started < wait_budget_ms) {
        if (token.isCancelled()) {
            _ = fixture.observed.fetchAdd(1, .acq_rel);
            return textResult("observed-cancellation");
        }
        sleepMs(io, 5);
    }
    return textResult("cancellation-never-arrived");
}

fn bumpTool(user_data: ?*anyopaque, _: *Server, _: Io, _: std.mem.Allocator, _: ?std.json.Value) ToolError!ToolResult {
    _ = fixtureFrom(user_data).counter.fetchAdd(1, .acq_rel);
    return textResult("bumped");
}

/// Stands in for `zigars_job_cancel`: stops the running `wait_cancel` call.
fn jobCancelTool(user_data: ?*anyopaque, _: *Server, _: Io, _: std.mem.Allocator, _: ?std.json.Value) ToolError!ToolResult {
    const fixture = fixtureFrom(user_data);
    if (fixture.started.load(.acquire) == 0) return textResult("no-running-job");
    _ = fixture.job_token.?.request("zigars_job_cancel");
    return textResult("job-cancel-delivered");
}

fn readOnlyTool(_: ?*anyopaque, _: *Server, _: Io, _: std.mem.Allocator, _: ?std.json.Value) ToolError!ToolResult {
    return textResult("read-only-done");
}

fn elicitTool(_: ?*anyopaque, server: *Server, io: Io, allocator: std.mem.Allocator, _: ?std.json.Value) ToolError!ToolResult {
    var params: std.json.ObjectMap = .empty;
    params.put(allocator, "message", .{ .string = "Apply?" }) catch return error.OutOfMemory;
    const response = server.requestClientProtocol(io, allocator, .{
        .feature = .elicitation,
        .method = "elicitation/create",
        .params = .{ .object = params },
        .timeout_ms = wait_budget_ms,
    }) catch return error.OutOfMemory;
    // The handler allocator is the call's arena, which owns the cloned result.
    if (response.status == .accepted and response.used) return textResult("elicitation-accepted");
    if (response.status == .unsupported) return textResult("elicitation-unsupported");
    return textResult("elicitation-not-accepted");
}

fn counterResource(user_data: ?*anyopaque, _: Io, allocator: std.mem.Allocator, uri: []const u8) mcp.resources.ResourceError!mcp.resources.ResourceContent {
    const fixture = fixtureFrom(user_data);
    const text = std.fmt.allocPrint(allocator, "{{\"counter\":{d}}}", .{fixture.counter.load(.acquire)}) catch return error.OutOfMemory;
    return .{ .uri = uri, .mimeType = "application/json", .text = text };
}

fn resourceDeinit(allocator: std.mem.Allocator, content: mcp.resources.ResourceContent) void {
    if (content.text) |text| allocator.free(text);
}

/// A server running `http_runner.serve` on its own task with the fixture tools.
const Running = struct {
    server: Server,
    fixture: Fixture = .{},
    notice: http_runner.ListenNotice = .{},
    result: ?anyerror = null,
    task: ?Io.Future(void) = null,
    port: u16 = 0,

    fn init(self: *Running) !void {
        self.* = .{ .server = .init(std.testing.allocator, .{ .name = "stream-server", .version = "1.0.0" }) };
        const server = &self.server;
        server.enableLogging();
        server.dispatch.progress_interval_ms = 0;
        try server.addResourceWithDeinit(.{ .uri = "test://counter", .name = "counter", .handler = counterResource, .user_data = &self.fixture }, resourceDeinit);
        try server.allowResourceSubscription("test://counter");
        server.enableResourceSubscriptions();
        try server.addTool(.{ .name = "progress", .handler = progressTool, .cancellable = true });
        try server.addTool(.{ .name = "wait_cancel", .handler = waitCancelTool, .user_data = &self.fixture, .cancellable = true });
        try server.addTool(.{ .name = "bump", .handler = bumpTool, .user_data = &self.fixture });
        try server.addTool(.{ .name = "zigars_job_cancel", .handler = jobCancelTool, .user_data = &self.fixture });
        try server.addTool(.{ .name = "read_only", .handler = readOnlyTool, .annotations = .{ .readOnlyHint = true, .destructiveHint = false } });
        try server.addTool(.{ .name = "elicit", .handler = elicitTool });
    }

    fn deinit(self: *Running) void {
        self.server.deinit();
    }

    fn start(self: *Running, io: Io) !void {
        self.task = try io.concurrent(serveTask, .{ self, io });
        try self.notice.event.wait(io);
        if (self.result) |err| return err;
        self.port = self.notice.port.load(.acquire);
    }

    fn serveTask(self: *Running, io: Io) void {
        defer self.notice.event.set(io);
        http_runner.serve(&self.server, io, std.testing.allocator, .{
            .host = "127.0.0.1",
            .port = 0,
            .auth = .disabled,
            .timeouts = .{ .idle_ms = 2_000, .body_ms = 2_000, .write_ms = 2_000 },
            .on_listen = &self.notice,
        }) catch |err| {
            self.result = err;
        };
    }

    fn abort(self: *Running, io: Io) void {
        if (self.task) |*task| task.cancel(io);
        self.task = null;
    }

    /// Sends `shutdown` in `session` and waits for `serve` to return.
    fn stop(self: *Running, io: Io, session: []const u8) !void {
        try self.requestShutdown(io, session);
        try self.awaitStopped(io);
    }

    /// Sends `shutdown` in `session`; `serve` stops once its open streams end.
    fn requestShutdown(self: *Running, io: Io, session: []const u8) !void {
        const reply = try post(io, self.port, session, "", "{\"jsonrpc\":\"2.0\",\"id\":99,\"method\":\"shutdown\"}");
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 200);
    }

    /// Waits for `serve` to return.
    fn awaitStopped(self: *Running, io: Io) !void {
        if (self.task) |*task| task.await(io);
        self.task = null;
        if (self.result) |err| return err;
    }

    /// Opens a session that completed its handshake; caller frees the id.
    fn openSession(self: *Running, io: Io) ![]u8 {
        const reply = try post(io, self.port, "", "", initialize_body);
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 200);
        const id = try std.testing.allocator.dupe(u8, headerValue(reply, "Mcp-Session-Id") orelse return error.TestUnexpectedResult);
        errdefer std.testing.allocator.free(id);
        const ack = try post(io, self.port, id, "", initialized_body);
        defer std.testing.allocator.free(ack);
        try expectStatus(ack, 202);
        return id;
    }
};

/// A client connection that reads its response incrementally. A guard task
/// shuts the socket down after `wait_budget_ms`, so a missing event fails
/// the read instead of hanging the test.
const Conn = struct {
    io: Io,
    stream: Io.net.Stream,
    read_buffer: [8 * 1024]u8 = undefined,
    reader: Io.net.Stream.Reader = undefined,
    received: std.ArrayList(u8) = .empty,
    guard: ?Io.Future(void) = null,
    closed: bool = false,

    fn open(self: *Conn, io: Io, port: u16, request: []const u8) !void {
        const address = try Io.net.IpAddress.parse("127.0.0.1", port);
        self.* = .{ .io = io, .stream = try address.connect(io, .{ .mode = .stream, .protocol = .tcp }) };
        self.reader = self.stream.reader(io, &self.read_buffer);
        var write_buffer: [2048]u8 = undefined;
        var writer = self.stream.writer(io, &write_buffer);
        try writer.interface.writeAll(request);
        try writer.interface.flush();
        self.guard = io.concurrent(guardTask, .{ self.stream, io }) catch null;
    }

    fn guardTask(stream: Io.net.Stream, io: Io) void {
        io.sleep(.fromMilliseconds(@intCast(wait_budget_ms)), .awake) catch return;
        stream.shutdown(io, .both) catch {};
    }

    fn deinit(self: *Conn) void {
        if (self.guard) |*task| task.cancel(self.io);
        if (!self.closed) self.stream.close(self.io);
        self.received.deinit(std.testing.allocator);
    }

    /// Closes the socket from the client side (the client went away).
    fn hangUp(self: *Conn) void {
        if (self.guard) |*task| task.cancel(self.io);
        self.guard = null;
        self.stream.close(self.io);
        self.closed = true;
    }

    /// Reads until `needle` occurs in what was received; false on EOF.
    fn readUntil(self: *Conn, needle: []const u8) !bool {
        while (std.mem.indexOf(u8, self.received.items, needle) == null) {
            if (!try self.readMore()) return false;
        }
        return true;
    }

    /// Reads until the server closes the connection.
    fn readToEnd(self: *Conn) !void {
        while (try self.readMore()) {}
    }

    fn readMore(self: *Conn) !bool {
        self.reader.interface.fillMore() catch |err| switch (err) {
            error.EndOfStream => return false,
            error.ReadFailed => return false,
        };
        const data = self.reader.interface.buffered();
        try self.received.appendSlice(std.testing.allocator, data);
        self.reader.interface.toss(data.len);
        return true;
    }

    fn count(self: *Conn, needle: []const u8) usize {
        return std.mem.count(u8, self.received.items, needle);
    }
};

fn roundTrip(io: Io, port: u16, request: []const u8) ![]u8 {
    var conn: Conn = undefined;
    try conn.open(io, port, request);
    defer conn.deinit();
    try conn.readToEnd();
    return std.testing.allocator.dupe(u8, conn.received.items);
}

fn postRequest(session: []const u8, extra: []const u8, body: []const u8) ![]u8 {
    const session_line = if (session.len == 0) "" else try std.fmt.allocPrint(std.testing.allocator, "Mcp-Session-Id: {s}\r\n", .{session});
    defer if (session.len != 0) std.testing.allocator.free(session_line);
    return std.fmt.allocPrint(
        std.testing.allocator,
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nConnection: close\r\n{s}{s}Content-Length: {d}\r\n\r\n{s}",
        .{ session_line, extra, body.len, body },
    );
}

fn post(io: Io, port: u16, session: []const u8, extra: []const u8, body: []const u8) ![]u8 {
    const request = try postRequest(session, extra, body);
    defer std.testing.allocator.free(request);
    return roundTrip(io, port, request);
}

/// Starts a POST whose response is read incrementally.
fn openPost(conn: *Conn, io: Io, port: u16, session: []const u8, extra: []const u8, body: []const u8) !void {
    const request = try postRequest(session, extra, body);
    defer std.testing.allocator.free(request);
    try conn.open(io, port, request);
}

fn openGet(conn: *Conn, io: Io, port: u16, session: []const u8) !void {
    const request = try std.fmt.allocPrint(std.testing.allocator, "GET /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept: text/event-stream\r\nConnection: close\r\nMcp-Session-Id: {s}\r\n\r\n", .{session});
    defer std.testing.allocator.free(request);
    try conn.open(io, port, request);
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

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) return;
    std.debug.print("missing {s} in:\n{s}\n", .{ needle, haystack });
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

fn nowMs(io: Io) u64 {
    const ns = Io.Clock.now(.awake, io).nanoseconds;
    return @intCast(@divTrunc(ns, std.time.ns_per_ms));
}

fn sleepMs(io: Io, ms: i64) void {
    io.sleep(.fromMilliseconds(ms), .awake) catch {};
}

/// Polls `value` until it reaches `target`; false after the wait budget.
fn waitFor(io: Io, value: *std.atomic.Value(u32), target: u32) bool {
    const started = nowMs(io);
    while (nowMs(io) - started < wait_budget_ms) {
        if (value.load(.acquire) >= target) return true;
        sleepMs(io, 2);
    }
    return false;
}

test "a tools/call answered with SSE carries progress and log lines, then its response" {
    const io = std.testing.io;
    var running: Running = undefined;
    try running.init();
    defer running.deinit();
    try running.start(io);
    defer running.abort(io);
    const session = try running.openSession(io);
    defer std.testing.allocator.free(session);

    const call = "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"progress\",\"arguments\":{},\"_meta\":{\"progressToken\":\"tok\"}}}";
    {
        const reply = try post(io, running.port, session, sse_accept, call);
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 200);
        try std.testing.expectEqualStrings("text/event-stream", headerValue(reply, "Content-Type").?);
        try std.testing.expectEqualStrings(session, headerValue(reply, "Mcp-Session-Id").?);
        try std.testing.expectEqualStrings("chunked", headerValue(reply, "transfer-encoding").?);
        const progress_at = std.mem.indexOf(u8, reply, "\"method\":\"notifications/progress\"") orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, reply, "\"progressToken\":\"tok\""));
        try expectContains(reply, "event: message\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\"");
        try expectContains(reply, "tool log line");
        const response_at = std.mem.indexOf(u8, reply, "\"id\":5,\"result\"") orelse return error.TestUnexpectedResult;
        try std.testing.expect(progress_at < response_at);
        try expectContains(reply[response_at..], "progress-done");
        // The response ends the stream: nothing follows it but the last chunk.
        try std.testing.expect(std.mem.endsWith(u8, reply, "\n\n\r\n0\r\n\r\n"));
    }
    // A client that accepts only JSON keeps getting one JSON body.
    {
        const reply = try post(io, running.port, session, "Accept: application/json\r\n", call);
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 200);
        try std.testing.expectEqualStrings("application/json", headerValue(reply, "Content-Type").?);
        try std.testing.expect(std.mem.indexOf(u8, reply, "notifications/progress") == null);
        try std.testing.expect(std.mem.indexOf(u8, reply, "event:") == null);
        try expectContains(reply, "progress-done");
    }
    // Requests other than tools/call keep JSON bodies even when SSE is accepted.
    {
        const reply = try post(io, running.port, session, sse_accept, "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"ping\"}");
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 200);
        try std.testing.expectEqualStrings("application/json", headerValue(reply, "Content-Type").?);
    }
    try running.stop(io, session);
}

test "ping and read-only calls are answered while a call waits, and cancels stop running and queued calls" {
    const io = std.testing.io;
    var running: Running = undefined;
    try running.init();
    defer running.deinit();
    try running.start(io);
    defer running.abort(io);
    const session = try running.openSession(io);
    defer std.testing.allocator.free(session);
    const port = running.port;

    var first: Conn = undefined;
    try openPost(&first, io, port, session, sse_accept, "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"tools/call\",\"params\":{\"name\":\"wait_cancel\",\"arguments\":{}}}");
    defer first.deinit();
    try std.testing.expect(waitFor(io, &running.fixture.started, 1));

    // The running call holds no lock while it waits.
    {
        const started = nowMs(io);
        const reply = try post(io, port, session, "", "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"ping\"}");
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 200);
        try std.testing.expect(nowMs(io) - started < 2_000);
    }
    {
        const reply = try post(io, port, session, "", "{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"tools/call\",\"params\":{\"name\":\"read_only\",\"arguments\":{}}}");
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 200);
        try expectContains(reply, "read-only-done");
    }
    {
        const reply = try post(io, port, session, "", "{\"jsonrpc\":\"2.0\",\"id\":13,\"method\":\"resources/read\",\"params\":{\"uri\":\"test://counter\"}}");
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 200);
        try expectContains(reply, "counter");
    }

    // A second call that is not read-only waits for its turn; a cancel drops it.
    var second: Conn = undefined;
    try openPost(&second, io, port, session, "", "{\"jsonrpc\":\"2.0\",\"id\":14,\"method\":\"tools/call\",\"params\":{\"name\":\"bump\",\"arguments\":{}}}");
    defer second.deinit();
    sleepMs(io, 100);
    try std.testing.expectEqual(@as(u32, 0), running.fixture.counter.load(.acquire));
    {
        const reply = try post(io, port, session, "", "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":14}}");
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 202);
    }
    try second.readToEnd();
    try expectContains(second.received.items, "Request cancelled before it started");
    try std.testing.expectEqual(@as(u32, 0), running.fixture.counter.load(.acquire));

    // Another session's cancel with the same id reaches nothing.
    const other = try running.openSession(io);
    defer std.testing.allocator.free(other);
    {
        const reply = try post(io, port, other, "", "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":10}}");
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 202);
    }
    sleepMs(io, 50);
    try std.testing.expectEqual(@as(u32, 0), running.fixture.observed.load(.acquire));
    // The owning session's cancel stops the running call.
    {
        const reply = try post(io, port, session, "", "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":10,\"reason\":\"user stopped\"}}");
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 202);
    }
    try first.readToEnd();
    try expectContains(first.received.items, "observed-cancellation");
    try std.testing.expectEqual(@as(u32, 1), running.fixture.observed.load(.acquire));
    try running.stop(io, session);
}

test "zigars_job_cancel stops a running call without waiting for the tool gate" {
    const io = std.testing.io;
    var running: Running = undefined;
    try running.init();
    defer running.deinit();
    try running.start(io);
    defer running.abort(io);
    const session = try running.openSession(io);
    defer std.testing.allocator.free(session);
    const port = running.port;

    // The running call holds the tool gate; the cancel tool, like
    // tasks/cancel, must still reach it.
    var first: Conn = undefined;
    try openPost(&first, io, port, session, "", "{\"jsonrpc\":\"2.0\",\"id\":30,\"method\":\"tools/call\",\"params\":{\"name\":\"wait_cancel\",\"arguments\":{}}}");
    defer first.deinit();
    try std.testing.expect(waitFor(io, &running.fixture.started, 1));
    {
        const started = nowMs(io);
        const reply = try post(io, port, session, "", "{\"jsonrpc\":\"2.0\",\"id\":31,\"method\":\"tools/call\",\"params\":{\"name\":\"zigars_job_cancel\",\"arguments\":{\"job_id\":\"job-1\"}}}");
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 200);
        try expectContains(reply, "job-cancel-delivered");
        try std.testing.expect(nowMs(io) - started < wait_budget_ms / 2);
    }
    try first.readToEnd();
    try expectContains(first.received.items, "observed-cancellation");
    try running.stop(io, session);
}

test "calls queued behind shutdown are refused, and an SSE reply still gets its response" {
    const io = std.testing.io;
    var running: Running = undefined;
    try running.init();
    defer running.deinit();
    try running.start(io);
    defer running.abort(io);
    const session = try running.openSession(io);
    defer std.testing.allocator.free(session);
    const port = running.port;

    // A running call holds the tool gate; shutdown, then a call that is not
    // read-only, wait behind it in that order.
    var first: Conn = undefined;
    try openPost(&first, io, port, session, "", "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"tools/call\",\"params\":{\"name\":\"wait_cancel\",\"arguments\":{}}}");
    defer first.deinit();
    try std.testing.expect(waitFor(io, &running.fixture.started, 1));
    var shutdown: Conn = undefined;
    try openPost(&shutdown, io, port, session, "", "{\"jsonrpc\":\"2.0\",\"id\":20,\"method\":\"shutdown\"}");
    defer shutdown.deinit();
    sleepMs(io, 100);
    var queued: Conn = undefined;
    try openPost(&queued, io, port, session, sse_accept, "{\"jsonrpc\":\"2.0\",\"id\":21,\"method\":\"tools/call\",\"params\":{\"name\":\"bump\",\"arguments\":{}}}");
    defer queued.deinit();
    sleepMs(io, 100);

    // Ending the running call lets shutdown run; the call behind it must not.
    {
        const reply = try post(io, port, session, "", "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":10}}");
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 202);
    }
    try first.readToEnd();
    try shutdown.readToEnd();
    try expectStatus(shutdown.received.items, 200);
    try queued.readToEnd();
    try expectContains(queued.received.items, "text/event-stream");
    try expectContains(queued.received.items, "\"id\":21");
    try expectContains(queued.received.items, "Server is shutting down");
    try std.testing.expectEqual(@as(u32, 0), running.fixture.counter.load(.acquire));
    try running.awaitStopped(io);
}

test "an SSE event that cannot be queued leaves the queue as it was" {
    const xs: [256]u8 = @splat('x');
    const ys: [256]u8 = @splat('y');
    const payload = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"data\":\"" ++ xs ++ "\"}}\n" ++ ys;
    var failures: usize = 0;
    var fail_index: usize = 0;
    while (fail_index < 16) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index, .resize_fail_index = 0 });
        const allocator = failing.allocator();
        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(allocator);
        out.appendSlice(allocator, "event: message\ndata: {}\n\n") catch continue;
        const kept = out.items.len;
        http_stream.appendEvent(&out, allocator, payload) catch {
            failures += 1;
            // No partial event is left to corrupt the next one.
            try std.testing.expectEqual(kept, out.items.len);
            try std.testing.expectEqualStrings("event: message\ndata: {}\n\n", out.items);
            continue;
        };
    }
    try std.testing.expect(failures > 0);
}

test "a session GET stream carries resource updates and log lines until DELETE" {
    const io = std.testing.io;
    var running: Running = undefined;
    try running.init();
    defer running.deinit();
    try running.start(io);
    defer running.abort(io);
    const session = try running.openSession(io);
    defer std.testing.allocator.free(session);
    const port = running.port;

    // HTTP now advertises logging and resource subscriptions.
    {
        const reply = try post(io, port, "", "", initialize_body);
        defer std.testing.allocator.free(reply);
        try expectContains(reply, "\"logging\":{}");
        try expectContains(reply, "\"subscribe\":true");
    }

    var get: Conn = undefined;
    try openGet(&get, io, port, session);
    defer get.deinit();
    try std.testing.expect(try get.readUntil("\r\n\r\n"));
    try expectStatus(get.received.items, 200);
    try std.testing.expectEqualStrings("text/event-stream", headerValue(get.received.items, "Content-Type").?);

    // One GET stream per session.
    {
        const request = try std.fmt.allocPrint(std.testing.allocator, "GET /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept: text/event-stream\r\nConnection: close\r\nMcp-Session-Id: {s}\r\n\r\n", .{session});
        defer std.testing.allocator.free(request);
        const reply = try roundTrip(io, port, request);
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 409);
    }

    {
        const reply = try post(io, port, session, "", "{\"jsonrpc\":\"2.0\",\"id\":20,\"method\":\"resources/subscribe\",\"params\":{\"uri\":\"test://counter\"}}");
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 200);
        try expectContains(reply, "\"result\":{}");
    }
    {
        const reply = try post(io, port, session, "", "{\"jsonrpc\":\"2.0\",\"id\":21,\"method\":\"tools/call\",\"params\":{\"name\":\"bump\",\"arguments\":{}}}");
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 200);
        // The update goes to the GET stream, not into the call's reply.
        try std.testing.expect(std.mem.indexOf(u8, reply, "resources/updated") == null);
    }
    try std.testing.expect(try get.readUntil("\"method\":\"notifications/resources/updated\",\"params\":{\"uri\":\"test://counter\"}"));

    // A log line from a thread that handles no request reaches the session
    // stream once the session's level admits it.
    running.server.forwardLog(io, .debug, "test", "filtered debug line");
    running.server.forwardLog(io, .warning, "test", "background warning");
    try std.testing.expect(try get.readUntil("background warning"));
    try std.testing.expectEqual(@as(usize, 0), get.count("filtered debug line"));
    {
        const reply = try post(io, port, session, "", "{\"jsonrpc\":\"2.0\",\"id\":22,\"method\":\"logging/setLevel\",\"params\":{\"level\":\"debug\"}}");
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 200);
    }
    running.server.forwardLog(io, .debug, "test", "admitted debug line");
    try std.testing.expect(try get.readUntil("admitted debug line"));

    // DELETE ends the session and its stream.
    {
        const request = try std.fmt.allocPrint(std.testing.allocator, "DELETE /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nMcp-Session-Id: {s}\r\nConnection: close\r\n\r\n", .{session});
        defer std.testing.allocator.free(request);
        const reply = try roundTrip(io, port, request);
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 200);
    }
    try get.readToEnd();
    try std.testing.expect(std.mem.endsWith(u8, get.received.items, "0\r\n\r\n"));

    const live = try running.openSession(io);
    defer std.testing.allocator.free(live);
    try running.stop(io, live);
}

test "an elicitation request rides the call's stream and its answer arrives on a separate POST" {
    const io = std.testing.io;
    var running: Running = undefined;
    try running.init();
    defer running.deinit();
    try running.start(io);
    defer running.abort(io);
    const session = try running.openSession(io);
    defer std.testing.allocator.free(session);
    const port = running.port;

    // Without a stream for server-to-client requests the tool falls back.
    {
        const reply = try post(io, port, session, "", "{\"jsonrpc\":\"2.0\",\"id\":30,\"method\":\"tools/call\",\"params\":{\"name\":\"elicit\",\"arguments\":{}}}");
        defer std.testing.allocator.free(reply);
        try expectContains(reply, "elicitation-unsupported");
    }

    var call: Conn = undefined;
    try openPost(&call, io, port, session, sse_accept, "{\"jsonrpc\":\"2.0\",\"id\":31,\"method\":\"tools/call\",\"params\":{\"name\":\"elicit\",\"arguments\":{}}}");
    defer call.deinit();
    try std.testing.expect(try call.readUntil("\"method\":\"elicitation/create\""));
    const at = std.mem.indexOf(u8, call.received.items, "data: {\"jsonrpc\":\"2.0\",\"id\":").?;
    const id_start = at + "data: {\"jsonrpc\":\"2.0\",\"id\":".len;
    const id_end = std.mem.indexOfScalarPos(u8, call.received.items, id_start, ',').?;
    const answer = try std.fmt.allocPrint(std.testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"action\":\"accept\",\"content\":{{\"confirm\":true}}}}}}", .{call.received.items[id_start..id_end]});
    defer std.testing.allocator.free(answer);
    // An answer from another session does not complete the wait.
    const other = try running.openSession(io);
    defer std.testing.allocator.free(other);
    {
        const reply = try post(io, port, other, "", answer);
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 202);
    }
    {
        const reply = try post(io, port, session, "", answer);
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 202);
    }
    try call.readToEnd();
    try expectContains(call.received.items, "elicitation-accepted");
    try running.stop(io, session);
}

test "subscriptions/listen over HTTP stays open with tagged updates until the graceful closure" {
    const io = std.testing.io;
    var running: Running = undefined;
    try running.init();
    defer running.deinit();
    try running.start(io);
    defer running.abort(io);
    const port = running.port;
    const listen = "{\"jsonrpc\":\"2.0\",\"id\":\"l1\",\"method\":\"subscriptions/listen\",\"params\":{\"notifications\":{\"resourceSubscriptions\":[\"test://counter\",\"test://other\"]}," ++ modern_meta ++ "}}";
    const listen_headers = "MCP-Protocol-Version: 2026-07-28\r\nMcp-Method: subscriptions/listen\r\n";

    // Without SSE the listen cannot be a stream.
    {
        const reply = try post(io, port, "", listen_headers, listen);
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 200);
        try expectContains(reply, "\"code\":-32600");
        try expectContains(reply, "text/event-stream");
    }

    var stream: Conn = undefined;
    try openPost(&stream, io, port, "", listen_headers ++ sse_accept, listen);
    defer stream.deinit();
    try std.testing.expect(try stream.readUntil("notifications/subscriptions/acknowledged"));
    try expectContains(stream.received.items, "\"resourceSubscriptions\":[\"test://counter\"]");
    try std.testing.expect(headerValue(stream.received.items, "Mcp-Session-Id") == null);

    const session = try running.openSession(io);
    defer std.testing.allocator.free(session);
    {
        const reply = try post(io, port, session, "", "{\"jsonrpc\":\"2.0\",\"id\":40,\"method\":\"tools/call\",\"params\":{\"name\":\"bump\",\"arguments\":{}}}");
        defer std.testing.allocator.free(reply);
        try expectStatus(reply, 200);
    }
    try std.testing.expect(try stream.readUntil("\"io.modelcontextprotocol/subscriptionId\":\"l1\"},\"uri\":\"test://counter\""));

    // Shutdown answers the open stream with the graceful-closure result. The
    // stream is read while it is open, as a client would: once serving has
    // stopped, the server has closed a connection whose client never closed
    // its side, and Windows may then drop what the client had not read.
    try running.requestShutdown(io, session);
    try stream.readToEnd();
    try expectContains(stream.received.items, "\"id\":\"l1\",\"result\":{\"resultType\":\"complete\"");
    try std.testing.expect(std.mem.endsWith(u8, stream.received.items, "0\r\n\r\n"));
    try running.awaitStopped(io);
}

test "a 2026-07-28 call is cancelled when the client closes its SSE stream" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var running: Running = undefined;
    try running.init();
    defer running.deinit();
    try running.start(io);
    defer running.abort(io);
    const port = running.port;

    var call: Conn = undefined;
    try openPost(&call, io, port, "", "MCP-Protocol-Version: 2026-07-28\r\nMcp-Method: tools/call\r\nMcp-Name: wait_cancel\r\n" ++ sse_accept, "{\"jsonrpc\":\"2.0\",\"id\":50,\"method\":\"tools/call\",\"params\":{\"name\":\"wait_cancel\",\"arguments\":{}," ++ modern_meta ++ "}}");
    defer call.deinit();
    try std.testing.expect(try call.readUntil("\r\n\r\n"));
    try expectStatus(call.received.items, 200);
    try std.testing.expect(waitFor(io, &running.fixture.started, 1));
    call.hangUp();
    try std.testing.expect(waitFor(io, &running.fixture.observed, 1));

    const session = try running.openSession(io);
    defer std.testing.allocator.free(session);
    try running.stop(io, session);
}

test "a stream queues SSE events, drops what does not fit, and carries nothing after its response" {
    const Sink = struct {
        written: std.ArrayList(u8) = .empty,
        fail: bool = false,

        fn write(context: *anyopaque, bytes: []const u8) error{WriteFailed}!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.fail) return error.WriteFailed;
            self.written.appendSlice(std.testing.allocator, bytes) catch return error.WriteFailed;
        }
    };
    var sink: Sink = .{};
    defer sink.written.deinit(std.testing.allocator);
    var stream: http_stream.Stream = .{ .kind = .post, .io = std.testing.io, .allocator = std.testing.allocator, .wire = .{ .context = &sink, .write = Sink.write } };
    defer stream.deinit();

    stream.send("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{}}");
    try std.testing.expectEqual(@as(usize, 0), sink.written.items.len);
    stream.flush();
    try std.testing.expectEqualStrings("event: message\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{}}\n\n", sink.written.items);

    // A notification that does not fit is dropped; a POST stream stays alive.
    const big = try std.testing.allocator.alloc(u8, http_stream.max_pending_bytes + 1);
    defer std.testing.allocator.free(big);
    @memset(big, 'x');
    stream.enqueue(big, false);
    try std.testing.expectEqual(@as(u64, 1), stream.dropped);
    try std.testing.expect(!stream.dead.load(.acquire));

    // Writes happen inline once the producing thread holds no lock.
    stream.flush_inline = true;
    stream.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}");
    try expectContains(sink.written.items, "data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n");
    try std.testing.expect(stream.isAnswered());
    const before = sink.written.items.len;
    stream.send("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{}}");
    try std.testing.expectEqual(before, sink.written.items.len);

    // A failed write kills the stream and runs its hook once.
    const Counter = struct {
        calls: usize = 0,
        fn call(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
        }
    };
    var counter: Counter = .{};
    var broken: http_stream.Stream = .{ .kind = .get, .io = std.testing.io, .allocator = std.testing.allocator, .wire = .{ .context = &sink, .write = Sink.write }, .on_dead = .{ .context = &counter, .call = Counter.call } };
    defer broken.deinit();
    sink.fail = true;
    broken.enqueue("{\"jsonrpc\":\"2.0\",\"method\":\"x\"}", false);
    broken.flush();
    try std.testing.expect(broken.dead.load(.acquire));
    broken.markDead();
    try std.testing.expectEqual(@as(usize, 1), counter.calls);
    // Multi-line payloads become one data line each.
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(std.testing.allocator);
    try http_stream.appendEvent(&lines, std.testing.allocator, "a\r\nb");
    try std.testing.expectEqualStrings("event: message\ndata: a\ndata: b\n\n", lines.items);
}

test "a final response is queued once, even after the stream was closed" {
    const Sink = struct {
        fn write(_: *anyopaque, _: []const u8) error{WriteFailed}!void {}
    };
    var sink: u8 = 0;
    var stream: http_stream.Stream = .{ .kind = .listen, .io = std.testing.io, .allocator = std.testing.allocator, .wire = .{ .context = &sink, .write = Sink.write } };
    defer stream.deinit();
    stream.close();
    // A message queued after close is dropped...
    stream.enqueue("{\"jsonrpc\":\"2.0\",\"id\":\"l1\",\"result\":{}}", true);
    try std.testing.expect(!stream.isAnswered());
    // ...but the stream's own thread can still queue its final response, once.
    stream.enqueueFinal("{\"jsonrpc\":\"2.0\",\"id\":\"l1\",\"result\":{\"resultType\":\"complete\"}}");
    try std.testing.expect(stream.isAnswered());
    const queued = stream.pending.items.len;
    try std.testing.expect(queued > 0);
    stream.enqueueFinal("{\"jsonrpc\":\"2.0\",\"id\":\"l1\",\"result\":{}}");
    try std.testing.expectEqual(queued, stream.pending.items.len);
}

test "the stream registry bounds long-lived streams and gives each session one GET stream" {
    const io = std.testing.io;
    const Sink = struct {
        fn write(_: *anyopaque, _: []const u8) error{WriteFailed}!void {}
    };
    var context: u8 = 0;
    const wire: http_stream.Wire = .{ .context = &context, .write = Sink.write };
    var registry: http_stream.Registry = .{};
    var first_session: call_scope.SessionLink = .{ .uid = 1 };
    var second_session: call_scope.SessionLink = .{ .uid = 2 };
    var get_a: http_stream.Stream = .{ .kind = .get, .io = io, .allocator = std.testing.allocator, .wire = wire, .session = &first_session };
    defer get_a.deinit();
    var get_b: http_stream.Stream = .{ .kind = .get, .io = io, .allocator = std.testing.allocator, .wire = wire, .session = &first_session };
    defer get_b.deinit();
    var get_c: http_stream.Stream = .{ .kind = .get, .io = io, .allocator = std.testing.allocator, .wire = wire, .session = &second_session };
    defer get_c.deinit();
    try registry.register(io, &get_a);
    try std.testing.expectError(error.Conflict, registry.register(io, &get_b));
    try registry.register(io, &get_c);

    // Session channels reach only their own GET stream.
    registry.sessionChannel(2).deliver(io, "{\"jsonrpc\":\"2.0\",\"method\":\"n\"}");
    try std.testing.expect(get_c.pending.items.len > 0);
    try std.testing.expectEqual(@as(usize, 0), get_a.pending.items.len);
    // Log lines follow each session's mirrored threshold.
    second_session.mirror(.info, true);
    try std.testing.expect(registry.wantsLog(io, .warning));
    try std.testing.expect(!registry.wantsLog(io, .debug));

    var fillers: [http_stream.max_long_lived]http_stream.Stream = undefined;
    var registered: usize = 0;
    defer for (fillers[0..registered]) |*filler| filler.deinit();
    while (registered + 2 < http_stream.max_long_lived) : (registered += 1) {
        fillers[registered] = .{ .kind = .listen, .uid = registry.nextUid(), .io = io, .allocator = std.testing.allocator, .wire = wire };
        try registry.register(io, &fillers[registered]);
    }
    fillers[registered] = .{ .kind = .listen, .uid = registry.nextUid(), .io = io, .allocator = std.testing.allocator, .wire = wire };
    registered += 1;
    try std.testing.expectError(error.Full, registry.register(io, &fillers[registered - 1]));
    registry.unregister(io, &get_c);
    try registry.register(io, &fillers[registered - 1]);

    registry.closeAll(io);
    try std.testing.expectError(error.Stopped, registry.register(io, &get_c));
    try std.testing.expect(get_a.closing);
}

test "pinned sessions survive eviction and removal until the last unpin" {
    const Table = http_sessions.Table(Server.Lifecycle);
    var table: Table = .{};
    defer table.deinit(std.testing.allocator);
    const pinned = try table.create(std.testing.io, std.testing.allocator);
    const pinned_id = pinned.id;
    table.pin(pinned);
    try std.testing.expect(pinned.link.uid != 0);

    // A full table evicts an unpinned session, never the pinned one.
    for (1..http_sessions.max_sessions) |_| _ = try table.create(std.testing.io, std.testing.allocator);
    const newest = try table.create(std.testing.io, std.testing.allocator);
    try std.testing.expect(newest.link.uid > pinned.link.uid);
    try std.testing.expect(table.find(&pinned_id) == pinned);

    // Removing a pinned session hides it; the last unpin frees it.
    try std.testing.expect(!table.remove(std.testing.allocator, pinned));
    try std.testing.expect(table.find(&pinned_id) == null);
    const before = table.count();
    table.unpin(std.testing.allocator, pinned);
    try std.testing.expectEqual(before - 1, table.count());
}

test "Accept lists text/event-stream only when named with a nonzero quality" {
    try std.testing.expect(http_policy.acceptsEventStream("application/json, text/event-stream"));
    try std.testing.expect(http_policy.acceptsEventStream("Text/Event-Stream;q=0.5"));
    try std.testing.expect(http_policy.acceptsEventStream("text/event-stream ; charset=utf-8"));
    try std.testing.expect(!http_policy.acceptsEventStream("application/json"));
    try std.testing.expect(!http_policy.acceptsEventStream("*/*"));
    try std.testing.expect(!http_policy.acceptsEventStream("text/*"));
    try std.testing.expect(!http_policy.acceptsEventStream("text/event-stream;q=0"));
    try std.testing.expect(!http_policy.acceptsEventStream("text/event-stream; q=0.000"));
    try std.testing.expect(http_policy.acceptsEventStream("text/event-stream;q=0.001"));
    try std.testing.expect(!http_policy.acceptsEventStream(""));
}
