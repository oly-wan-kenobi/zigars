//! Stdio smoke fixtures for tools/list contract metadata, dispatcher
//! liveness, and the answers to refused frames. Kept apart from
//! `stdio_fixtures.zig` so the lifecycle module stays within its line budget;
//! runs over the shared `StdioClient` transport.

const std = @import("std");

const JsonValue = std.json.Value;

/// Asserts timeout and annotation metadata that clients rely on when deciding
/// how long to wait and whether to auto-approve a tool.
pub fn expectToolListContracts(client: anytype, tools: []const u8) !void {
    // Long-running tools advertise their 5-minute default; every timeout_ms caps at 1 hour.
    try client.expectToolSchemaPath(tools, "zig_build", "inputSchema.properties.timeout_ms.default", .{ .integer = 300_000 });
    try client.expectToolSchemaPath(tools, "zig_build", "inputSchema.properties.timeout_ms.maximum", .{ .integer = 3_600_000 });
    try client.expectToolSchemaPath(tools, "zig_translate_c", "inputSchema.properties.timeout_ms.default", .{ .integer = 300_000 });
    try client.expectToolSchemaPath(tools, "zig_check", "inputSchema.properties.timeout_ms.maximum", .{ .integer = 3_600_000 });
    // Every tool has a human-readable title distinct from its id.
    try client.expectToolSchemaPath(tools, "zig_build", "title", .{ .string = "Zig Build" });
    try client.expectToolSchemaPath(tools, "zig_build_graph", "title", .{ .string = "Zig Build Graph" });
    // Input schemas are closed: undeclared arguments fail with unknown_argument.
    try client.expectToolSchemaPath(tools, "zig_check", "inputSchema.additionalProperties", .{ .bool = false });
    try client.expectToolSchemaPath(tools, "zig_version", "inputSchema.additionalProperties", .{ .bool = false });
    // Tools that spawn a backend are never advertised as read-only, so
    // clients do not auto-approve process execution.
    try client.expectToolSchemaPath(tools, "zigars_zvm_probe", "annotations.readOnlyHint", .{ .bool = false });
    try client.expectToolSchemaPath(tools, "zigars_zvm_probe", "annotations.idempotentHint", .{ .bool = true });
    // Parser-backed tools may run `zig version` and, on a parser/toolchain
    // release mismatch, `zig ast-check`; heuristic scans spawn nothing.
    try client.expectToolSchemaPath(tools, "zig_imports", "annotations.readOnlyHint", .{ .bool = false });
    try client.expectToolSchemaPath(tools, "zig_imports", "annotations.idempotentHint", .{ .bool = true });
    try client.expectToolSchemaPath(tools, "zig_allocations", "annotations.readOnlyHint", .{ .bool = true });
    // zig_decl_summary defaults to the parser-backed engine, so it is not read-only either.
    try client.expectToolSchemaPath(tools, "zig_decl_summary", "annotations.readOnlyHint", .{ .bool = false });
    // ZLS read requests only sync zigars' in-memory ZLS session.
    try client.expectToolSchemaPath(tools, "zig_hover", "annotations.readOnlyHint", .{ .bool = true });
    try client.expectToolSchemaPath(tools, "zig_hover", "annotations.destructiveHint", .{ .bool = false });
    try client.expectToolSchemaPath(tools, "zig_rename", "annotations.destructiveHint", .{ .bool = false });
    // Project code and package fetches reach an open world; local analysis does not.
    try client.expectToolSchemaPath(tools, "zig_build", "annotations.openWorldHint", .{ .bool = true });
    try client.expectToolSchemaPath(tools, "zig_zon_dep_sync", "annotations.openWorldHint", .{ .bool = true });
    try client.expectToolSchemaPath(tools, "zig_allocations", "annotations.openWorldHint", .{ .bool = false });
    // Session-state tools are not destructive; idempotency is per tool.
    try client.expectToolSchemaPath(tools, "zigars_resource_subscribe", "annotations.destructiveHint", .{ .bool = false });
    try client.expectToolSchemaPath(tools, "zigars_resource_subscribe", "annotations.idempotentHint", .{ .bool = false });
    try client.expectToolSchemaPath(tools, "zig_format", "annotations.idempotentHint", .{ .bool = true });
}

/// Sends a `ping` whose string id holds a quote, a backslash, and a raw
/// control byte (as JSON escapes), and checks the answer is one valid JSON
/// line that echoes the same id. The serializer used to copy string ids
/// unescaped, which broke the stdout frame.
pub fn expectEscapedStringIdRoundTrip(client: anytype) !void {
    try client.write("{\"jsonrpc\":\"2.0\",\"id\":\"q\\\"x\\\\\\u0001\\u001b\",\"method\":\"ping\"}\n");
    while (true) {
        const line = try client.readLine();
        defer client.allocator.free(line);
        const parsed = try std.json.parseFromSlice(JsonValue, client.allocator, line, .{});
        defer parsed.deinit();
        const id = parsed.value.object.get("id") orelse continue;
        if (id != .string) continue;
        if (!std.mem.eql(u8, id.string, "q\"x\\\x01\x1b")) return error.AssertionFailed;
        if (parsed.value.object.get("result") == null) return error.AssertionFailed;
        return;
    }
}

/// Sends frames the server must refuse without losing their ids: JSON that is
/// not JSON-RPC 2.0 (no `jsonrpc` member) and a request nested past the
/// inbound depth limit both get `-32600` with the frame's own id (not
/// `-32700` with a null id), and a `tools/call` whose `arguments` is an array
/// is an `invalid_arguments` tool error instead of a run without arguments.
pub fn expectRejectedFramesKeepIds(client: anytype) !void {
    const deep = @as([80]u8, @splat('[')) ++ @as([80]u8, @splat(']'));
    try client.write("{\"id\":\"no-version\",\"method\":\"ping\"}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":\"too-deep\",\"method\":\"ping\",\"params\":{\"x\":" ++ deep ++ "}}\n");
    try expectInvalidRequestFor(client, "no-version");
    try expectInvalidRequestFor(client, "too-deep");
    client.tool_calls += 1;
    const frame = try client.requestFrame("tools/call", "{\"name\":\"zigars_backend_catalog\",\"arguments\":[1,2]}");
    defer client.allocator.free(frame);
    for ([_][]const u8{ "\"isError\":true", "invalid_arguments" }) |needle| {
        if (std.mem.indexOf(u8, frame, needle) == null) return error.AssertionFailed;
    }
}

/// Reads until the answer to string id `id` and checks it is `-32600`.
fn expectInvalidRequestFor(client: anytype, id: []const u8) !void {
    while (true) {
        const line = try client.readLine();
        defer client.allocator.free(line);
        const parsed = try std.json.parseFromSlice(JsonValue, client.allocator, line, .{});
        defer parsed.deinit();
        const got = parsed.value.object.get("id") orelse continue;
        if (got != .string or !std.mem.eql(u8, got.string, id)) continue;
        const failure = parsed.value.object.get("error") orelse return error.AssertionFailed;
        const code = failure.object.get("code") orelse return error.AssertionFailed;
        if (code != .integer or code.integer != -32600) return error.AssertionFailed;
        return;
    }
}

/// Pipelines a cancellable `tools/call` and a `ping` without waiting in
/// between, then reads until both answers arrive. The server must answer
/// the ping while the tool runs on its worker, or right after it finishes,
/// without needing another client frame; the stall this pins would block
/// here forever.
pub fn expectPipelinedLiveness(client: anytype) !void {
    const call_id = client.next_id;
    const ping_id = client.next_id + 1;
    client.next_id += 2;
    client.tool_calls += 1;
    const frames = try std.fmt.allocPrint(
        client.allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/call\",\"params\":{{\"name\":\"zig_build\",\"arguments\":{{}}}}}}\n" ++
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"ping\"}}\n",
        .{ call_id, ping_id },
    );
    defer client.allocator.free(frames);
    try client.write(frames);
    var saw_call = false;
    var saw_ping = false;
    while (!(saw_call and saw_ping)) {
        const line = try client.readLine();
        defer client.allocator.free(line);
        const parsed = try std.json.parseFromSlice(JsonValue, client.allocator, line, .{});
        defer parsed.deinit();
        const id = parsed.value.object.get("id") orelse continue;
        if (id != .integer) continue;
        if (id.integer == call_id) saw_call = true;
        if (id.integer == ping_id) saw_ping = true;
    }
}
