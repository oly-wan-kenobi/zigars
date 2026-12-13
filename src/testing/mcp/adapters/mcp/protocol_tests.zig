//! Pins the wire behavior zigars relies on from the vendored MCP protocol
//! module (`src/adapters/mcp/protocol/`, imported as `mcp`): JSON-RPC parsing
//! and classification, byte-exact response serialization, error factories and
//! codes, negotiated protocol versions, log level names, typed tool-argument
//! accessors, tool annotation defaults, prompt messages, and the transport
//! interface. A change here is a change to every MCP response zigars sends.

const std = @import("std");
const mcp = @import("mcp");

const jsonrpc = mcp.jsonrpc;

fn expectSerialized(expected: []const u8, message: jsonrpc.Message) !void {
    const bytes = try jsonrpc.serializeMessage(std.testing.allocator, message);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings(expected, bytes);
}

test "vendored module exposes the namespaces zigars imports" {
    inline for (.{ "jsonrpc", "protocol", "types", "tools", "resources", "prompts", "transport" }) |name| {
        try std.testing.expect(@hasDecl(mcp, name));
    }
}

test "parseMessage classifies requests, notifications, responses, and errors" {
    const allocator = std.testing.allocator;

    const request = try jsonrpc.parseMessage(allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\",\"params\":{\"cursor\":\"c\"}}");
    defer request.deinit();
    try std.testing.expect(request.message == .request);
    try std.testing.expectEqualStrings("tools/list", request.message.request.method);
    try std.testing.expectEqual(@as(i64, 1), request.message.request.id.integer);
    try std.testing.expectEqualStrings("c", request.message.request.params.?.object.get("cursor").?.string);

    const string_id = try jsonrpc.parseMessage(allocator, "{\"jsonrpc\":\"2.0\",\"id\":\"abc\",\"method\":\"ping\"}");
    defer string_id.deinit();
    try std.testing.expectEqualStrings("abc", string_id.message.request.id.string);
    try std.testing.expect(string_id.message.request.params == null);

    const notification = try jsonrpc.parseMessage(allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");
    defer notification.deinit();
    try std.testing.expect(notification.message == .notification);
    try std.testing.expectEqualStrings("notifications/initialized", notification.message.notification.method);

    const response = try jsonrpc.parseMessage(allocator, "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"roots\":[]}}");
    defer response.deinit();
    try std.testing.expect(response.message == .response);
    try std.testing.expectEqual(@as(i64, 7), response.message.response.id.integer);
    try std.testing.expect(response.message.response.result.? == .object);

    const error_response = try jsonrpc.parseMessage(allocator, "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-32601,\"message\":\"Method not found\",\"data\":1}}");
    defer error_response.deinit();
    try std.testing.expect(error_response.message == .error_response);
    try std.testing.expectEqual(@as(i64, 3), error_response.message.error_response.id.?.integer);
    try std.testing.expectEqual(jsonrpc.ErrorCode.METHOD_NOT_FOUND, error_response.message.error_response.@"error".code);
    try std.testing.expectEqualStrings("Method not found", error_response.message.error_response.@"error".message);
    try std.testing.expectEqual(@as(i64, 1), error_response.message.error_response.@"error".data.?.integer);

    const anonymous_error = try jsonrpc.parseMessage(allocator, "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32700,\"message\":\"Parse error\"}}");
    defer anonymous_error.deinit();
    try std.testing.expect(anonymous_error.message.error_response.id == null);
}

test "parseMessage rejects malformed frames with a specific error" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { frame: []const u8, err: jsonrpc.ParseError }{
        .{ .frame = "{not json", .err = error.InvalidJson },
        .{ .frame = "[1,2]", .err = error.InvalidMessage },
        .{ .frame = "{\"id\":1,\"method\":\"ping\"}", .err = error.MissingVersion },
        .{ .frame = "{\"jsonrpc\":\"1.0\",\"id\":1,\"method\":\"ping\"}", .err = error.InvalidVersion },
        .{ .frame = "{\"jsonrpc\":2,\"id\":1,\"method\":\"ping\"}", .err = error.InvalidVersion },
        .{ .frame = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":7}", .err = error.InvalidMessage },
        .{ .frame = "{\"jsonrpc\":\"2.0\",\"id\":1.5,\"method\":\"ping\"}", .err = error.InvalidMessage },
        .{ .frame = "{\"jsonrpc\":\"2.0\",\"id\":1}", .err = error.InvalidMessage },
        .{ .frame = "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":\"x\",\"message\":\"m\"}}", .err = error.InvalidMessage },
        .{ .frame = "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":\"boom\"}", .err = error.InvalidMessage },
    };
    for (cases) |case| {
        try std.testing.expectError(case.err, jsonrpc.parseMessage(allocator, case.frame));
    }
}

test "serializeMessage writes compact frames in a fixed member order" {
    var result_obj = std.json.ObjectMap.empty;
    defer result_obj.deinit(std.testing.allocator);
    try result_obj.put(std.testing.allocator, "ok", .{ .bool = true });
    try result_obj.put(std.testing.allocator, "count", .{ .integer = -2 });
    try result_obj.put(std.testing.allocator, "text", .{ .string = "a\"b\\c\nd\te\r" });
    try result_obj.put(std.testing.allocator, "none", .null);

    try expectSerialized(
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"ok\":true,\"count\":-2,\"text\":\"a\\\"b\\\\c\\nd\\te\\r\",\"none\":null}}",
        .{ .response = jsonrpc.createResponse(.{ .integer = 7 }, .{ .object = result_obj }) },
    );
    try expectSerialized(
        "{\"jsonrpc\":\"2.0\",\"id\":\"s-1\",\"result\":null}",
        .{ .response = jsonrpc.createResponse(.{ .string = "s-1" }, null) },
    );
    try expectSerialized(
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"}",
        .{ .notification = jsonrpc.createNotification("notifications/tools/list_changed", null) },
    );

    var params = std.json.Array.init(std.testing.allocator);
    defer params.deinit();
    try params.append(.{ .integer = 1 });
    try params.append(.{ .number_string = "2.50" });
    try expectSerialized(
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"roots/list\",\"params\":[1,2.50]}",
        .{ .request = jsonrpc.createRequest(.{ .integer = 4 }, "roots/list", .{ .array = params }) },
    );
}

/// Serializes `message`, checks the exact bytes, and checks they parse as JSON.
fn expectSerializedValidJson(expected: []const u8, message: jsonrpc.Message) !void {
    const bytes = try jsonrpc.serializeMessage(std.testing.allocator, message);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings(expected, bytes);
    try std.testing.expect(std.unicode.utf8ValidateSlice(bytes));
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
    parsed.deinit();
}

test "serializeMessage escapes quotes and control bytes in string request ids" {
    // An echoed id with a quote used to end the string early.
    try expectSerializedValidJson(
        "{\"jsonrpc\":\"2.0\",\"id\":\"a\\\"b\",\"result\":{}}",
        .{ .response = jsonrpc.createResponse(.{ .string = "a\"b" }, .{ .object = .empty }) },
    );
    try expectSerializedValidJson(
        "{\"jsonrpc\":\"2.0\",\"id\":\"x\\u0001\\\\y\",\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}",
        .{ .error_response = jsonrpc.createMethodNotFound(.{ .string = "x\x01\\y" }, "nope") },
    );

    const parsed = try jsonrpc.parseMessage(std.testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":\"q\\\"\\u001b\",\"method\":\"ping\"}");
    defer parsed.deinit();
    const bytes = try jsonrpc.serializeMessage(std.testing.allocator, .{
        .response = jsonrpc.createResponse(parsed.message.request.id, .{ .object = .empty }),
    });
    defer std.testing.allocator.free(bytes);
    const reparsed = try jsonrpc.parseMessage(std.testing.allocator, bytes);
    defer reparsed.deinit();
    try std.testing.expectEqualStrings("q\"\x1b", reparsed.message.response.id.string);
}

test "serializeMessage escapes control bytes in values, keys, methods, and error messages" {
    var result_obj = std.json.ObjectMap.empty;
    defer result_obj.deinit(std.testing.allocator);
    // A compiler message that echoes a source line can carry raw ESC bytes.
    try result_obj.put(std.testing.allocator, "stderr", .{ .string = "\x1b[31merror\x1b[0m \x01\x08\x0c\x1f\x7f" });
    try result_obj.put(std.testing.allocator, "k\"\x02", .{ .bool = true });
    try expectSerializedValidJson(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"stderr\":\"\\u001b[31merror\\u001b[0m \\u0001\\b\\f\\u001f\x7f\",\"k\\\"\\u0002\":true}}",
        .{ .response = jsonrpc.createResponse(.{ .integer = 1 }, .{ .object = result_obj }) },
    );
    try expectSerializedValidJson(
        "{\"jsonrpc\":\"2.0\",\"method\":\"a\\\"\\u0000b\"}",
        .{ .notification = jsonrpc.createNotification("a\"\x00b", null) },
    );
    try expectSerializedValidJson(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"m\\\\\\n\"}",
        .{ .request = jsonrpc.createRequest(.{ .integer = 2 }, "m\\\n", null) },
    );
    try expectSerializedValidJson(
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-32602,\"message\":\"bad \\\"arg\\\"\\u0003\"}}",
        .{ .error_response = jsonrpc.createInvalidParams(.{ .integer = 3 }, "bad \"arg\"\x03") },
    );
}

test "serializeMessage keeps valid UTF-8 and replaces invalid bytes with U+FFFD" {
    var result_obj = std.json.ObjectMap.empty;
    defer result_obj.deinit(std.testing.allocator);
    try result_obj.put(std.testing.allocator, "ok", .{ .string = "\u{e9}\u{2028}\u{1f600}" });
    // Lone continuation, truncated 3-byte, overlong NUL, surrogate half, Latin-1.
    try result_obj.put(std.testing.allocator, "bad", .{ .string = "a\x80b\xe2\x82c\xc0\x80\xed\xa0\x80\xff" });
    try expectSerializedValidJson(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ok\":\"\u{e9}\u{2028}\u{1f600}\",\"bad\":\"a\\ufffdb\\ufffd\\ufffdc\\ufffd\\ufffd\\ufffd\\ufffd\\ufffd\\ufffd\"}}",
        .{ .response = jsonrpc.createResponse(.{ .integer = 1 }, .{ .object = result_obj }) },
    );
}

test "serializeMessage writes every single byte string as valid JSON that round-trips" {
    var byte: usize = 0;
    while (byte < 256) : (byte += 1) {
        const text = [_]u8{ 'x', @intCast(byte), 'y' };
        const bytes = try jsonrpc.serializeMessage(std.testing.allocator, .{
            .response = jsonrpc.createResponse(.{ .string = &text }, .{ .string = &text }),
        });
        defer std.testing.allocator.free(bytes);
        try std.testing.expect(std.unicode.utf8ValidateSlice(bytes));
        const parsed = try jsonrpc.parseMessage(std.testing.allocator, bytes);
        defer parsed.deinit();
        const expected: []const u8 = if (byte < 0x80) &text else "x\u{fffd}y";
        try std.testing.expectEqualStrings(expected, parsed.message.response.id.string);
        try std.testing.expectEqualStrings(expected, parsed.message.response.result.?.string);
    }
}

test "serializeMessage writes non-finite floats as null and huge floats as numbers" {
    var params = std.json.Array.init(std.testing.allocator);
    defer params.deinit();
    try params.append(.{ .float = 0.5 });
    try params.append(.{ .float = std.math.nan(f64) });
    try params.append(.{ .float = std.math.inf(f64) });
    try params.append(.{ .float = -std.math.inf(f64) });
    try params.append(.{ .float = 1e300 });
    const bytes = try jsonrpc.serializeMessage(std.testing.allocator, .{
        .notification = jsonrpc.createNotification("notifications/progress", .{ .array = params }),
    });
    defer std.testing.allocator.free(bytes);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
    defer parsed.deinit();
    const items = parsed.value.object.get("params").?.array.items;
    try std.testing.expectEqual(@as(f64, 0.5), items[0].float);
    try std.testing.expect(items[1] == .null);
    try std.testing.expect(items[2] == .null);
    try std.testing.expect(items[3] == .null);
    try std.testing.expectEqual(@as(f64, 1e300), items[4].float);
}

test "error factories carry the JSON-RPC codes and messages zigars sends" {
    try std.testing.expectEqual(@as(i32, -32700), jsonrpc.ErrorCode.PARSE_ERROR);
    try std.testing.expectEqual(@as(i32, -32600), jsonrpc.ErrorCode.INVALID_REQUEST);
    try std.testing.expectEqual(@as(i32, -32601), jsonrpc.ErrorCode.METHOD_NOT_FOUND);
    try std.testing.expectEqual(@as(i32, -32602), jsonrpc.ErrorCode.INVALID_PARAMS);
    try std.testing.expectEqual(@as(i32, -32603), jsonrpc.ErrorCode.INTERNAL_ERROR);
    try std.testing.expectEqual(@as(i32, -32002), jsonrpc.ErrorCode.SERVER_NOT_INITIALIZED);

    try expectSerialized(
        "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"Parse error\"}}",
        .{ .error_response = jsonrpc.createParseError(null) },
    );
    try expectSerialized(
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}",
        .{ .error_response = jsonrpc.createMethodNotFound(.{ .integer = 7 }, "no/such/method") },
    );
    try expectSerialized(
        "{\"jsonrpc\":\"2.0\",\"id\":\"q\",\"error\":{\"code\":-32602,\"message\":\"Tool not found\"}}",
        .{ .error_response = jsonrpc.createInvalidParams(.{ .string = "q" }, "Tool not found") },
    );
    try expectSerialized(
        "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32603,\"message\":\"Internal error\",\"data\":\"detail\"}}",
        .{ .error_response = jsonrpc.createInternalError(.{ .integer = 9 }, .{ .string = "detail" }) },
    );
    try expectSerialized(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32002,\"message\":\"Server not initialized\"}}",
        .{ .error_response = jsonrpc.createErrorResponse(.{ .integer = 1 }, jsonrpc.ErrorCode.SERVER_NOT_INITIALIZED, "Server not initialized", null) },
    );
}

test "protocol versions and log level names match the negotiated wire values" {
    try std.testing.expectEqualStrings("2025-11-25", mcp.protocol.VERSION);
    const expected = [_][]const u8{ "2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05" };
    try std.testing.expectEqual(expected.len, mcp.protocol.SUPPORTED_VERSIONS.len);
    for (expected, mcp.protocol.SUPPORTED_VERSIONS) |want, got| try std.testing.expectEqualStrings(want, got);

    const names = [_][]const u8{ "debug", "info", "notice", "warning", "error", "critical", "alert", "emergency" };
    const levels = std.enums.values(mcp.protocol.LogLevel);
    try std.testing.expectEqual(names.len, levels.len);
    for (names, levels) |name, level| try std.testing.expectEqualStrings(name, level.toString());
    try std.testing.expectEqualStrings("user", mcp.types.Role.user.toString());
    try std.testing.expectEqualStrings("assistant", mcp.types.Role.assistant.toString());
}

test "tool argument accessors only return values of the requested JSON type" {
    const allocator = std.testing.allocator;
    var nested = std.json.ObjectMap.empty;
    defer nested.deinit(allocator);
    try nested.put(allocator, "k", .{ .string = "v" });

    var obj = std.json.ObjectMap.empty;
    defer obj.deinit(allocator);
    try obj.put(allocator, "path", .{ .string = "src/main.zig" });
    try obj.put(allocator, "limit", .{ .integer = 42 });
    try obj.put(allocator, "apply", .{ .bool = true });
    try obj.put(allocator, "options", .{ .object = nested });
    try obj.put(allocator, "ratio", .{ .float = 0.5 });
    const args: std.json.Value = .{ .object = obj };

    try std.testing.expectEqualStrings("src/main.zig", mcp.tools.getString(args, "path").?);
    try std.testing.expectEqual(@as(i64, 42), mcp.tools.getInteger(args, "limit").?);
    try std.testing.expect(mcp.tools.getBoolean(args, "apply").?);
    try std.testing.expectEqualStrings("v", mcp.tools.getObject(args, "options").?.get("k").?.string);

    try std.testing.expect(mcp.tools.getString(args, "limit") == null);
    try std.testing.expect(mcp.tools.getInteger(args, "ratio") == null);
    try std.testing.expect(mcp.tools.getInteger(args, "path") == null);
    try std.testing.expect(mcp.tools.getBoolean(args, "path") == null);
    try std.testing.expect(mcp.tools.getObject(args, "path") == null);
    try std.testing.expect(mcp.tools.getString(args, "missing") == null);
    try std.testing.expect(mcp.tools.getString(null, "path") == null);
    try std.testing.expect(mcp.tools.getString(.{ .string = "path" }, "path") == null);
}

test "tool annotation and result defaults match the MCP hint defaults" {
    const annotations: mcp.tools.ToolAnnotations = .{};
    try std.testing.expect(annotations.title == null);
    try std.testing.expect(!annotations.readOnlyHint);
    try std.testing.expect(annotations.destructiveHint);
    try std.testing.expect(!annotations.idempotentHint);
    try std.testing.expect(annotations.openWorldHint);

    const result: mcp.tools.ToolResult = .{ .content = &.{} };
    try std.testing.expect(!result.is_error);
    try std.testing.expect(result.structuredContent == null);

    const content: mcp.types.ContentBlock = .{ .text = .{ .text = "hi" } };
    try std.testing.expectEqualStrings("text", content.text.type);
    const link: mcp.types.ContentBlock = .{ .resource_link = .{ .name = "a", .uri = "zigars://artifacts/x" } };
    try std.testing.expectEqualStrings("resource_link", link.resource_link.type);
}

test "userMessage builds a user-role text prompt message" {
    const message = mcp.prompts.userMessage("Review src/main.zig");
    try std.testing.expectEqual(mcp.types.Role.user, message.role);
    try std.testing.expectEqualStrings("Review src/main.zig", message.content.text.text);
    try std.testing.expectEqualStrings("text", message.content.text.type);
}

test "Transport dispatches through the implementation vtable" {
    const Fake = struct {
        sent: usize = 0,
        closed: bool = false,

        fn transport(self: *@This()) mcp.transport.Transport {
            return .{ .ptr = self, .vtable = &.{ .send = send, .receive = receive, .close = close } };
        }

        fn send(ptr: *anyopaque, _: std.Io, _: std.mem.Allocator, message: []const u8) mcp.transport.Transport.SendError!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.sent += message.len;
        }

        fn receive(_: *anyopaque, _: std.Io, _: std.mem.Allocator) mcp.transport.Transport.ReceiveError!?[]const u8 {
            return error.EndOfStream;
        }

        fn close(ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.closed = true;
        }
    };

    var fake: Fake = .{};
    const t = fake.transport();
    try t.send(std.testing.io, std.testing.allocator, "abc");
    try std.testing.expectEqual(@as(usize, 3), fake.sent);
    try std.testing.expectError(error.EndOfStream, t.receive(std.testing.io, std.testing.allocator));
    t.close();
    try std.testing.expect(fake.closed);
}

test "closed stdio transport refuses to send or receive" {
    var stdio: mcp.transport.StdioTransport = .{};
    defer stdio.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 4 * 1024 * 1024), stdio.max_message_size);

    const t = stdio.transport();
    t.close();
    try std.testing.expect(stdio.is_closed);
    try std.testing.expectError(error.ConnectionClosed, t.send(std.testing.io, std.testing.allocator, "{}"));
    try std.testing.expectError(error.ConnectionClosed, t.receive(std.testing.io, std.testing.allocator));
}

/// Byte source for `StdioTransport.receiveFrom` over a fixed input.
const SliceBytes = struct {
    bytes: []const u8,
    index: usize = 0,

    pub fn next(self: *SliceBytes) mcp.transport.Transport.ReceiveError!?u8 {
        if (self.index >= self.bytes.len) return null;
        defer self.index += 1;
        return self.bytes[self.index];
    }
};

test "a stdio line over the limit is discarded whole, so its tail is never read as a frame (E3)" {
    const allocator = std.testing.allocator;
    var stdio: mcp.transport.StdioTransport = .{ .max_message_size = 16 };
    defer stdio.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 4 * 1024 * 1024), mcp.transport.max_stdio_line_len);

    // An over-long line whose tail is a complete message, a normal line, a
    // line of exactly the limit, a blank line, and an over-long last line
    // with no newline.
    var source: SliceBytes = .{ .bytes = @as([17]u8, @splat(' ')) ++ "{\"jsonrpc\":\"2.0\",\"id\":\"smuggled\",\"method\":\"ping\"}\n" ++
        "{\"ok\":1}\n" ++
        "0123456789abcdef\n" ++
        "\n" ++
        @as([40]u8, @splat('x')) };

    try std.testing.expectError(error.MessageTooLarge, stdio.receiveFrom(allocator, &source));
    const second = (try stdio.receiveFrom(allocator, &source)).?;
    defer allocator.free(second);
    try std.testing.expectEqualStrings("{\"ok\":1}", second);
    const third = (try stdio.receiveFrom(allocator, &source)).?;
    defer allocator.free(third);
    try std.testing.expectEqualStrings("0123456789abcdef", third);
    try std.testing.expect((try stdio.receiveFrom(allocator, &source)) == null);
    try std.testing.expectError(error.MessageTooLarge, stdio.receiveFrom(allocator, &source));
    try std.testing.expectError(error.EndOfStream, stdio.receiveFrom(allocator, &source));
}

test "an error code that does not fit 32 bits is an invalid message, not a cast (B2)" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":2147483648,\"message\":\"m\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-2147483649,\"message\":\"m\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":9223372036854775807,\"message\":\"m\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":99999999999999999999999,\"message\":\"m\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":1.5,\"message\":\"m\"}}",
    }) |frame| {
        errdefer std.debug.print("frame: {s}\n", .{frame});
        try std.testing.expectError(error.InvalidMessage, jsonrpc.parseMessage(allocator, frame));
    }

    const highest = try jsonrpc.parseMessage(allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":2147483647,\"message\":\"m\"}}");
    defer highest.deinit();
    try std.testing.expectEqual(@as(i32, std.math.maxInt(i32)), highest.message.error_response.@"error".code);
    const lowest = try jsonrpc.parseMessage(allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-2147483648,\"message\":\"m\"}}");
    defer lowest.deinit();
    try std.testing.expectEqual(@as(i32, std.math.minInt(i32)), lowest.message.error_response.@"error".code);
}

/// `{"jsonrpc":"2.0","id":1,"method":"ping","params":<levels nested arrays>}`.
fn pingWithNestedParams(allocator: std.mem.Allocator, levels: usize) ![]u8 {
    var frame: std.ArrayList(u8) = .empty;
    errdefer frame.deinit(allocator);
    try frame.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\",\"params\":");
    @memset(try frame.addManyAsSlice(allocator, levels), '[');
    @memset(try frame.addManyAsSlice(allocator, levels), ']');
    try frame.append(allocator, '}');
    return frame.toOwnedSlice(allocator);
}

test "inbound frames nested past max_inbound_depth are refused before a tree is built (B3)" {
    const allocator = std.testing.allocator;
    // The frame object is one level, so `max_inbound_depth - 1` arrays fit.
    const fits = try pingWithNestedParams(allocator, jsonrpc.max_inbound_depth - 1);
    defer allocator.free(fits);
    const parsed = try jsonrpc.parseMessage(allocator, fits);
    parsed.deinit();

    for ([_]usize{ jsonrpc.max_inbound_depth, 300, 2_000_000 }) |levels| {
        errdefer std.debug.print("levels: {d}\n", .{levels});
        const frame = try pingWithNestedParams(allocator, levels);
        defer allocator.free(frame);
        try std.testing.expectError(error.TooDeep, jsonrpc.parseMessage(allocator, frame));

        // The refusal still names the request, wherever its id sits.
        const rejection = jsonrpc.describeRejection(allocator, frame, error.TooDeep);
        defer rejection.deinit(allocator);
        try std.testing.expectEqual(jsonrpc.ErrorCode.INVALID_REQUEST, rejection.code);
        try std.testing.expectEqual(@as(i64, 1), rejection.id.?.integer);
        try std.testing.expect(std.mem.indexOf(u8, rejection.message, "nested deeper than 64 levels") != null);
    }

    const id_last = "{\"jsonrpc\":\"2.0\",\"method\":\"ping\",\"params\":" ++ @as([100]u8, @splat('[')) ++ @as([100]u8, @splat(']')) ++ ",\"id\":\"late\"}";
    try std.testing.expectError(error.TooDeep, jsonrpc.parseMessage(allocator, id_last));
    const late = jsonrpc.describeRejection(allocator, id_last, error.TooDeep);
    defer late.deinit(allocator);
    try std.testing.expectEqualStrings("late", late.id.?.string);

    // Frames the server wrote itself are classified without the inbound limit.
    const own = try pingWithNestedParams(allocator, 200);
    defer allocator.free(own);
    const trusted = try jsonrpc.parseTrustedMessage(allocator, own);
    trusted.deinit();
}

test "describeRejection keeps -32700 for bytes that are not JSON and echoes a usable id (E4)" {
    const allocator = std.testing.allocator;
    const Case = struct {
        frame: []const u8,
        code: i32,
        id: ?mcp.types.RequestId = null,
        message: []const u8,
    };
    const cases = [_]Case{
        .{ .frame = "{not json", .code = jsonrpc.ErrorCode.PARSE_ERROR, .message = "Parse error" },
        .{ .frame = "", .code = jsonrpc.ErrorCode.PARSE_ERROR, .message = "Parse error" },
        .{ .frame = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"} trailing", .code = jsonrpc.ErrorCode.PARSE_ERROR, .message = "Parse error" },
        .{ .frame = "[{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"ping\"}]", .code = jsonrpc.ErrorCode.INVALID_REQUEST, .message = "batches are not supported" },
        .{ .frame = "42", .code = jsonrpc.ErrorCode.INVALID_REQUEST, .message = "must be a JSON object" },
        .{ .frame = "{\"id\":2,\"method\":\"ping\"}", .code = jsonrpc.ErrorCode.INVALID_REQUEST, .id = .{ .integer = 2 }, .message = "the jsonrpc member is missing" },
        .{ .frame = "{\"jsonrpc\":\"1.0\",\"id\":\"abc\",\"method\":\"ping\"}", .code = jsonrpc.ErrorCode.INVALID_REQUEST, .id = .{ .string = "abc" }, .message = "the jsonrpc member must be \"2.0\"" },
        .{ .frame = "{\"jsonrpc\":\"2.0\",\"id\":\"a\\\"b\\u0041\",\"method\":7}", .code = jsonrpc.ErrorCode.INVALID_REQUEST, .id = .{ .string = "a\"bA" }, .message = "not a JSON-RPC 2.0 request" },
        .{ .frame = "{\"jsonrpc\":\"2.0\",\"id\":1.5,\"method\":\"ping\"}", .code = jsonrpc.ErrorCode.INVALID_REQUEST, .message = "not a JSON-RPC 2.0 request" },
        .{ .frame = "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":7}", .code = jsonrpc.ErrorCode.INVALID_REQUEST, .message = "not a JSON-RPC 2.0 request" },
        .{ .frame = "{\"jsonrpc\":\"2.0\",\"id\":7}", .code = jsonrpc.ErrorCode.INVALID_REQUEST, .id = .{ .integer = 7 }, .message = "not a JSON-RPC 2.0 request" },
        // A method with an error or result member: refused, and answered.
        .{ .frame = "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"ping\",\"error\":{\"code\":1,\"message\":\"m\"}}", .code = jsonrpc.ErrorCode.INVALID_REQUEST, .id = .{ .integer = 7 }, .message = "not a JSON-RPC 2.0 request" },
        .{ .frame = "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"ping\",\"result\":{}}", .code = jsonrpc.ErrorCode.INVALID_REQUEST, .id = .{ .integer = 8 }, .message = "not a JSON-RPC 2.0 request" },
        // A malformed response names one of the server's requests: no echo.
        .{ .frame = "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":\"boom\"}", .code = jsonrpc.ErrorCode.INVALID_REQUEST, .message = "not a JSON-RPC 2.0 request" },
        // A repeated member name is JSON, so not a parse error; the id is
        // echoed unless it is the member that was repeated.
        .{ .frame = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"ping\",\"params\":{\"a\":1,\"a\":2}}", .code = jsonrpc.ErrorCode.INVALID_REQUEST, .id = .{ .integer = 3 }, .message = "not a JSON-RPC 2.0 request" },
        .{ .frame = "{\"jsonrpc\":\"2.0\",\"id\":1,\"id\":\"second\",\"method\":\"ping\"}", .code = jsonrpc.ErrorCode.INVALID_REQUEST, .message = "not a JSON-RPC 2.0 request" },
        .{ .frame = "{\"jsonrpc\":\"2.0\",\"id\":\"first\",\"id\":[1],\"method\":\"ping\"}", .code = jsonrpc.ErrorCode.INVALID_REQUEST, .message = "not a JSON-RPC 2.0 request" },
    };
    for (cases) |case| {
        errdefer std.debug.print("frame: {s}\n", .{case.frame});
        const refusal = if (jsonrpc.parseMessage(allocator, case.frame)) |parsed| {
            parsed.deinit();
            return error.TestUnexpectedResult;
        } else |parse_error| parse_error;
        const rejection = jsonrpc.describeRejection(allocator, case.frame, refusal);
        defer rejection.deinit(allocator);
        try std.testing.expectEqual(case.code, rejection.code);
        try std.testing.expect(std.mem.indexOf(u8, rejection.message, case.message) != null);
        if (case.id) |wanted| {
            switch (wanted) {
                .integer => |integer| try std.testing.expectEqual(integer, rejection.id.?.integer),
                .string => |string| try std.testing.expectEqualStrings(string, rejection.id.?.string),
            }
        } else {
            try std.testing.expect(rejection.id == null);
        }
        // The reply is itself a valid frame.
        const bytes = try jsonrpc.serializeMessage(allocator, .{ .error_response = rejection.response() });
        defer allocator.free(bytes);
        const reply = try jsonrpc.parseTrustedMessage(allocator, bytes);
        defer reply.deinit();
        try std.testing.expectEqual(case.code, reply.message.error_response.@"error".code);
    }

    const out_of_memory = jsonrpc.describeRejection(allocator, "{}", error.OutOfMemory);
    defer out_of_memory.deinit(allocator);
    try std.testing.expectEqual(jsonrpc.ErrorCode.INTERNAL_ERROR, out_of_memory.code);

    // An error whose id is null, the form of these replies, is an error
    // response like one with no id member, not a frame to refuse in turn.
    const null_id = try jsonrpc.parseMessage(allocator, "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"Parse error\"}}");
    defer null_id.deinit();
    try std.testing.expect(null_id.message.error_response.id == null);
}

test "describeRejection echoes a numeric id exactly when parseMessage would accept it (-0 is not id 0)" {
    const allocator = std.testing.allocator;
    const spellings = [_][]const u8{
        "0",                   "-0",                   "1",   "-1",  "9223372036854775807", "-9223372036854775808",
        "9223372036854775808", "-9223372036854775809", "1.0", "1e3", "-0.0",                "0E0",
        "-0e0",
    };
    for (spellings) |spelling| {
        errdefer std.debug.print("id: {s}\n", .{spelling});
        const valid_frame = try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"method\":\"ping\"}}", .{spelling});
        defer allocator.free(valid_frame);
        const accepted: ?i64 = if (jsonrpc.parseMessage(allocator, valid_frame)) |parsed| blk: {
            defer parsed.deinit();
            break :blk parsed.message.request.id.integer;
        } else |_| null;

        const invalid_frame = try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"method\":7}}", .{spelling});
        defer allocator.free(invalid_frame);
        const refusal = if (jsonrpc.parseMessage(allocator, invalid_frame)) |parsed| {
            parsed.deinit();
            return error.TestUnexpectedResult;
        } else |parse_error| parse_error;
        const rejection = jsonrpc.describeRejection(allocator, invalid_frame, refusal);
        defer rejection.deinit(allocator);
        if (accepted) |id| {
            try std.testing.expectEqual(id, rejection.id.?.integer);
        } else {
            try std.testing.expect(rejection.id == null);
        }
    }
}

test "serializeMessage cuts values nested past max_outbound_depth instead of recursing without bound (B14)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var value: std.json.Value = .{ .string = "innermost" };
    for (0..500_000) |_| {
        var array = std.json.Array.init(allocator);
        try array.append(value);
        value = .{ .array = array };
    }
    const bytes = try jsonrpc.serializeMessage(allocator, .{ .response = jsonrpc.createResponse(.{ .integer = 1 }, value) });
    try std.testing.expect(std.mem.indexOf(u8, bytes, jsonrpc.depth_placeholder) != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "innermost") == null);
    try std.testing.expect(bytes.len < 4096);
    // Still one well-formed frame.
    const reparsed = try jsonrpc.parseTrustedMessage(allocator, bytes);
    try std.testing.expectEqual(@as(i64, 1), reparsed.message.response.id.integer);

    // A value at the limit is written whole.
    var kept: std.json.Value = .{ .string = "innermost" };
    for (0..jsonrpc.max_outbound_depth) |_| {
        var array = std.json.Array.init(allocator);
        try array.append(kept);
        kept = .{ .array = array };
    }
    const kept_bytes = try jsonrpc.serializeMessage(allocator, .{ .response = jsonrpc.createResponse(.{ .integer = 2 }, kept) });
    try std.testing.expect(std.mem.indexOf(u8, kept_bytes, "innermost") != null);
    try std.testing.expect(std.mem.indexOf(u8, kept_bytes, jsonrpc.depth_placeholder) == null);
}
