//! Streamable HTTP SSE smoke: a `tools/call` whose client accepts
//! `text/event-stream` is answered with an SSE stream. The call runs
//! `zig_test` on tests/fixtures/http-smoke/slow_test.zig (a test that sleeps
//! about 3 s) with a progress token, so the stream must carry at least one
//! `notifications/progress` for that token before the JSON-RPC response,
//! which ends it. The same call from a client that accepts only JSON still
//! gets one JSON body.

const std = @import("std");
const smoke = @import("../smoke_support.zig");

const Io = std.Io;
const stderrPrint = smoke.stderrPrint;

const streamed_call =
    \\{"jsonrpc":"2.0","id":60,"method":"tools/call","params":{"name":"zig_test","arguments":{"file":"tests/fixtures/http-smoke/slow_test.zig"},"_meta":{"progressToken":"smoke-progress"}}}
;

/// Runs the streamed call and checks its events.
pub fn run(allocator: std.mem.Allocator, io: Io, port: u16, scenarios: *usize) !void {
    const reply = try post(allocator, io, port, "Accept: application/json, text/event-stream\r\n", streamed_call);
    defer allocator.free(reply);
    const head_end = std.mem.indexOf(u8, reply, "\r\n\r\n") orelse return fail(io, "no response head", reply);
    const head = reply[0..head_end];
    if (!std.mem.startsWith(u8, head, "HTTP/1.1 200 ")) return fail(io, "expected 200", reply);
    if (std.ascii.findIgnoreCase(head, "content-type: text/event-stream") == null) return fail(io, "expected an SSE response", reply);
    const body = reply[head_end + 4 ..];
    const progress_at = std.mem.indexOf(u8, body, "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"smoke-progress\"") orelse return fail(io, "no progress notification for the call's token", reply);
    const response_at = std.mem.indexOf(u8, body, "data: {\"jsonrpc\":\"2.0\",\"id\":60,\"result\":") orelse return fail(io, "no response event", reply);
    if (progress_at > response_at) return fail(io, "progress after the response", reply);
    if (std.mem.indexOf(u8, body, "zig test") == null) return fail(io, "progress message does not name the command", reply);
    if (std.mem.indexOf(u8, body[response_at..], "\"isError\":false") == null) return fail(io, "the streamed zig_test call failed", reply);
    scenarios.* += 1;

    // A JSON-only client gets the same call as one JSON body.
    const json_reply = try post(allocator, io, port, "Accept: application/json\r\n", streamed_call);
    defer allocator.free(json_reply);
    if (!std.mem.startsWith(u8, json_reply, "HTTP/1.1 200 ")) return fail(io, "JSON-only call: expected 200", json_reply);
    if (std.ascii.findIgnoreCase(json_reply, "content-type: application/json") == null) return fail(io, "JSON-only call: expected application/json", json_reply);
    if (std.mem.indexOf(u8, json_reply, "notifications/progress") != null) return fail(io, "JSON-only call: progress in a JSON body", json_reply);
    scenarios.* += 1;
}

/// POSTs `body` in the smoke session and reads until the server closes the
/// connection (`Connection: close`; the request is not half-closed, since
/// that reads as the client going away while the stream is open).
fn post(allocator: std.mem.Allocator, io: Io, port: u16, extra: []const u8, body: []const u8) ![]u8 {
    const address = try Io.net.IpAddress.parse("127.0.0.1", port);
    const stream = try address.connect(io, .{ .mode = .stream, .protocol = .tcp });
    defer stream.close(io);
    var write_buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    const w = &writer.interface;
    try w.print("POST / HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\n{s}", .{ port, extra });
    if (smoke.httpSession()) |id| try w.print("Mcp-Session-Id: {s}\r\n", .{id});
    if (smoke.httpBearerToken()) |token| try w.print("Authorization: Bearer {s}\r\n", .{token});
    try w.print("Content-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body });
    try w.flush();
    var read_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    return reader.interface.allocRemaining(allocator, .limited(8 * 1024 * 1024));
}

fn fail(io: Io, what: []const u8, reply: []const u8) error{AssertionFailed} {
    stderrPrint(io, "http stream smoke: {s}:\n{s}\n", .{ what, reply[0..@min(reply.len, 4096)] }) catch {};
    return error.AssertionFailed;
}
