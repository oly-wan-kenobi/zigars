//! MCP 2026-07-28 `subscriptions/listen` tests. Pins: the acknowledgment is
//! the first message of a stream, carries its id in `_meta`, and lists only
//! what zigars honors (subscribable resources; never list changes, which
//! cannot happen); resource updates go to each stream that asked, tagged
//! with its id, and only after the call that changed the resource; an open
//! stream blocks no other request and gets no response until the loop stops,
//! when it gets the graceful-closure result; `notifications/cancelled` ends a
//! stream with no response; malformed filters, reused ids, oversized ids, and
//! a full table are rejected before any acknowledgment; the method needs the
//! modern `_meta` and a transport that carries notifications; and
//! `server/discover` advertises `resources.subscribe` only where streams work.

const std = @import("std");
const mcp = @import("mcp");
const server_mod = @import("../../adapters/mcp/server.zig");
const resource_subscriptions = @import("../../adapters/mcp/server/resource_subscriptions.zig");

const Server = server_mod.Server;

const modern_meta =
    \\"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{},"io.modelcontextprotocol/clientInfo":{"name":"listen-test","version":"1"}}
;
const subscription_key = "io.modelcontextprotocol/subscriptionId";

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
        return .{ .ptr = self, .vtable = &.{ .send = send, .receive = receive, .close = close } };
    }

    fn send(ptr: *anyopaque, _: std.Io, allocator: std.mem.Allocator, message: []const u8) mcp.transport.Transport.SendError!void {
        const self: *ScriptTransport = @ptrCast(@alignCast(ptr));
        const owned = allocator.dupe(u8, message) catch return error.OutOfMemory;
        self.sent.append(allocator, owned) catch {
            allocator.free(owned);
            return error.OutOfMemory;
        };
    }

    fn receive(ptr: *anyopaque, _: std.Io, allocator: std.mem.Allocator) mcp.transport.Transport.ReceiveError!?[]const u8 {
        const self: *ScriptTransport = @ptrCast(@alignCast(ptr));
        if (self.index >= self.messages.len) return error.EndOfStream;
        const message = self.messages[self.index];
        self.index += 1;
        return allocator.dupe(u8, message) catch return error.OutOfMemory;
    }

    fn close(_: *anyopaque) void {}

    /// Sent frames containing `needle`.
    fn count(self: *const ScriptTransport, needle: []const u8) usize {
        var total: usize = 0;
        for (self.sent.items) |frame| total += @intFromBool(std.mem.indexOf(u8, frame, needle) != null);
        return total;
    }

    /// Index of the first sent frame containing `needle`.
    fn indexOf(self: *const ScriptTransport, needle: []const u8) ?usize {
        for (self.sent.items, 0..) |frame, index| {
            if (std.mem.indexOf(u8, frame, needle) != null) return index;
        }
        return null;
    }

    /// The last sent frame, parsed.
    fn last(self: *const ScriptTransport, allocator: std.mem.Allocator) !std.json.Parsed(std.json.Value) {
        const frame = self.sent.getLastOrNull() orelse return error.TestExpectedEqual;
        return std.json.parseFromSlice(std.json.Value, allocator, frame, .{});
    }
};

/// Runtime state a fixture tool mutates and a fixture resource renders.
var fixture_jobs: usize = 0;

fn jobsResource(_: ?*anyopaque, _: std.Io, allocator: std.mem.Allocator, uri: []const u8) !mcp.resources.ResourceContent {
    return .{ .uri = uri, .text = try std.fmt.allocPrint(allocator, "{{\"jobs\":{d}}}", .{fixture_jobs}), .mimeType = "application/json" };
}

fn staticResource(_: ?*anyopaque, _: std.Io, _: std.mem.Allocator, uri: []const u8) !mcp.resources.ResourceContent {
    return .{ .uri = uri, .text = "fixed", .mimeType = "text/plain" };
}

fn startJobTool(_: ?*anyopaque, _: *Server, _: std.Io, _: std.mem.Allocator, _: ?std.json.Value) !mcp.tools.ToolResult {
    fixture_jobs += 1;
    return .{ .content = &.{} };
}

fn readOnlyTool(_: ?*anyopaque, _: *Server, _: std.Io, _: std.mem.Allocator, _: ?std.json.Value) !mcp.tools.ToolResult {
    return .{ .content = &.{} };
}

fn emptyPrompt(_: ?*anyopaque, _: std.Io, _: std.mem.Allocator, _: ?std.json.Value) ![]const mcp.prompts.PromptMessage {
    return &.{};
}

/// Server with one subscribable and one plain resource, a prompt, and tools.
fn listenServer(allocator: std.mem.Allocator) !Server {
    var server: Server = .init(allocator, .{ .name = "listen-server", .version = "2.0.0" });
    errdefer server.deinit();
    try server.addResource(.{ .uri = "zigars://jobs", .name = "jobs", .handler = jobsResource });
    try server.addResource(.{ .uri = "zigars://workspace", .name = "workspace", .handler = staticResource });
    try server.allowResourceSubscription("zigars://jobs");
    server.enableResourceSubscriptions();
    try server.addPrompt(.{ .name = "prompt", .handler = emptyPrompt });
    try server.addTool(.{ .name = "start_job", .handler = startJobTool });
    try server.addTool(.{ .name = "read_only", .handler = readOnlyTool });
    return server;
}

fn modernRequest(comptime id: []const u8, comptime method: []const u8, comptime extra_params: []const u8) []const u8 {
    return "{\"jsonrpc\":\"2.0\",\"id\":" ++ id ++ ",\"method\":\"" ++ method ++ "\",\"params\":{" ++ modern_meta ++ extra_params ++ "}}";
}

fn listenRequest(comptime id: []const u8, comptime filter: []const u8) []const u8 {
    return modernRequest(id, "subscriptions/listen", ",\"notifications\":" ++ filter);
}

fn parse(allocator: std.mem.Allocator, frame: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, allocator, frame, .{});
}

fn metaOf(object: std.json.ObjectMap) std.json.ObjectMap {
    return object.get("_meta").?.object;
}

test "subscriptions/listen acknowledges the honored filter and tags resource updates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    fixture_jobs = 0;

    var server = try listenServer(allocator);
    defer server.deinit();
    const messages = [_][]const u8{
        listenRequest("\"sub-1\"", "{\"toolsListChanged\":true,\"promptsListChanged\":true,\"resourcesListChanged\":true,\"resourceSubscriptions\":[\"zigars://jobs\",\"zigars://workspace\",\"zigars://jobs\",\"zigars://missing\"],\"futureFilter\":{}}"),
        listenRequest("42", "{\"toolsListChanged\":true}"),
        // The open streams block nothing: these are all answered.
        modernRequest("1", "tools/list", ""),
        modernRequest("2", "tools/call", ",\"name\":\"read_only\",\"arguments\":{}"),
        modernRequest("3", "tools/call", ",\"name\":\"start_job\",\"arguments\":{}"),
        modernRequest("4", "tools/call", ",\"name\":\"read_only\",\"arguments\":{}"),
    };
    var transport: ScriptTransport = .{ .messages = messages[0..] };
    defer transport.deinit(allocator);
    try server.runWithTransport(std.testing.io, allocator, transport.transport());

    // Each stream opens with its acknowledgment, tagged with its id.
    const ack_index = transport.indexOf("notifications/subscriptions/acknowledged").?;
    try std.testing.expectEqual(@as(usize, 0), ack_index);
    {
        const ack = try parse(allocator, transport.sent.items[0]);
        defer ack.deinit();
        const params = ack.value.object.get("params").?.object;
        try std.testing.expectEqualStrings("sub-1", metaOf(params).get(subscription_key).?.string);
        const honored = params.get("notifications").?.object;
        // List changes never happen here, so they are not promised.
        try std.testing.expectEqual(@as(usize, 1), honored.count());
        const uris = honored.get("resourceSubscriptions").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), uris.len);
        try std.testing.expectEqualStrings("zigars://jobs", uris[0].string);
    }
    {
        const ack = try parse(allocator, transport.sent.items[1]);
        defer ack.deinit();
        const params = ack.value.object.get("params").?.object;
        try std.testing.expectEqualStrings("notifications/subscriptions/acknowledged", ack.value.object.get("method").?.string);
        try std.testing.expectEqual(@as(i64, 42), metaOf(params).get(subscription_key).?.integer);
        try std.testing.expectEqual(@as(usize, 0), params.get("notifications").?.object.count());
    }
    try std.testing.expectEqual(@as(usize, 2), transport.count("notifications/subscriptions/acknowledged"));

    // Every other request got its response.
    for ([_][]const u8{ "\"id\":1,", "\"id\":2,", "\"id\":3,", "\"id\":4," }) |needle| try std.testing.expect(transport.count(needle) == 1);
    // One update, for the stream that asked, after the call that caused it.
    try std.testing.expectEqual(@as(usize, 1), transport.count("notifications/resources/updated"));
    const update_index = transport.indexOf("notifications/resources/updated").?;
    try std.testing.expect(transport.indexOf("\"id\":3,").? < update_index);
    {
        const update = try parse(allocator, transport.sent.items[update_index]);
        defer update.deinit();
        const params = update.value.object.get("params").?.object;
        try std.testing.expectEqualStrings("zigars://jobs", params.get("uri").?.string);
        try std.testing.expectEqualStrings("sub-1", metaOf(params).get(subscription_key).?.string);
    }
    try std.testing.expectEqual(@as(usize, 0), transport.count("list_changed"));

    // The loop end closed both streams gracefully, and only then.
    try std.testing.expectEqual(@as(usize, 0), resource_subscriptions.max_listens - freeSlots(&server));
    const closures = [_]struct { needle: []const u8, string_id: ?[]const u8, integer_id: i64 }{
        .{ .needle = "\"id\":\"sub-1\"", .string_id = "sub-1", .integer_id = 0 },
        .{ .needle = "\"id\":42", .string_id = null, .integer_id = 42 },
    };
    for (closures) |closure| {
        try std.testing.expectEqual(@as(usize, 1), transport.count(closure.needle));
        const index = transport.indexOf(closure.needle).?;
        try std.testing.expect(index > update_index);
        const response = try parse(allocator, transport.sent.items[index]);
        defer response.deinit();
        const result = response.value.object.get("result").?.object;
        try std.testing.expectEqualStrings("complete", result.get("resultType").?.string);
        const meta = metaOf(result);
        if (closure.string_id) |id| {
            try std.testing.expectEqualStrings(id, meta.get(subscription_key).?.string);
        } else {
            try std.testing.expectEqual(closure.integer_id, meta.get(subscription_key).?.integer);
        }
        try std.testing.expectEqualStrings("listen-server", meta.get("io.modelcontextprotocol/serverInfo").?.object.get("name").?.string);
    }
}

fn freeSlots(server: *const Server) usize {
    var free: usize = 0;
    for (server.listens) |stream| free += @intFromBool(!stream.active);
    return free;
}

test "notifications/cancelled ends a stream with no response" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    fixture_jobs = 0;

    var server = try listenServer(allocator);
    defer server.deinit();
    const messages = [_][]const u8{
        listenRequest("7", "{\"resourceSubscriptions\":[\"zigars://jobs\"]}"),
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":7,\"reason\":\"done\"}}",
        modernRequest("8", "tools/call", ",\"name\":\"start_job\",\"arguments\":{}"),
        // The id is free again: a new stream may use it.
        listenRequest("\"7\"", "{\"resourceSubscriptions\":[\"zigars://jobs\"]}"),
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":\"7\"}}",
    };
    var transport: ScriptTransport = .{ .messages = messages[0..] };
    defer transport.deinit(allocator);
    try server.runWithTransport(std.testing.io, allocator, transport.transport());

    try std.testing.expectEqual(@as(usize, 2), transport.count("notifications/subscriptions/acknowledged"));
    // The job started after the cancel: no update, and no response for the stream.
    try std.testing.expectEqual(@as(usize, 1), fixture_jobs);
    try std.testing.expectEqual(@as(usize, 0), transport.count("notifications/resources/updated"));
    try std.testing.expectEqual(@as(usize, 0), transport.count("\"id\":7"));
    try std.testing.expectEqual(@as(usize, 0), transport.count("\"id\":\"7\""));
    try std.testing.expectEqual(@as(usize, 1), transport.count("\"id\":8"));
    try std.testing.expectEqual(resource_subscriptions.max_listens, freeSlots(&server));
}

/// A server wired to a capture transport outside the message loop.
const Direct = struct {
    server: Server,
    transport: ScriptTransport = .{ .messages = &.{} },

    fn init(self: *Direct, allocator: std.mem.Allocator) !void {
        self.* = .{ .server = try listenServer(allocator) };
        self.server.transport = self.transport.transport();
    }

    fn deinit(self: *Direct, allocator: std.mem.Allocator) void {
        self.server.deinit();
        self.transport.deinit(allocator);
    }

    /// Handles `frame` and returns the error code of the reply it produced.
    fn errorCode(self: *Direct, allocator: std.mem.Allocator, frame: []const u8) !i64 {
        const before = self.transport.sent.items.len;
        try self.server.handleMessage(std.testing.io, allocator, frame);
        try std.testing.expectEqual(before + 1, self.transport.sent.items.len);
        const reply = try self.transport.last(allocator);
        defer reply.deinit();
        return reply.value.object.get("error").?.object.get("code").?.integer;
    }

    /// Handles `frame`, which must open a stream: one acknowledgment, no reply.
    fn opens(self: *Direct, allocator: std.mem.Allocator, frame: []const u8) !void {
        const before = self.transport.sent.items.len;
        try self.server.handleMessage(std.testing.io, allocator, frame);
        try std.testing.expectEqual(before + 1, self.transport.sent.items.len);
        try std.testing.expect(std.mem.indexOf(u8, self.transport.sent.getLast(), "notifications/subscriptions/acknowledged") != null);
    }
};

test "listen rejects malformed filters, reused or oversized ids, and a full table" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var d: Direct = undefined;
    try d.init(allocator);
    defer d.deinit(allocator);

    const malformed = [_][]const u8{
        modernRequest("1", "subscriptions/listen", ""),
        listenRequest("2", "[]"),
        listenRequest("3", "{\"toolsListChanged\":\"yes\"}"),
        listenRequest("4", "{\"resourceSubscriptions\":\"zigars://jobs\"}"),
        listenRequest("5", "{\"resourceSubscriptions\":[1]}"),
    };
    for (malformed) |frame| try std.testing.expectEqual(@as(i64, -32602), try d.errorCode(allocator, frame));

    try d.opens(allocator, listenRequest("10", "{}"));
    // The id of an open stream cannot open a second one.
    try std.testing.expectEqual(@as(i64, -32600), try d.errorCode(allocator, listenRequest("10", "{}")));
    // An integer and a string id are different streams.
    try d.opens(allocator, listenRequest("\"10\"", "{}"));

    const long_text: [resource_subscriptions.max_listen_id_len + 1]u8 = @splat('x');
    const long_id = "\"" ++ long_text ++ "\"";
    try std.testing.expectEqual(@as(i64, -32600), try d.errorCode(allocator, listenRequest(long_id, "{}")));

    var id: usize = 100;
    while (resource_subscriptions.max_listens - freeSlots(&d.server) < resource_subscriptions.max_listens) : (id += 1) {
        const frame = try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"subscriptions/listen\",\"params\":{{{s},\"notifications\":{{}}}}}}", .{ id, modern_meta });
        try d.opens(allocator, frame);
    }
    try std.testing.expectEqual(@as(i64, -32600), try d.errorCode(allocator, listenRequest("999", "{}")));
    const full = try d.transport.last(allocator);
    defer full.deinit();
    try std.testing.expect(std.mem.indexOf(u8, full.value.object.get("error").?.object.get("message").?.string, "Too many open subscriptions") != null);
}

test "listen needs the modern _meta and a transport that carries notifications" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var d: Direct = undefined;
    try d.init(allocator);
    defer d.deinit(allocator);

    // Without the modern _meta it is a malformed modern request, before and
    // after a legacy handshake.
    const legacy_listen = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"subscriptions/listen\",\"params\":{\"notifications\":{}}}";
    try std.testing.expectEqual(@as(i64, -32602), try d.errorCode(allocator, legacy_listen));
    try d.server.handleMessage(std.testing.io, allocator, "{\"jsonrpc\":\"2.0\",\"id\":\"init\",\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"c\",\"version\":\"1\"}}}");
    try d.server.handleMessage(std.testing.io, allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");
    try std.testing.expectEqual(@as(i64, -32602), try d.errorCode(allocator, legacy_listen));
    const reply = try d.transport.last(allocator);
    defer reply.deinit();
    try std.testing.expect(std.mem.startsWith(u8, reply.value.object.get("error").?.object.get("message").?.string, "subscriptions/listen requires"));

    // A transport that answers each request with one body cannot stream.
    d.server.transport_name = "http";
    try std.testing.expectEqual(@as(i64, -32600), try d.errorCode(allocator, listenRequest("2", "{\"resourceSubscriptions\":[\"zigars://jobs\"]}")));
    try std.testing.expectEqual(resource_subscriptions.max_listens, freeSlots(&d.server));
}

test "server/discover advertises resources.subscribe only where streams deliver updates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var d: Direct = undefined;
    try d.init(allocator);
    defer d.deinit(allocator);

    try d.server.handleMessage(std.testing.io, allocator, modernRequest("1", "server/discover", ""));
    const stdio = try d.transport.last(allocator);
    defer stdio.deinit();
    const stdio_caps = stdio.value.object.get("result").?.object.get("capabilities").?.object;
    try std.testing.expect(stdio_caps.get("resources").?.object.get("subscribe").?.bool);
    try std.testing.expect(!stdio_caps.get("resources").?.object.get("listChanged").?.bool);

    d.server.transport_name = "http";
    try d.server.handleMessage(std.testing.io, allocator, modernRequest("2", "server/discover", ""));
    const http = try d.transport.last(allocator);
    defer http.deinit();
    const http_caps = http.value.object.get("result").?.object.get("capabilities").?.object;
    try std.testing.expect(!http_caps.get("resources").?.object.get("subscribe").?.bool);
}
