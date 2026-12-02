//! Tests for the MCP server's `initialize` shape and its server-to-client
//! notifications. Pins: vendor data stays under `_meta` (no top-level fields
//! outside the MCP schema), `serverInfo.icons` is projected, and resources are
//! listed with identifier-style names plus display titles.

const std = @import("std");
const mcp = @import("mcp");
const app_ports = @import("../../app/ports.zig");
const server_mod = @import("../../adapters/mcp/server.zig");

const Server = server_mod.Server;

/// Scripted transport: replays a fixed message slice and captures sent frames.
const ScriptTransport = struct {
    messages: []const []const u8,
    index: usize = 0,
    sent: std.ArrayList([]const u8) = .empty,

    fn deinit(self: *ScriptTransport, allocator: std.mem.Allocator) void {
        for (self.sent.items) |message| allocator.free(message);
        self.sent.deinit(allocator);
    }

    fn transport(self: *ScriptTransport) mcp.transport.Transport {
        return .{
            .ptr = self,
            .vtable = &.{ .send = sendVtable, .receive = receiveVtable, .close = closeVtable },
        };
    }

    fn sendVtable(ptr: *anyopaque, _: std.Io, allocator: std.mem.Allocator, message: []const u8) mcp.transport.Transport.SendError!void {
        const self: *ScriptTransport = @ptrCast(@alignCast(ptr));
        const owned = allocator.dupe(u8, message) catch return error.OutOfMemory;
        self.sent.append(allocator, owned) catch {
            allocator.free(owned);
            return error.OutOfMemory;
        };
    }

    fn receiveVtable(ptr: *anyopaque, _: std.Io, allocator: std.mem.Allocator) mcp.transport.Transport.ReceiveError!?[]const u8 {
        const self: *ScriptTransport = @ptrCast(@alignCast(ptr));
        if (self.index >= self.messages.len) return error.EndOfStream;
        const message = self.messages[self.index];
        self.index += 1;
        return allocator.dupe(u8, message) catch return error.OutOfMemory;
    }

    fn closeVtable(_: *anyopaque) void {}
};

/// Returns the first sent frame that answers request `id`, parsed.
fn responseFor(allocator: std.mem.Allocator, transport: *ScriptTransport, id: i64) !std.json.Parsed(std.json.Value) {
    for (transport.sent.items) |frame| {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, frame, .{});
        const frame_id = parsed.value.object.get("id");
        if (frame_id != null and frame_id.? == .integer and frame_id.?.integer == id) return parsed;
        parsed.deinit();
    }
    return error.TestExpectedEqual;
}

fn textResourceHandler(_: ?*anyopaque, _: std.Io, _: std.mem.Allocator, uri: []const u8) !mcp.resources.ResourceContent {
    return .{ .uri = uri, .text = "fixture", .mimeType = "text/plain" };
}

const initialize_frame = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"tester\",\"version\":\"1\"}}}";
const initialized_frame = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}";

test "initialize keeps vendor data under _meta and projects server icons" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const icons = [_]server_mod.Icon{.{ .src = "data:image/svg+xml;base64,PHN2Zy8+", .mimeType = "image/svg+xml", .sizes = &.{"any"} }};
    var server: Server = .init(allocator, .{
        .name = "fixture-server",
        .version = "1.0.0",
        .icons = &icons,
        .instructions = "Use fixture tools.",
        .trustManifestUri = "zigars://trust/manifest",
    });
    defer server.deinit();

    const messages = [_][]const u8{initialize_frame};
    var transport: ScriptTransport = .{ .messages = messages[0..] };
    defer transport.deinit(allocator);
    try server.runWithTransport(std.testing.io, allocator, transport.transport());

    const parsed = try responseFor(allocator, &transport, 1);
    defer parsed.deinit();
    const result = parsed.value.object.get("result").?.object;
    // Only fields from the MCP InitializeResult schema sit at the top level.
    for (result.keys()) |key| {
        const allowed = [_][]const u8{ "protocolVersion", "capabilities", "serverInfo", "instructions", "_meta" };
        var known = false;
        for (allowed) |name| known = known or std.mem.eql(u8, key, name);
        try std.testing.expect(known);
    }
    const link = result.get("_meta").?.object.get(server_mod.trust_manifest_meta_key).?.object;
    try std.testing.expectEqualStrings("zigars://trust/manifest", link.get("uri").?.string);
    try std.testing.expectEqualStrings("application/json", link.get("mimeType").?.string);

    const icon = result.get("serverInfo").?.object.get("icons").?.array.items[0].object;
    try std.testing.expectEqualStrings("data:image/svg+xml;base64,PHN2Zy8+", icon.get("src").?.string);
    try std.testing.expectEqualStrings("image/svg+xml", icon.get("mimeType").?.string);
    try std.testing.expectEqualStrings("any", icon.get("sizes").?.array.items[0].string);
}

test "resources/list carries identifier names and display titles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var server: Server = .init(allocator, .{ .name = "fixture-server", .version = "1.0.0" });
    defer server.deinit();
    try server.addResource(.{ .uri = "zigars://jobs", .name = "jobs", .title = "Zigars Jobs", .handler = textResourceHandler });

    const messages = [_][]const u8{
        initialize_frame,
        initialized_frame,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"resources/list\"}",
    };
    var transport: ScriptTransport = .{ .messages = messages[0..] };
    defer transport.deinit(allocator);
    try server.runWithTransport(std.testing.io, allocator, transport.transport());

    const parsed = try responseFor(allocator, &transport, 2);
    defer parsed.deinit();
    const resource = parsed.value.object.get("result").?.object.get("resources").?.array.items[0].object;
    try std.testing.expectEqualStrings("jobs", resource.get("name").?.string);
    try std.testing.expectEqualStrings("Zigars Jobs", resource.get("title").?.string);
}

/// Counts sent frames that contain `needle`.
fn countSent(transport: *ScriptTransport, needle: []const u8) usize {
    var count: usize = 0;
    for (transport.sent.items) |frame| {
        if (std.mem.indexOf(u8, frame, needle) != null) count += 1;
    }
    return count;
}

/// Runtime state a fixture tool mutates and a fixture resource renders.
var fixture_jobs: usize = 0;

fn jobsResourceHandler(_: ?*anyopaque, _: std.Io, allocator: std.mem.Allocator, uri: []const u8) !mcp.resources.ResourceContent {
    return .{ .uri = uri, .text = try std.fmt.allocPrint(allocator, "{{\"jobs\":{d}}}", .{fixture_jobs}), .mimeType = "application/json" };
}

fn startJobTool(_: ?*anyopaque, _: *Server, _: std.Io, _: std.mem.Allocator, _: ?std.json.Value) !mcp.tools.ToolResult {
    fixture_jobs += 1;
    return .{ .content = &.{} };
}

fn readOnlyTool(_: ?*anyopaque, _: *Server, _: std.Io, _: std.mem.Allocator, _: ?std.json.Value) !mcp.tools.ToolResult {
    return .{ .content = &.{} };
}

/// Forwards one warning and one debug runtime log line through the server.
fn loggingTool(_: ?*anyopaque, server: *Server, io: std.Io, _: std.mem.Allocator, _: ?std.json.Value) !mcp.tools.ToolResult {
    server.forwardLog(io, .warning, "lsp", "zls restarted");
    server.forwardLog(io, .debug, "lsp", "zls stderr line");
    return .{ .content = &.{} };
}

fn emptyPrompt(_: ?*anyopaque, _: std.Io, _: std.mem.Allocator, _: ?std.json.Value) ![]const mcp.prompts.PromptMessage {
    return &.{};
}

/// Server with logging, one subscribable resource, one plain resource, and fixture tools.
fn notificationServer(allocator: std.mem.Allocator) !Server {
    var server: Server = .init(allocator, .{ .name = "fixture-server", .version = "1.0.0" });
    errdefer server.deinit();
    server.enableLogging();
    try server.addResource(.{ .uri = "zigars://jobs", .name = "jobs", .handler = jobsResourceHandler });
    try server.addResource(.{ .uri = "zigars://workspace", .name = "workspace", .handler = textResourceHandler });
    try server.allowResourceSubscription("zigars://jobs");
    try std.testing.expectError(error.ResourceNotFound, server.allowResourceSubscription("zigars://missing"));
    server.enableResourceSubscriptions();
    try server.addPrompt(.{ .name = "prompt", .handler = emptyPrompt });
    try server.addTool(.{ .name = "start_job", .handler = startJobTool });
    try server.addTool(.{ .name = "read_only", .handler = readOnlyTool });
    try server.addTool(.{ .name = "log_lines", .handler = loggingTool });
    return server;
}

test "initialize advertises logging and subscriptions only where notifications are delivered" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // A persistent transport (stdio or custom) carries notifications.
    var stdio_server = try notificationServer(allocator);
    defer stdio_server.deinit();
    const messages = [_][]const u8{initialize_frame};
    var transport: ScriptTransport = .{ .messages = messages[0..] };
    defer transport.deinit(allocator);
    try stdio_server.runWithTransport(std.testing.io, allocator, transport.transport());
    const stdio_init = try responseFor(allocator, &transport, 1);
    defer stdio_init.deinit();
    const caps = stdio_init.value.object.get("result").?.object.get("capabilities").?.object;
    try std.testing.expect(caps.get("logging") != null);
    try std.testing.expect(caps.get("resources").?.object.get("subscribe").?.bool);
    try std.testing.expect(!caps.get("resources").?.object.get("listChanged").?.bool);
    try std.testing.expect(!caps.get("prompts").?.object.get("listChanged").?.bool);
    try std.testing.expect(!caps.get("tools").?.object.get("listChanged").?.bool);

    // The HTTP transport answers each POST with one JSON body: no channel.
    var http_server = try notificationServer(allocator);
    defer http_server.deinit();
    var http_transport: ScriptTransport = .{ .messages = &.{} };
    defer http_transport.deinit(allocator);
    http_server.transport = http_transport.transport();
    http_server.transport_name = "http";
    try http_server.handleMessage(std.testing.io, allocator, initialize_frame);
    try http_server.handleMessage(std.testing.io, allocator, initialized_frame);
    try http_server.handleMessage(std.testing.io, allocator, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"resources/subscribe\",\"params\":{\"uri\":\"zigars://jobs\"}}");
    const http_init = try responseFor(allocator, &http_transport, 1);
    defer http_init.deinit();
    const http_caps = http_init.value.object.get("result").?.object.get("capabilities").?.object;
    try std.testing.expect(http_caps.get("logging") == null);
    try std.testing.expect(!http_caps.get("resources").?.object.get("subscribe").?.bool);
    try std.testing.expectEqual(@as(usize, 1), countSent(&http_transport, "Resource subscriptions are not supported"));
    // No log line is forwarded over HTTP.
    http_server.forwardLog(std.testing.io, .emergency, "lsp", "never sent");
    try std.testing.expectEqual(@as(usize, 0), countSent(&http_transport, "notifications/message"));
}

test "resource subscriptions notify after a tool call changes the resource" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    fixture_jobs = 0;

    var server = try notificationServer(allocator);
    defer server.deinit();
    const messages = [_][]const u8{
        initialize_frame,
        initialized_frame,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"resources/subscribe\",\"params\":{\"uri\":\"zigars://workspace\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"resources/subscribe\",\"params\":{\"uri\":\"zigars://jobs\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"read_only\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"start_job\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{\"name\":\"read_only\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"resources/unsubscribe\",\"params\":{\"uri\":\"zigars://jobs\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/call\",\"params\":{\"name\":\"start_job\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"resources/subscribe\",\"params\":{}}",
    };
    var transport: ScriptTransport = .{ .messages = messages[0..] };
    defer transport.deinit(allocator);
    try server.runWithTransport(std.testing.io, allocator, transport.transport());

    // A resource zigars cannot watch is acknowledged without a watch: the
    // result's _meta says so and lists the subscribable resources.
    const unwatched = try responseFor(allocator, &transport, 2);
    defer unwatched.deinit();
    const detail = unwatched.value.object.get("result").?.object.get("_meta").?.object.get("dev.zigars/subscription").?.object;
    try std.testing.expect(!detail.get("watched").?.bool);
    try std.testing.expectEqualStrings("zigars://jobs", detail.get("subscribable").?.array.items[0].string);
    // Exactly one update: the job start, not the read-only calls, and none after unsubscribe.
    try std.testing.expectEqual(@as(usize, 1), countSent(&transport, "\"method\":\"notifications/resources/updated\""));
    try std.testing.expectEqual(@as(usize, 1), countSent(&transport, "\"uri\":\"zigars://jobs\""));
    try std.testing.expectEqual(@as(usize, 2), fixture_jobs);
    // The update follows the reply of the call that caused it.
    var reply_index: ?usize = null;
    var update_index: ?usize = null;
    for (transport.sent.items, 0..) |frame, index| {
        if (std.mem.indexOf(u8, frame, "\"id\":5") != null) reply_index = index;
        if (std.mem.indexOf(u8, frame, "notifications/resources/updated") != null) update_index = index;
    }
    try std.testing.expect(reply_index.? < update_index.?);
    const missing_uri = try responseFor(allocator, &transport, 9);
    defer missing_uri.deinit();
    try std.testing.expect(missing_uri.value.object.get("error") != null);
}

test "runtime log lines reach the client at or above its logging level" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var server = try notificationServer(allocator);
    defer server.deinit();
    const messages = [_][]const u8{
        initialize_frame,
        initialized_frame,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"log_lines\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"logging/setLevel\",\"params\":{\"level\":\"debug\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"log_lines\"}}",
    };
    var transport: ScriptTransport = .{ .messages = messages[0..] };
    defer transport.deinit(allocator);
    // Before the handshake nothing is forwarded.
    server.forwardLog(std.testing.io, .emergency, "main", "too early");
    try server.runWithTransport(std.testing.io, allocator, transport.transport());

    // Default level info: the first call forwards only the warning; after
    // setLevel debug the second call forwards both lines.
    try std.testing.expectEqual(@as(usize, 2), countSent(&transport, "\"data\":\"zls restarted\""));
    try std.testing.expectEqual(@as(usize, 1), countSent(&transport, "\"data\":\"zls stderr line\""));
    try std.testing.expectEqual(@as(usize, 3), countSent(&transport, "\"logger\":\"zigars/lsp\""));
    try std.testing.expectEqual(@as(usize, 0), countSent(&transport, "too early"));
    for (transport.sent.items) |frame| {
        if (std.mem.indexOf(u8, frame, "notifications/message") == null) continue;
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, frame, .{});
        defer parsed.deinit();
        const level = parsed.value.object.get("params").?.object.get("level").?.string;
        try std.testing.expect(std.mem.eql(u8, level, "warning") or std.mem.eql(u8, level, "debug"));
    }
    // Once the loop ends, forwarding stops.
    const before = transport.sent.items.len;
    server.forwardLog(std.testing.io, .emergency, "main", "after shutdown");
    try std.testing.expectEqual(before, transport.sent.items.len);
}

/// Audit sink counting forwarded log records with and without a request
/// correlation. Counters are atomic: a log line can arrive from any thread.
const LogAuditCapture = struct {
    with_correlation: std.atomic.Value(usize) = .init(0),
    without_correlation: std.atomic.Value(usize) = .init(0),
    attributed_to_tool: std.atomic.Value(usize) = .init(0),

    fn sink(self: *LogAuditCapture) app_ports.AuditSink {
        return .{ .ptr = self, .vtable = &.{ .append = append } };
    }

    fn append(ptr: *anyopaque, _: std.mem.Allocator, event: app_ports.AuditEvent) app_ports.AuditSink.AuditError!void {
        const self: *LogAuditCapture = @ptrCast(@alignCast(ptr));
        const method = event.mcp_method orelse return;
        if (!std.mem.eql(u8, method, "notifications/message")) return;
        const context = event.correlation orelse {
            _ = self.without_correlation.fetchAdd(1, .monotonic);
            return;
        };
        _ = self.with_correlation.fetchAdd(1, .monotonic);
        if (context.tool_name) |name| {
            if (std.mem.eql(u8, name, "thread_logs")) _ = self.attributed_to_tool.fetchAdd(1, .monotonic);
        }
    }
};

/// Whether the log thread outside request dispatch saw a request correlation.
var foreign_thread_saw_correlation: std.atomic.Value(bool) = .init(true);
/// Whether the tool handler's own thread saw its request correlation.
var handler_thread_saw_correlation = false;

/// Stands in for a ZLS reader thread: reads the correlation and forwards a line.
fn foreignLogThread(server: *Server, io: std.Io) void {
    foreign_thread_saw_correlation.store(server.currentCorrelation() != null, .release);
    server.forwardLog(io, .warning, "lsp", "reader thread line");
}

/// Forwards one line from a separate thread while this request is in flight,
/// then one from the handler's own thread.
fn threadLogsTool(_: ?*anyopaque, server: *Server, io: std.Io, _: std.mem.Allocator, _: ?std.json.Value) !mcp.tools.ToolResult {
    const thread = std.Thread.spawn(.{}, foreignLogThread, .{ server, io }) catch return error.ExecutionFailed;
    thread.join();
    handler_thread_saw_correlation = server.currentCorrelation() != null;
    server.forwardLog(io, .warning, "lsp", "handler thread line");
    return .{ .content = &.{} };
}

test "log lines forwarded off the request thread carry no request correlation" {
    // The server-wide correlation slot points into the dispatcher's stack
    // frame. A thread outside request dispatch (a ZLS reader or stderr pump)
    // must not read it: its audit record carries no correlation, while a line
    // logged on the request's own thread is still attributed to that call.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var server = try notificationServer(allocator);
    defer server.deinit();
    try server.addTool(.{ .name = "thread_logs", .handler = threadLogsTool });
    var capture: LogAuditCapture = .{};
    server.setAuditSink(capture.sink());
    foreign_thread_saw_correlation.store(true, .release);
    handler_thread_saw_correlation = false;

    const messages = [_][]const u8{
        initialize_frame,
        initialized_frame,
        "{\"jsonrpc\":\"2.0\",\"id\":\"string-id\",\"method\":\"tools/call\",\"params\":{\"name\":\"thread_logs\"}}",
    };
    var transport: ScriptTransport = .{ .messages = messages[0..] };
    defer transport.deinit(allocator);
    try server.runWithTransport(std.testing.io, allocator, transport.transport());

    // Both lines reach the client.
    try std.testing.expectEqual(@as(usize, 1), countSent(&transport, "\"data\":\"reader thread line\""));
    try std.testing.expectEqual(@as(usize, 1), countSent(&transport, "\"data\":\"handler thread line\""));
    // Only the request's own thread sees its correlation.
    try std.testing.expect(!foreign_thread_saw_correlation.load(.acquire));
    try std.testing.expect(handler_thread_saw_correlation);
    try std.testing.expectEqual(@as(usize, 1), capture.without_correlation.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 1), capture.with_correlation.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 1), capture.attributed_to_tool.load(.monotonic));
    // Outside any request, the dispatcher thread sees none either.
    try std.testing.expect(server.currentCorrelation() == null);
}

const modern_meta =
    \\"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}
;

/// A modern `tools/call` of `log_lines`, with `log_level_member` (empty, or
/// `,"io.modelcontextprotocol/logLevel":"<level>"`) added to its `_meta`.
fn modernLogCall(comptime id: []const u8, comptime log_level_member: []const u8) []const u8 {
    return "{\"jsonrpc\":\"2.0\",\"id\":" ++ id ++ ",\"method\":\"tools/call\",\"params\":{\"name\":\"log_lines\",\"arguments\":{}," ++ modern_meta ++ log_level_member ++ "}}}";
}

/// Index of the first sent frame containing `needle`.
fn indexOfSent(transport: *ScriptTransport, needle: []const u8) ?usize {
    for (transport.sent.items, 0..) |frame, index| {
        if (std.mem.indexOf(u8, frame, needle) != null) return index;
    }
    return null;
}

test "a modern request gets log lines only at the log level it sets, before its response" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var server = try notificationServer(allocator);
    defer server.deinit();
    const messages = [_][]const u8{
        modernLogCall("1", ""),
        modernLogCall("2", ",\"io.modelcontextprotocol/logLevel\":\"warning\""),
        modernLogCall("3", ",\"io.modelcontextprotocol/logLevel\":\"debug\""),
        modernLogCall("4", ",\"io.modelcontextprotocol/logLevel\":\"emergency\""),
    };
    var transport: ScriptTransport = .{ .messages = messages[0..] };
    defer transport.deinit(allocator);
    try server.runWithTransport(std.testing.io, allocator, transport.transport());

    // No level, no messages; warning gets the warning; debug gets both;
    // emergency gets neither. Three in all, never through the session.
    try std.testing.expectEqual(@as(usize, 3), countSent(&transport, "\"method\":\"notifications/message\""));
    try std.testing.expectEqual(@as(usize, 2), countSent(&transport, "\"data\":\"zls restarted\""));
    try std.testing.expectEqual(@as(usize, 1), countSent(&transport, "\"data\":\"zls stderr line\""));
    // Each line precedes the response of the request that asked for it.
    const first_reply = indexOfSent(&transport, "\"id\":1,").?;
    const second_reply = indexOfSent(&transport, "\"id\":2,").?;
    const third_reply = indexOfSent(&transport, "\"id\":3,").?;
    for (transport.sent.items, 0..) |frame, index| {
        if (std.mem.indexOf(u8, frame, "notifications/message") == null) continue;
        try std.testing.expect(index > first_reply);
        try std.testing.expect(index < third_reply);
        if (std.mem.indexOf(u8, frame, "zls stderr line") != null) try std.testing.expect(index > second_reply);
        // Request-scoped lines carry no subscription id: they are not on a stream.
        try std.testing.expect(std.mem.indexOf(u8, frame, "subscriptionId") == null);
    }
}

test "modern requests and the legacy session never receive each other's log lines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var server = try notificationServer(allocator);
    defer server.deinit();
    const messages = [_][]const u8{
        initialize_frame,
        initialized_frame,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"logging/setLevel\",\"params\":{\"level\":\"debug\"}}",
        // The session wants debug, but this modern request set no level.
        modernLogCall("3", ""),
        // This one wants only emergencies: the session's level does not apply.
        modernLogCall("4", ",\"io.modelcontextprotocol/logLevel\":\"emergency\""),
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"log_lines\"}}",
    };
    var transport: ScriptTransport = .{ .messages = messages[0..] };
    defer transport.deinit(allocator);
    try server.runWithTransport(std.testing.io, allocator, transport.transport());

    // Only the legacy call's two lines went out, after the modern calls.
    try std.testing.expectEqual(@as(usize, 2), countSent(&transport, "\"method\":\"notifications/message\""));
    const modern_reply = indexOfSent(&transport, "\"id\":4,").?;
    try std.testing.expect(indexOfSent(&transport, "notifications/message").? > modern_reply);
}

test "server/discover advertises logging only where request-scoped messages are delivered" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var server = try notificationServer(allocator);
    defer server.deinit();
    var transport: ScriptTransport = .{ .messages = &.{} };
    defer transport.deinit(allocator);
    server.transport = transport.transport();
    const discover = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"server/discover\",\"params\":{" ++ modern_meta ++ "}}}";
    try server.handleMessage(std.testing.io, allocator, discover);
    const stdio = try responseFor(allocator, &transport, 1);
    defer stdio.deinit();
    try std.testing.expect(stdio.value.object.get("result").?.object.get("capabilities").?.object.get("logging") != null);

    server.transport_name = "http";
    for (transport.sent.items) |frame| allocator.free(frame);
    transport.sent.clearRetainingCapacity();
    try server.handleMessage(std.testing.io, allocator, discover);
    const http = try responseFor(allocator, &transport, 1);
    defer http.deinit();
    try std.testing.expect(http.value.object.get("result").?.object.get("capabilities").?.object.get("logging") == null);
}
