//! MCP 2026-07-28 Streamable HTTP rules (http_modern.zig): which bodies are
//! served without a session, the `MCP-Protocol-Version`/`Mcp-Method`/
//! `Mcp-Name` checks and their order, the Base64 `Mcp-Name` form, the status
//! of each dispatched outcome, and the JSON-RPC rejection body.
const std = @import("std");
const http_modern = @import("../../../../../adapters/mcp/server/http_modern.zig");
const http_policy = @import("../../../../../adapters/mcp/server/http_policy.zig");

const modern_meta = "\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{}}";

/// Header set for one case; null leaves a header out.
const HeaderSpec = struct {
    version: ?[]const u8 = "2026-07-28",
    method: ?[]const u8 = null,
    name: ?[]const u8 = null,
};

fn headersFor(spec: HeaderSpec) http_policy.RequestHeaders {
    var headers: http_policy.RequestHeaders = .{};
    if (spec.version) |value| headers.protocol_version.set(value);
    if (spec.method) |value| headers.mcp_method.set(value);
    if (spec.name) |value| headers.mcp_name.set(value);
    return headers;
}

fn decideJson(method: []const u8, params_json: ?[]const u8, is_request: bool, headers: *const http_policy.RequestHeaders) !http_modern.Decision {
    const parsed: ?std.json.Parsed(std.json.Value) = if (params_json) |text| try std.json.parseFromSlice(std.json.Value, std.testing.allocator, text, .{}) else null;
    defer if (parsed) |value| value.deinit();
    return http_modern.decide(.{ .method = method, .params = if (parsed) |value| value.value else null, .is_request = is_request }, headers);
}

fn expectServe(decision: http_modern.Decision, status: std.http.Status) !void {
    switch (decision) {
        .serve => |actual| try std.testing.expectEqual(status, actual),
        else => {
            std.debug.print("expected serve {s}, got {any}\n", .{ @tagName(status), decision });
            return error.TestUnexpectedResult;
        },
    }
}

fn expectReject(decision: http_modern.Decision, code: i32) !void {
    switch (decision) {
        .reject => |rejection| try std.testing.expectEqual(code, rejection.code),
        else => {
            std.debug.print("expected reject {d}, got {any}\n", .{ code, decision });
            return error.TestUnexpectedResult;
        },
    }
}

test "2025-era bodies keep the session rules" {
    const none = headersFor(.{ .version = null });
    try std.testing.expect(try decideJson("tools/list", null, true, &none) == .handshake);
    try std.testing.expect(try decideJson("ping", "{}", true, &none) == .handshake);
    const legacy = headersFor(.{ .version = "2025-11-25" });
    try std.testing.expect(try decideJson("tools/list", "{}", true, &legacy) == .handshake);
    // initialize always opens a session, whatever it carries.
    const modern = headersFor(.{ .method = "initialize" });
    try std.testing.expect(try decideJson("initialize", "{" ++ modern_meta ++ "}", true, &modern) == .handshake);
    // A client response is never a 2026-07-28 request.
}

test "a 2026-07-28 header without the _meta envelope is invalid params" {
    const headers = headersFor(.{ .method = "tools/list" });
    try expectReject(try decideJson("tools/list", "{}", true, &headers), -32602);
    try expectReject(try decideJson("tools/list", null, true, &headers), -32602);
}

test "standard headers are required and must match the body" {
    const body = "{" ++ modern_meta ++ "}";
    const no_headers = headersFor(.{ .version = null });
    try expectReject(try decideJson("tools/list", body, true, &no_headers), -32020);
    const no_method = headersFor(.{});
    try expectReject(try decideJson("tools/list", body, true, &no_method), -32020);
    const wrong_method = headersFor(.{ .method = "prompts/list" });
    try expectReject(try decideJson("tools/list", body, true, &wrong_method), -32020);
    const bad_chars = headersFor(.{ .method = "tools/list\x01" });
    try expectReject(try decideJson("tools/list", body, true, &bad_chars), -32020);
    const wrong_version = headersFor(.{ .version = "2025-11-25", .method = "tools/list" });
    try expectReject(try decideJson("tools/list", body, true, &wrong_version), -32020);
    var repeated = headersFor(.{ .method = "tools/list" });
    repeated.mcp_method.set("tools/list");
    try expectReject(try decideJson("tools/list", body, true, &repeated), -32020);
    // Header names are matched case-insensitively by collection; values are exact.
    const upper_method = headersFor(.{ .method = "TOOLS/LIST" });
    try expectReject(try decideJson("tools/list", body, true, &upper_method), -32020);

    const ok = headersFor(.{ .method = "tools/list" });
    try expectServe(try decideJson("tools/list", body, true, &ok), .ok);
}

test "Mcp-Name mirrors params.name or params.uri, plain or Base64" {
    const call = "{\"name\":\"zig_check\"," ++ modern_meta ++ "}";
    const missing = headersFor(.{ .method = "tools/call" });
    try expectReject(try decideJson("tools/call", call, true, &missing), -32020);
    const plain = headersFor(.{ .method = "tools/call", .name = "zig_check" });
    try expectServe(try decideJson("tools/call", call, true, &plain), .ok);
    const encoded = headersFor(.{ .method = "tools/call", .name = "=?base64?emlnX2NoZWNr?=" });
    try expectServe(try decideJson("tools/call", call, true, &encoded), .ok);
    const other = headersFor(.{ .method = "tools/call", .name = "zig_build" });
    try expectReject(try decideJson("tools/call", call, true, &other), -32020);
    const other_encoded = headersFor(.{ .method = "tools/call", .name = "=?base64?emlnX2J1aWxk?=" });
    try expectReject(try decideJson("tools/call", call, true, &other_encoded), -32020);
    const broken = headersFor(.{ .method = "tools/call", .name = "=?base64?not base64!?=" });
    try expectReject(try decideJson("tools/call", call, true, &broken), -32020);

    // Non-ASCII names travel Base64-encoded.
    const unicode_call = "{\"name\":\"h\\u00e9llo\"," ++ modern_meta ++ "}";
    const unicode = headersFor(.{ .method = "tools/call", .name = "=?base64?aMOpbGxv?=" });
    try expectServe(try decideJson("tools/call", unicode_call, true, &unicode), .ok);

    const read = "{\"uri\":\"zigars://jobs\"," ++ modern_meta ++ "}";
    const uri = headersFor(.{ .method = "resources/read", .name = "zigars://jobs" });
    try expectServe(try decideJson("resources/read", read, true, &uri), .ok);
    const wrong_uri = headersFor(.{ .method = "resources/read", .name = "zigars://metrics" });
    try expectReject(try decideJson("resources/read", read, true, &wrong_uri), -32020);

    const prompt = "{\"name\":\"workflow\"," ++ modern_meta ++ "}";
    const prompt_missing = headersFor(.{ .method = "prompts/get" });
    try expectReject(try decideJson("prompts/get", prompt, true, &prompt_missing), -32020);

    // No body name: nothing to mirror, the handler answers in-band.
    const nameless = "{" ++ modern_meta ++ "}";
    try expectServe(try decideJson("tools/call", nameless, true, &missing), .ok);
}

test "dispatched outcomes carry the status of their modern error" {
    // Unsupported version: the server's -32022, with 400, before header checks.
    const future = "{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2099-01-01\",\"io.modelcontextprotocol/clientCapabilities\":{}}}";
    const future_headers = headersFor(.{ .version = "2099-01-01" });
    try expectServe(try decideJson("tools/list", future, true, &future_headers), .bad_request);
    const no_version = headersFor(.{ .version = null });
    try expectServe(try decideJson("tools/list", future, true, &no_version), .bad_request);
    // A malformed envelope: the server's -32602, with 400.
    const envelope = "{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\"}}";
    const list_headers = headersFor(.{ .method = "tools/list" });
    try expectServe(try decideJson("tools/list", envelope, true, &list_headers), .bad_request);
    // A method 2026-07-28 does not serve: the server's -32601, with 404.
    const ping_headers = headersFor(.{ .method = "ping" });
    try expectServe(try decideJson("ping", "{" ++ modern_meta ++ "}", true, &ping_headers), .not_found);
}

test "2026-07-28 notifications need no standard headers" {
    const body = "{\"requestId\":3," ++ modern_meta ++ "}";
    const none = headersFor(.{ .version = null });
    try expectServe(try decideJson("notifications/cancelled", body, false, &none), .accepted);
    const mismatched = headersFor(.{ .version = "2025-11-25" });
    try expectReject(try decideJson("notifications/cancelled", body, false, &mismatched), -32020);

    // An unsupported version produces no response to carry the server's
    // -32022, so it is refused before dispatch (400, id-less), with or
    // without the version header, and names the requested version.
    const future = "{\"requestId\":3,\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2099-01-01\",\"io.modelcontextprotocol/clientCapabilities\":{}}}";
    const future_headers = headersFor(.{ .version = "2099-01-01" });
    for ([_]*const http_policy.RequestHeaders{ &none, &future_headers }) |headers| {
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, future, .{});
        defer parsed.deinit();
        const decision = http_modern.decide(.{ .method = "notifications/cancelled", .params = parsed.value, .is_request = false }, headers);
        try expectReject(decision, -32022);
        try std.testing.expectEqualStrings("2099-01-01", decision.reject.requested_version.?);
    }
    // A malformed envelope on a notification is still accepted (202).
    const no_caps = "{\"requestId\":3,\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\"}}";
    try expectServe(try decideJson("notifications/cancelled", no_caps, false, &none), .accepted);
}

test "Base64 Mcp-Name values decode only in the exact sentinel form" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("zig_check", http_modern.decodeName("=?base64?emlnX2NoZWNr?=", &buf).?);
    try std.testing.expectEqualStrings("plain", http_modern.decodeName("plain", &buf).?);
    // Without the suffix it is a plain value.
    try std.testing.expectEqualStrings("=?base64?emlnX2NoZWNr", http_modern.decodeName("=?base64?emlnX2NoZWNr", &buf).?);
    try std.testing.expect(http_modern.decodeName("=?base64?%%%%?=", &buf) == null);
    var tiny: [2]u8 = undefined;
    try std.testing.expect(http_modern.decodeName("=?base64?emlnX2NoZWNr?=", &tiny) == null);
    try std.testing.expect(http_modern.validHeaderValue("tools/call\t x"));
    try std.testing.expect(!http_modern.validHeaderValue("caf\xc3\xa9"));
}

test "rejection bodies are JSON-RPC errors with the request id" {
    const body = try http_modern.rejectionBody(std.testing.allocator, .{ .integer = 7 }, .{ .code = -32020, .message = "Header mismatch: test" });
    defer std.testing.allocator.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 7), parsed.value.object.get("id").?.integer);
    try std.testing.expectEqual(@as(i64, -32020), parsed.value.object.get("error").?.object.get("code").?.integer);

    const no_id = try http_modern.rejectionBody(std.testing.allocator, null, .{ .code = -32020, .message = "x" });
    defer std.testing.allocator.free(no_id);
    try std.testing.expect(std.mem.indexOf(u8, no_id, "\"id\":null") != null);
    try std.testing.expect(std.mem.indexOf(u8, no_id, "\"data\"") == null);

    // An unsupported-version rejection carries the -32022 data.
    const unsupported = try http_modern.rejectionBody(std.testing.allocator, null, .{ .code = -32022, .message = "Unsupported protocol version", .requested_version = "2099-01-01" });
    defer std.testing.allocator.free(unsupported);
    const unsupported_parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, unsupported, .{});
    defer unsupported_parsed.deinit();
    try std.testing.expect(unsupported_parsed.value.object.get("id").? == .null);
    const err = unsupported_parsed.value.object.get("error").?.object;
    try std.testing.expectEqual(@as(i64, -32022), err.get("code").?.integer);
    const data = err.get("data").?.object;
    try std.testing.expectEqualStrings("2099-01-01", data.get("requested").?.string);
    try std.testing.expectEqualStrings("2026-07-28", data.get("supported").?.array.items[0].string);
}
