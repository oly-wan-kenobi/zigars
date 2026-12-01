//! Tests for server-side client-protocol request helpers (elicitation, the
//! only one). Pins the contracts for: capability-gated fallback when the
//! client does not advertise the feature; timeout termination when no
//! matching response arrives; nested inbound request rejection while waiting
//! for a response; classifiers for accepted/declined/malformed/timeout
//! response shapes; and that declared sampling or roots never make the server
//! send `sampling/createMessage` or `roots/list`.

const std = @import("std");
const mcp = @import("mcp");
const server_mod = @import("../../adapters/mcp/server.zig");
const app_ports = @import("../../app/ports.zig");
const mcp_result = @import("../../adapters/mcp/result.zig");

const Server = server_mod.Server;

// Scripted transport: replays a fixed message slice and captures sent frames.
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
        // Return caller-owned memory: the protocol wait loop frees each received
        // frame, matching the production transport's ownership contract.
        return allocator.dupe(u8, message) catch return error.OutOfMemory;
    }

    fn closeVtable(_: *anyopaque) void {}
};

fn joinedSent(allocator: std.mem.Allocator, transport: *ScriptTransport) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (transport.sent.items) |message| {
        try out.appendSlice(allocator, message);
        try out.append(allocator, '\n');
    }
    return out.toOwnedSlice(allocator);
}

test "protocol helper scaffolds are capability aware" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var server: Server = .init(allocator, .{ .name = "helper-server", .version = "1.0.0" });
    defer server.deinit();

    const fallback = try server.tryElicitationCreate(std.testing.io, allocator, .{ .object = .empty });
    try std.testing.expectEqualStrings("protocol_helper_fallback", fallback.object.get("kind").?.string);
    try std.testing.expect(!fallback.object.get("supported").?.bool);

    server.client_capabilities = .{ .elicitation = .{ .form = .{} } };
    var transport = ScriptTransport{ .messages = &.{} };
    defer transport.deinit(allocator);
    server.transport = transport.transport();

    var elicit_params = std.json.ObjectMap.empty;
    try elicit_params.put(allocator, "message", .{ .string = "Need value" });
    const elicit = try server.tryElicitationCreate(std.testing.io, allocator, .{ .object = elicit_params });
    try std.testing.expect(elicit.object.get("supported").?.bool);
    try std.testing.expect(server.pending_requests.contains(elicit.object.get("request_id").?.integer));

    const sent = try joinedSent(allocator, &transport);
    try std.testing.expect(std.mem.indexOf(u8, sent, "elicitation/create") != null);
}

test "protocol helper response classifiers cover declined malformed and timeout responses" {
    var elicited = std.json.ObjectMap.empty;
    try elicited.put(std.testing.allocator, "action", .{ .string = "accept" });
    defer elicited.deinit(std.testing.allocator);
    try std.testing.expectEqual(Server.ProtocolResponseStatus.accepted, Server.classifyElicitationResponse(.{ .object = elicited }));

    var declined = std.json.ObjectMap.empty;
    try declined.put(std.testing.allocator, "action", .{ .string = "decline" });
    defer declined.deinit(std.testing.allocator);
    try std.testing.expectEqual(Server.ProtocolResponseStatus.declined, Server.classifyElicitationResponse(.{ .object = declined }));

    var malformed = std.json.ObjectMap.empty;
    try malformed.put(std.testing.allocator, "action", .{ .integer = 1 });
    defer malformed.deinit(std.testing.allocator);
    try std.testing.expectEqual(Server.ProtocolResponseStatus.malformed, Server.classifyElicitationResponse(.{ .object = malformed }));
    try std.testing.expectEqual(Server.ProtocolResponseStatus.timeout, Server.classifyElicitationResponse(null));
}

test "client protocol request waits for matching elicitation response" {
    const allocator = std.testing.allocator;
    var server = Server.init(allocator, .{ .name = "protocol", .version = "1" });
    defer server.deinit();
    server.state = .ready;
    server.client_capabilities = .{ .elicitation = .{ .form = .{} } };

    const messages = [_][]const u8{
        \\{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"p","progress":1}}
        ,
        \\{"jsonrpc":"2.0","id":1,"result":{"action":"accept","content":{"confirm":true}}}
        ,
    };
    var transport = ScriptTransport{ .messages = &messages };
    defer transport.deinit(allocator);
    server.transport = transport.transport();

    var params = std.json.ObjectMap.empty;
    try params.put(allocator, "message", .{ .string = "Apply?" });
    defer params.deinit(allocator);
    const response = try server.requestClientProtocol(std.testing.io, allocator, .{
        .feature = .elicitation,
        .method = "elicitation/create",
        .params = .{ .object = params },
    });
    try std.testing.expect(response.supported);
    try std.testing.expect(response.used);
    try std.testing.expectEqual(app_ports.ProtocolResponseStatus.accepted, response.status);
    try std.testing.expect(response.result != null);
    if (response.result) |result| mcp_result.deinitOwnedValue(allocator, result);
    try std.testing.expectEqual(@as(usize, 0), server.pending_requests.count());

    const sent = try joinedSent(allocator, &transport);
    defer allocator.free(sent);
    try std.testing.expect(std.mem.indexOf(u8, sent, "elicitation/create") != null);
}

test "client protocol request buffers nested inbound requests while waiting for response" {
    const allocator = std.testing.allocator;
    var server = Server.init(allocator, .{ .name = "protocol", .version = "1" });
    defer server.deinit();
    server.state = .ready;
    server.client_capabilities = .{ .elicitation = .{ .form = .{} } };

    const messages = [_][]const u8{
        \\{"jsonrpc":"2.0","id":"nested","method":"ping"}
        ,
        \\{"jsonrpc":"2.0","id":1,"result":{"action":"accept","content":{"confirm":true}}}
        ,
    };
    var transport = ScriptTransport{ .messages = &messages };
    defer transport.deinit(allocator);
    server.transport = transport.transport();

    var params = std.json.ObjectMap.empty;
    try params.put(allocator, "message", .{ .string = "Apply?" });
    defer params.deinit(allocator);
    const response = try server.requestClientProtocol(std.testing.io, allocator, .{
        .feature = .elicitation,
        .method = "elicitation/create",
        .params = .{ .object = params },
    });
    try std.testing.expect(response.supported);
    try std.testing.expect(response.used);
    try std.testing.expectEqual(app_ports.ProtocolResponseStatus.accepted, response.status);
    if (response.result) |result| mcp_result.deinitOwnedValue(allocator, result);
    try std.testing.expectEqual(@as(usize, 0), server.pending_requests.count());

    const sent = try joinedSent(allocator, &transport);
    defer allocator.free(sent);
    try std.testing.expect(std.mem.indexOf(u8, sent, "elicitation/create") != null);
    // The nested inbound request must NOT be rejected while awaiting the reply:
    // no INVALID_REQUEST error response is sent for it.
    try std.testing.expect(std.mem.indexOf(u8, sent, "nested requests are not accepted") == null);
    try std.testing.expect(std.mem.indexOf(u8, sent, "\"id\":\"nested\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, sent, "\"result\":{}") == null);
    // Instead its raw frame is buffered for replay by the message loop.
    try std.testing.expectEqual(@as(usize, 1), server.deferred_requests.items.len);
    const buffered = server.deferred_requests.items[0];
    try std.testing.expect(std.mem.indexOf(u8, buffered, "\"id\":\"nested\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, buffered, "\"method\":\"ping\"") != null);
}

/// Transport that never closes and always returns a non-matching notification
/// frame, modelling a client that streams unrelated traffic without ever
/// replying to the server's protocol request. Without a deadline the wait loop
/// would live-lock; the deadline must terminate it (MEDIUM-2).
const StreamingNonMatchingTransport = struct {
    receives: usize = 0,
    frame: []const u8 =
        \\{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"p","progress":1}}
    ,

    fn transport(self: *StreamingNonMatchingTransport) mcp.transport.Transport {
        return .{
            .ptr = self,
            .vtable = &.{ .send = sendVtable, .receive = receiveVtable, .close = closeVtable },
        };
    }

    fn sendVtable(_: *anyopaque, _: std.Io, _: std.mem.Allocator, _: []const u8) mcp.transport.Transport.SendError!void {}

    fn receiveVtable(ptr: *anyopaque, _: std.Io, allocator: std.mem.Allocator) mcp.transport.Transport.ReceiveError!?[]const u8 {
        const self: *StreamingNonMatchingTransport = @ptrCast(@alignCast(ptr));
        self.receives += 1;
        // Return caller-owned memory: the wait loop frees each received frame.
        return allocator.dupe(u8, self.frame) catch return error.OutOfMemory;
    }

    fn closeVtable(_: *anyopaque) void {}
};

test "client protocol request terminates via timeout when the client never matches" {
    const allocator = std.testing.allocator;
    var server = Server.init(allocator, .{ .name = "protocol", .version = "1" });
    defer server.deinit();
    server.state = .ready;
    server.client_capabilities = .{ .elicitation = .{ .form = .{} } };

    var transport = StreamingNonMatchingTransport{};
    server.transport = transport.transport();

    var params = std.json.ObjectMap.empty;
    try params.put(allocator, "message", .{ .string = "Apply?" });
    defer params.deinit(allocator);

    // A short timeout bounds the wait; without the deadline this loop would spin
    // on the non-matching frames forever (the test would hang).
    const response = try server.requestClientProtocol(std.testing.io, allocator, .{
        .feature = .elicitation,
        .method = "elicitation/create",
        .params = .{ .object = params },
        .timeout_ms = 25,
    });
    try std.testing.expect(response.supported);
    try std.testing.expect(!response.used);
    try std.testing.expectEqual(app_ports.ProtocolResponseStatus.timeout, response.status);
    // The wait consumed at least one streamed non-matching frame before the
    // deadline fired, proving the deadline (not EndOfStream) terminated the loop.
    try std.testing.expect(transport.receives >= 1);
    try std.testing.expectEqual(@as(usize, 0), server.pending_requests.count());
}

test "client protocol request returns unsupported and transport timeout metadata" {
    const allocator = std.testing.allocator;
    var server = Server.init(allocator, .{ .name = "protocol", .version = "1" });
    defer server.deinit();
    server.state = .ready;

    var params = std.json.ObjectMap.empty;
    try params.put(allocator, "message", .{ .string = "Apply?" });
    defer params.deinit(allocator);
    const unsupported = try server.requestClientProtocol(std.testing.io, allocator, .{
        .feature = .elicitation,
        .method = "elicitation/create",
        .params = .{ .object = params },
    });
    try std.testing.expect(!unsupported.supported);
    try std.testing.expectEqual(app_ports.ProtocolResponseStatus.unsupported, unsupported.status);

    server.client_capabilities = .{ .elicitation = .{ .form = .{} } };
    const messages = [_][]const u8{};
    var transport = ScriptTransport{ .messages = &messages };
    defer transport.deinit(allocator);
    server.transport = transport.transport();
    const timeout = try server.requestClientProtocol(std.testing.io, allocator, .{
        .feature = .elicitation,
        .method = "elicitation/create",
        .params = .{ .object = params },
    });
    try std.testing.expect(timeout.supported);
    try std.testing.expect(!timeout.used);
    try std.testing.expectEqual(app_ports.ProtocolResponseStatus.timeout, timeout.status);
    try std.testing.expectEqual(@as(usize, 0), server.pending_requests.count());
}

test "a transport without a server-to-client channel reports elicitation unsupported" {
    const allocator = std.testing.allocator;
    var server = Server.init(allocator, .{ .name = "protocol", .version = "1" });
    defer server.deinit();
    server.state = .ready;
    server.client_capabilities = .{ .elicitation = .{ .form = .{} } };
    server.transport_name = "http";
    const messages = [_][]const u8{};
    var transport = ScriptTransport{ .messages = &messages };
    defer transport.deinit(allocator);
    server.transport = transport.transport();
    try std.testing.expect(!server.supportsElicitation());

    var params = std.json.ObjectMap.empty;
    try params.put(allocator, "message", .{ .string = "Apply?" });
    defer params.deinit(allocator);
    const response = try server.requestClientProtocol(std.testing.io, allocator, .{
        .feature = .elicitation,
        .method = "elicitation/create",
        .params = .{ .object = params },
    });
    try std.testing.expect(!response.supported);
    try std.testing.expect(!response.used);
    try std.testing.expectEqual(app_ports.ProtocolResponseStatus.unsupported, response.status);
    try std.testing.expect(std.mem.indexOf(u8, response.unavailable_reason, "no stream for server-to-client requests") != null);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const fallback = try server.tryElicitationCreate(std.testing.io, arena.allocator(), .{ .object = params });
    try std.testing.expectEqualStrings("protocol_helper_fallback", fallback.object.get("kind").?.string);
    try std.testing.expect(std.mem.indexOf(u8, fallback.object.get("resolution").?.string, "no stream for server-to-client requests") != null);

    // Nothing was written and nothing waits for a reply.
    try std.testing.expectEqual(@as(usize, 0), transport.sent.items.len);
    try std.testing.expectEqual(@as(usize, 0), server.pending_requests.count());
}

test "declared sampling and roots never trigger sampling/createMessage or roots/list" {
    const allocator = std.testing.allocator;
    var server = Server.init(allocator, .{ .name = "deprecated", .version = "1" });
    defer server.deinit();
    const messages = [_][]const u8{};
    var transport = ScriptTransport{ .messages = &messages };
    defer transport.deinit(allocator);
    server.transport = transport.transport();

    // The client declares both deprecated features in the handshake.
    try server.handleMessage(std.testing.io, allocator,
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{"sampling":{},"roots":{"listChanged":true}},"clientInfo":{"name":"c","version":"1"}}}
    );
    try server.handleMessage(std.testing.io, allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");
    try server.handleMessage(std.testing.io, allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/roots/list_changed\"}");
    try std.testing.expectEqual(server_mod.ServerState.ready, server.state);

    // Only the initialize response went out: no server-to-client request.
    try std.testing.expectEqual(@as(usize, 1), transport.sent.items.len);
    const sent = try joinedSent(allocator, &transport);
    defer allocator.free(sent);
    try std.testing.expect(std.mem.indexOf(u8, sent, "roots/list") == null);
    try std.testing.expect(std.mem.indexOf(u8, sent, "sampling/createMessage") == null);
    try std.testing.expectEqual(@as(usize, 0), server.pending_requests.count());
    // The declarations are not even recorded; elicitation is all zigars reads.
    try std.testing.expect(server.client_capabilities.?.sampling == null);
    try std.testing.expect(server.client_capabilities.?.roots == null);
}
