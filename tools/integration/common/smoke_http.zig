//! No-panic HTTP request helpers and `tools/call` envelope decoders for the
//! smoke suite. Every function that touches the network returns a typed error
//! rather than panicking so a single bad scenario does not abort the run.
//! Allocated responses are owned by the caller and must be freed after use.
//!
//! The server issues an `Mcp-Session-Id` on `initialize` and requires it on
//! every later request. `initializeSession` records it and `rpc` sends it; the
//! smoke drivers are single-threaded, so one module-level slot is enough.
//! The per-launch HTTP bearer token works the same way: `setBearerToken`
//! records it and every `rpc` sends `Authorization: Bearer <token>`.

const std = @import("std");
const cli_io = @import("../../common/cli_io.zig");
const smoke_assert = @import("smoke_assert.zig");

const Io = std.Io;
const JsonValue = std.json.Value;
const jsonStringifyAlloc = cli_io.jsonStringifyAlloc;
const stderrPrint = smoke_assert.stderrPrint;

var session_buf: [128]u8 = undefined;
var session_len: usize = 0;

var token_buf: [512]u8 = undefined;
var token_len: usize = 0;

/// Records the bearer token every later `rpc` sends; an empty token sends none
/// (a server started with `--http-no-auth`).
pub fn setBearerToken(token: []const u8) !void {
    if (token.len > token_buf.len) return error.TokenTooLong;
    @memcpy(token_buf[0..token.len], token);
    token_len = token.len;
}

/// The bearer token recorded by `setBearerToken`, if any.
pub fn bearerToken() ?[]const u8 {
    return if (token_len == 0) null else token_buf[0..token_len];
}

/// The session id recorded by the last `initializeSession`, if any.
pub fn session() ?[]const u8 {
    return if (session_len == 0) null else session_buf[0..session_len];
}

/// Returns the `Mcp-Session-Id` header value of a raw HTTP response.
pub fn sessionHeader(response: []const u8) ?[]const u8 {
    const head_end = std.mem.indexOf(u8, response, "\r\n\r\n") orelse return null;
    var lines = std.mem.splitSequence(u8, response[0..head_end], "\r\n");
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..colon], "mcp-session-id")) return std.mem.trim(u8, line[colon + 1 ..], " ");
    }
    return null;
}

/// POSTs an `initialize` body without a session, records the session id the
/// server issues for later `rpc` calls, and returns the response body.
pub fn initializeSession(allocator: std.mem.Allocator, io: Io, port: u16, body: []const u8) ![]u8 {
    session_len = 0;
    return postJson(allocator, io, port, body, true);
}

/// A decoded `tools/call` result: the structured (or text-fallback) payload plus
/// the sibling `isError` flag from the MCP result envelope. The server reports
/// tool failures as a `result` with `isError:true` (not a JSON-RPC `error`), so
/// asserting `is_error` is the only way a fixture can catch a success/error
/// envelope flip while the structured `kind` payload is unchanged (MEDIUM-4).
pub const ToolCallResult = struct {
    json: []u8,
    is_error: bool,

    /// Releases the decoded JSON payload owned by this result.
    pub fn deinit(self: ToolCallResult, allocator: std.mem.Allocator) void {
        allocator.free(self.json);
    }
};

/// Issues a `tools/call` over HTTP and decodes the result envelope. Mirrors the
/// stdio client's guards (LOW-8): a JSON-RPC `error` envelope returns
/// `error.McpError` rather than panicking, and every previously-`.?` access on
/// the `result`/`content`/`text` chain fails with `error.AssertionFailed`
/// instead of an opaque unreachable.
pub fn callHttpTool(allocator: std.mem.Allocator, io: Io, port: u16, id: i64, tool_name: []const u8, args_json: []const u8) !ToolCallResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const body = try std.fmt.allocPrint(allocator,
        \\{{"jsonrpc":"2.0","id":{d},"method":"tools/call","params":{{"name":"{s}","arguments":{s}}}}}
    , .{ id, tool_name, args_json });
    defer allocator.free(body);

    const response = try rpc(allocator, io, port, body);
    defer allocator.free(response);
    const parsed = try std.json.parseFromSlice(JsonValue, allocator, response, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.AssertionFailed;
    if (parsed.value.object.get("error")) |_| return error.McpError;
    const result_value = parsed.value.object.get("result") orelse return error.AssertionFailed;
    if (result_value != .object) return error.AssertionFailed;
    const result = result_value.object;

    const is_error = if (result.get("isError")) |flag| blk: {
        if (flag != .bool) return error.AssertionFailed;
        break :blk flag.bool;
    } else false;

    if (result.get("structuredContent")) |structured| {
        const json = try jsonStringifyAlloc(allocator, structured, .{ .whitespace = .minified });
        return .{ .json = json, .is_error = is_error };
    }
    const content = result.get("content") orelse return error.AssertionFailed;
    if (content != .array or content.array.items.len == 0) return error.AssertionFailed;
    const first = content.array.items[0];
    if (first != .object) return error.AssertionFailed;
    const text_value = first.object.get("text") orelse return error.AssertionFailed;
    if (text_value != .string) return error.AssertionFailed;
    const json = try allocator.dupe(u8, text_value.string);
    return .{ .json = json, .is_error = is_error };
}

/// Backwards-compatible wrapper that returns only the decoded payload. Callers
/// that need to assert the `isError` envelope flag should use `callHttpTool`.
pub fn callHttpToolJson(allocator: std.mem.Allocator, io: Io, port: u16, id: i64, tool_name: []const u8, args_json: []const u8) ![]u8 {
    const result = try callHttpTool(allocator, io, port, id, tool_name, args_json);
    return result.json;
}

/// Asserts the decoded `tools/call` result reports the expected `isError` flag,
/// emitting a diagnosable message on mismatch.
pub fn expectToolIsError(io: Io, result: ToolCallResult, expected: bool, label: []const u8) !void {
    if (result.is_error == expected) return;
    try stderrPrint(io, "{s}: expected isError={}, got isError={}\n", .{ label, expected, result.is_error });
    return error.AssertionFailed;
}

/// Sends a JSON-RPC POST, carrying the recorded session, to `127.0.0.1:port`
/// and returns the HTTP response body. Returns `error.HttpFailure` when the
/// status line is not `200`. The returned slice is allocated by `allocator`
/// and must be freed by the caller.
pub fn rpc(allocator: std.mem.Allocator, io: Io, port: u16, body: []const u8) ![]u8 {
    return postJson(allocator, io, port, body, false);
}

fn postJson(allocator: std.mem.Allocator, io: Io, port: u16, body: []const u8, capture_session: bool) ![]u8 {
    const address = try Io.net.IpAddress.parse("127.0.0.1", port);
    var stream = try address.connect(io, .{
        .mode = .stream,
        .protocol = .tcp,
        .timeout = .none,
    });
    defer stream.close(io);

    var writer_buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &writer_buffer);
    try writer.interface.print("POST / HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\n", .{port});
    if (session()) |id| try writer.interface.print("Mcp-Session-Id: {s}\r\n", .{id});
    if (bearerToken()) |token| try writer.interface.print("Authorization: Bearer {s}\r\n", .{token});
    try writer.interface.print("Content-Length: {d}\r\nConnection: close\r\n\r\n", .{body.len});
    try writer.interface.writeAll(body);
    try writer.interface.flush();

    var reader_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &reader_buffer);
    const response = try reader.interface.allocRemaining(allocator, .limited(8 * 1024 * 1024));
    defer allocator.free(response);

    const header_end = std.mem.indexOf(u8, response, "\r\n\r\n") orelse return error.InvalidHttpResponse;
    const header = response[0..header_end];
    const response_body = response[header_end + 4 ..];
    if (std.mem.indexOf(u8, header, " 200 ") == null) {
        try stderrPrint(io, "HTTP failure:\n{s}\n{s}\n", .{ header, response_body });
        return error.HttpFailure;
    }
    if (capture_session) {
        const id = sessionHeader(response) orelse return error.MissingSessionId;
        if (id.len > session_buf.len) return error.MissingSessionId;
        @memcpy(session_buf[0..id.len], id);
        session_len = id.len;
    }
    return allocator.dupe(u8, response_body);
}

/// Sends an arbitrary raw HTTP request byte sequence and returns the entire
/// response including headers. Unlike `rpc`, no status check is performed —
/// use this for negative-path or malformed-request scenarios where a non-200
/// response is the expected outcome. The returned slice is owned by the caller.
pub fn rawHttp(allocator: std.mem.Allocator, io: Io, port: u16, request: []const u8) ![]u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const address = try Io.net.IpAddress.parse("127.0.0.1", port);
    var stream = try address.connect(io, .{
        .mode = .stream,
        .protocol = .tcp,
        .timeout = .none,
    });
    defer stream.close(io);

    var writer_buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &writer_buffer);
    try writer.interface.writeAll(request);
    try writer.interface.flush();
    stream.shutdown(io, .send) catch {};

    var reader_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &reader_buffer);
    return reader.interface.allocRemaining(allocator, .limited(8 * 1024 * 1024));
}

/// Issues `request` via `rawHttp` and asserts the response contains `needle`.
/// Increments `scenario_count` on success so callers can track coverage across
/// batched assertions without threading a separate counter per call.
pub fn assertRawHttpContains(allocator: std.mem.Allocator, io: Io, port: u16, request: []const u8, needle: []const u8, scenario_count: *usize) !void {
    const response = try rawHttp(allocator, io, port, request);
    defer allocator.free(response);
    if (std.mem.indexOf(u8, response, needle) == null) return error.AssertionFailed;
    scenario_count.* += 1;
}

/// Issues `body` via `rpc` and asserts the JSON-RPC response contains `needle`.
/// Increments `scenario_count` on success, matching the convention of
/// `assertRawHttpContains`.
pub fn assertHttpRpcContains(allocator: std.mem.Allocator, io: Io, port: u16, body: []const u8, needle: []const u8, scenario_count: *usize) !void {
    const response = try rpc(allocator, io, port, body);
    defer allocator.free(response);
    if (std.mem.indexOf(u8, response, needle) == null) return error.AssertionFailed;
    scenario_count.* += 1;
}
