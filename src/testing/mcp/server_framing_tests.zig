//! Integration tests for what the server answers when a frame or a call
//! cannot be served as sent, split out of server_tests.zig: frames that are
//! not JSON or not JSON-RPC 2.0, `tools/call` arguments that are not an
//! object or that the handler refuses, and a stdio line dropped for its
//! length. Also pins that the audit record of each reply carries the id of
//! the request it answers.
//! Key invariants pinned here: every refused frame gets exactly one reply and
//! the loop keeps serving; `-32700` is used only for bytes that are not JSON;
//! a recoverable request id is echoed; and no handler runs on refused input.

const std = @import("std");
const mcp = @import("mcp");
const server_mod = @import("../../adapters/mcp/server.zig");
const app_ports = @import("../../app/ports.zig");
const Server = server_mod.Server;

const fixture_tool_content = [_]mcp.types.ContentBlock{
    .{ .text = .{ .text = "tool text" } },
};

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
        return allocator.dupe(u8, message) catch return error.OutOfMemory;
    }

    fn closeVtable(_: *anyopaque) void {}
};

/// The sent frame whose `id` equals `id`, parsed with `allocator` (an arena);
/// null when no frame carries that id.
fn sentFrameWithId(allocator: std.mem.Allocator, transport: *ScriptTransport, id: mcp.types.RequestId) !?std.json.ObjectMap {
    for (transport.sent.items) |message| {
        const frame = (try std.json.parseFromSliceLeaky(std.json.Value, allocator, message, .{})).object;
        const frame_id = frame.get("id") orelse continue;
        const matches = switch (id) {
            .integer => |wanted| frame_id == .integer and frame_id.integer == wanted,
            .string => |wanted| frame_id == .string and std.mem.eql(u8, frame_id.string, wanted),
        };
        if (matches) return frame;
    }
    return null;
}

fn countSentContaining(transport: *ScriptTransport, needle: []const u8) usize {
    var count: usize = 0;
    for (transport.sent.items) |message| {
        if (std.mem.indexOf(u8, message, needle) != null) count += 1;
    }
    return count;
}

test "frames that are JSON but not JSON-RPC get -32600 with their id; only non-JSON gets -32700 (E4)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var server: Server = .init(allocator, .{ .name = "framing-server", .version = "1.0.0" });
    defer server.deinit();

    const nested_levels = mcp.jsonrpc.max_inbound_depth + 6;
    const too_deep = @as([nested_levels]u8, @splat('[')) ++ @as([nested_levels]u8, @splat(']'));
    const messages = [_][]const u8{
        "{ bad json",
        "{\"id\":2,\"method\":\"ping\"}",
        "{\"jsonrpc\":\"1.0\",\"id\":\"three\",\"method\":\"ping\"}",
        "[{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"ping\"}]",
        // Used to be read as a response and dropped without any reply.
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"ping\",\"error\":{\"code\":1,\"message\":\"m\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"ping\",\"params\":" ++ too_deep ++ "}",
        "{\"jsonrpc\":\"2.0\",\"id\":7.5,\"method\":\"ping\"}",
        // A malformed response (B2: an error code past 32 bits) names one of
        // the server's own requests, so its id is not echoed.
        "{\"jsonrpc\":\"2.0\",\"id\":8,\"error\":{\"code\":99999999999,\"message\":\"m\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"ping\"}",
    };
    var transport: ScriptTransport = .{ .messages = messages[0..] };
    defer transport.deinit(allocator);
    try server.runWithTransport(std.testing.io, allocator, transport.transport());

    // One reply per frame, and the loop kept serving to the last one.
    try std.testing.expectEqual(messages.len, transport.sent.items.len);
    try std.testing.expectEqual(@as(usize, 1), countSentContaining(&transport, "\"code\":-32700"));
    try std.testing.expectEqual(@as(usize, 1), countSentContaining(&transport, "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"Parse error\"}}"));
    try std.testing.expectEqual(@as(usize, 7), countSentContaining(&transport, "\"code\":-32600"));

    const Expected = struct { id: mcp.types.RequestId, message: []const u8 };
    for ([_]Expected{
        .{ .id = .{ .integer = 2 }, .message = "the jsonrpc member is missing" },
        .{ .id = .{ .string = "three" }, .message = "the jsonrpc member must be \"2.0\"" },
        .{ .id = .{ .integer = 5 }, .message = "not a JSON-RPC 2.0 request, notification, or response" },
        .{ .id = .{ .integer = 6 }, .message = "JSON nested deeper than" },
    }) |expected| {
        const frame = (try sentFrameWithId(allocator, &transport, expected.id)) orelse return error.TestExpectedEqual;
        const err = frame.get("error").?.object;
        try std.testing.expectEqual(@as(i64, mcp.jsonrpc.ErrorCode.INVALID_REQUEST), err.get("code").?.integer);
        try std.testing.expect(std.mem.indexOf(u8, err.get("message").?.string, expected.message) != null);
    }
    // No id to recover from a batch, a fractional id, or a malformed response.
    try std.testing.expectEqual(@as(usize, 1), countSentContaining(&transport, "batches are not supported"));
    try std.testing.expect((try sentFrameWithId(allocator, &transport, .{ .integer = 4 })) == null);
    try std.testing.expect((try sentFrameWithId(allocator, &transport, .{ .integer = 8 })) == null);
    try std.testing.expectEqual(@as(usize, 3), countSentContaining(&transport, "\"id\":null,\"error\":{\"code\":-32600"));

    const last = (try sentFrameWithId(allocator, &transport, .{ .integer = 9 })) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(i64, mcp.jsonrpc.ErrorCode.SERVER_NOT_INITIALIZED), last.get("error").?.object.get("code").?.integer);
}

fn countingToolHandler(user_data: ?*anyopaque, _: *Server, _: std.Io, _: std.mem.Allocator, _: ?std.json.Value) !mcp.tools.ToolResult {
    const calls: *std.atomic.Value(usize) = @ptrCast(@alignCast(user_data.?));
    _ = calls.fetchAdd(1, .monotonic);
    return .{ .content = fixture_tool_content[0..1] };
}

fn rejectingToolHandler(_: ?*anyopaque, _: *Server, _: std.Io, _: std.mem.Allocator, _: ?std.json.Value) !mcp.tools.ToolResult {
    return error.InvalidArguments;
}

test "tools/call refuses arguments that are not an object and reports handler-rejected input as an argument error (E5, F11)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var server: Server = .init(allocator, .{ .name = "arguments-server", .version = "1.0.0" });
    defer server.deinit();
    var calls: std.atomic.Value(usize) = .init(0);
    try server.addTool(.{ .name = "counting_tool", .description = "Counts its calls", .handler = countingToolHandler, .user_data = &calls });
    try server.addTool(.{ .name = "rejecting_tool", .description = "Refuses its input", .handler = rejectingToolHandler });

    const messages = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"clientInfo\":{\"name\":\"tester\",\"version\":\"1\"}}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"tools/call\",\"params\":{\"name\":\"counting_tool\",\"arguments\":[1,2]}}",
        "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"tools/call\",\"params\":{\"name\":\"counting_tool\",\"arguments\":\"str\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"tools/call\",\"params\":{\"name\":\"counting_tool\",\"arguments\":5}}",
        "{\"jsonrpc\":\"2.0\",\"id\":13,\"method\":\"tools/call\",\"params\":{\"name\":\"counting_tool\",\"arguments\":true}}",
        "{\"jsonrpc\":\"2.0\",\"id\":14,\"method\":\"tools/call\",\"params\":{\"name\":\"counting_tool\",\"arguments\":null}}",
        "{\"jsonrpc\":\"2.0\",\"id\":15,\"method\":\"tools/call\",\"params\":{\"name\":\"counting_tool\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":16,\"method\":\"tools/call\",\"params\":{\"name\":\"counting_tool\",\"arguments\":{}}}",
        "{\"jsonrpc\":\"2.0\",\"id\":17,\"method\":\"tools/call\",\"params\":{\"name\":\"rejecting_tool\",\"arguments\":{}}}",
    };
    var transport: ScriptTransport = .{ .messages = messages[0..] };
    defer transport.deinit(allocator);
    try server.runWithTransport(std.testing.io, allocator, transport.transport());

    // An array, a string, a number, and a boolean never reach the handler.
    const Refused = struct { id: i64, actual: []const u8 };
    for ([_]Refused{
        .{ .id = 10, .actual = "array" },
        .{ .id = 11, .actual = "string" },
        .{ .id = 12, .actual = "number" },
        .{ .id = 13, .actual = "boolean" },
    }) |refused| {
        errdefer std.debug.print("request id {d}\n", .{refused.id});
        const frame = (try sentFrameWithId(allocator, &transport, .{ .integer = refused.id })) orelse return error.TestExpectedEqual;
        const result = frame.get("result").?.object;
        try std.testing.expect(result.get("isError").?.bool);
        const structured = result.get("structuredContent").?.object;
        try std.testing.expectEqualStrings("argument_error", structured.get("kind").?.string);
        try std.testing.expectEqualStrings("invalid_arguments", structured.get("code").?.string);
        try std.testing.expectEqualStrings("counting_tool", structured.get("tool").?.string);
        try std.testing.expectEqualStrings("object", structured.get("expected").?.string);
        try std.testing.expectEqualStrings(refused.actual, structured.get("actual").?.string);
        try std.testing.expect(result.get("_meta").?.object.get("dev.zigars/correlation") != null);
    }

    // `null` and a missing member both mean "no arguments", as an empty object does.
    for ([_]i64{ 14, 15, 16 }) |id| {
        const frame = (try sentFrameWithId(allocator, &transport, .{ .integer = id })) orelse return error.TestExpectedEqual;
        const result = frame.get("result").?.object;
        try std.testing.expect(!result.get("isError").?.bool);
        try std.testing.expectEqualStrings("tool text", result.get("content").?.array.items[0].object.get("text").?.string);
    }
    try std.testing.expectEqual(@as(usize, 3), calls.load(.monotonic));

    // A handler that returns InvalidArguments is the caller's to fix: the
    // result is an argument error whose text is the JSON of its
    // structuredContent, not the server-fault fallback.
    const rejected = (try sentFrameWithId(allocator, &transport, .{ .integer = 17 })) orelse return error.TestExpectedEqual;
    const rejected_result = rejected.get("result").?.object;
    try std.testing.expect(rejected_result.get("isError").?.bool);
    const rejected_structured = rejected_result.get("structuredContent").?.object;
    try std.testing.expectEqualStrings("argument_error", rejected_structured.get("kind").?.string);
    try std.testing.expectEqualStrings("invalid_arguments", rejected_structured.get("code").?.string);
    try std.testing.expectEqualStrings("argument", rejected_structured.get("category").?.string);
    const rejected_text = rejected_result.get("content").?.array.items[0].object.get("text").?.string;
    const text_value = try std.json.parseFromSliceLeaky(std.json.Value, allocator, rejected_text, .{});
    try std.testing.expectEqualStrings("invalid_arguments", text_value.object.get("code").?.string);
    try std.testing.expectEqual(@as(usize, 0), countSentContaining(&transport, "unexpected_tool_handler_error"));
}

/// Audit sink that copies each record's direction, event, and request id at
/// the moment of the append.
const RecordingAuditSink = struct {
    allocator: std.mem.Allocator,
    lines: std.ArrayList([]const u8) = .empty,

    fn sink(self: *RecordingAuditSink) app_ports.AuditSink {
        return .{ .ptr = self, .vtable = &.{ .append = append } };
    }

    fn append(ptr: *anyopaque, _: std.mem.Allocator, event: app_ports.AuditEvent) app_ports.AuditSink.AuditError!void {
        const self: *RecordingAuditSink = @ptrCast(@alignCast(ptr));
        const line = std.fmt.allocPrint(self.allocator, "{s} {s} {s} {s}", .{
            event.direction,
            event.event,
            event.mcp_request_id_type,
            event.mcp_request_id_value orelse "-",
        }) catch return error.OutOfMemory;
        self.lines.append(self.allocator, line) catch return error.OutOfMemory;
    }

    fn has(self: *const RecordingAuditSink, wanted: []const u8) bool {
        for (self.lines.items) |line| {
            if (std.mem.eql(u8, line, wanted)) return true;
        }
        return false;
    }
};

test "outbound audit records carry the id of the request they answer (G1)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var server: Server = .init(allocator, .{ .name = "audit-server", .version = "1.0.0" });
    defer server.deinit();
    var recorder: RecordingAuditSink = .{ .allocator = allocator };
    server.setAuditSink(recorder.sink());

    const messages = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1234567890123,\"method\":\"ping\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":77001,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"clientInfo\":{\"name\":\"tester\",\"version\":\"1\"}}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":-4242424242,\"method\":\"ping\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":\"text-id\",\"method\":\"ping\"}",
        "{\"id\":31337,\"method\":\"ping\"}",
    };
    var transport: ScriptTransport = .{ .messages = messages[0..] };
    defer transport.deinit(allocator);
    try server.runWithTransport(std.testing.io, allocator, transport.transport());

    // Integer ids are rendered into text the record only borrows; that text
    // used to live in a frame that had already returned.
    try std.testing.expect(recorder.has("outbound response integer 1234567890123"));
    try std.testing.expect(recorder.has("outbound response integer 77001"));
    try std.testing.expect(recorder.has("outbound response integer -4242424242"));
    try std.testing.expect(recorder.has("outbound response string text-id"));
    // The refused frame is recorded on the way in and on the way out (E4).
    try std.testing.expect(recorder.has("inbound invalid_request integer 31337"));
    try std.testing.expect(recorder.has("outbound response integer 31337"));
    for (recorder.lines.items) |line| {
        errdefer std.debug.print("audit record: {s}\n", .{line});
        const id_text = line[std.mem.lastIndexOfScalar(u8, line, ' ').? + 1 ..];
        if (std.mem.indexOf(u8, line, " integer ") == null) continue;
        _ = try std.fmt.parseInt(i64, id_text, 10);
    }
}

/// Transport whose first receive reports an over-long line (already
/// discarded, as the stdio transport does) and then ends the stream.
const DroppedLineTransport = struct {
    calls: usize = 0,
    sent: std.ArrayList([]const u8) = .empty,

    fn transport(self: *DroppedLineTransport) mcp.transport.Transport {
        return .{ .ptr = self, .vtable = &.{ .send = send, .receive = receive, .close = close } };
    }

    fn send(ptr: *anyopaque, _: std.Io, allocator: std.mem.Allocator, message: []const u8) mcp.transport.Transport.SendError!void {
        const self: *DroppedLineTransport = @ptrCast(@alignCast(ptr));
        const owned = allocator.dupe(u8, message) catch return error.OutOfMemory;
        self.sent.append(allocator, owned) catch return error.OutOfMemory;
    }

    fn receive(ptr: *anyopaque, _: std.Io, allocator: std.mem.Allocator) mcp.transport.Transport.ReceiveError!?[]const u8 {
        const self: *DroppedLineTransport = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        if (self.calls == 1) return error.MessageTooLarge;
        if (self.calls > 2) return error.EndOfStream;
        return allocator.dupe(u8, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}") catch return error.OutOfMemory;
    }

    fn close(_: *anyopaque) void {}
};

test "a dropped over-long line is answered with an Invalid Request error and the loop keeps serving (E3)" {
    for ([_]bool{ false, true }) |serial| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        var server: Server = .init(allocator, .{ .name = "long-line-server", .version = "1.0.0" });
        defer server.deinit();
        server.dispatch.serial = serial;
        var transport: DroppedLineTransport = .{};
        try server.runWithTransport(std.testing.io, allocator, transport.transport());

        try std.testing.expectEqual(@as(usize, 3), transport.calls);
        try std.testing.expectEqual(@as(usize, 2), transport.sent.items.len);
        var dropped_replies: usize = 0;
        var later_replies: usize = 0;
        for (transport.sent.items) |message| {
            const frame = (try std.json.parseFromSliceLeaky(std.json.Value, allocator, message, .{})).object;
            const err = frame.get("error").?.object;
            if (frame.get("id").? == .null) {
                dropped_replies += 1;
                try std.testing.expectEqual(@as(i64, mcp.jsonrpc.ErrorCode.INVALID_REQUEST), err.get("code").?.integer);
                try std.testing.expect(std.mem.indexOf(u8, err.get("message").?.string, "longer than 4194304 bytes") != null);
            } else {
                later_replies += 1;
                try std.testing.expectEqual(@as(i64, 2), frame.get("id").?.integer);
            }
        }
        try std.testing.expectEqual(@as(usize, 1), dropped_replies);
        try std.testing.expectEqual(@as(usize, 1), later_replies);
    }
}
