//! Streamable HTTP transport contract smoke (MCP 2025-11-25). Drives the
//! `transport_cases` matrix from the HTTP smoke fixture over raw sockets —
//! status codes, headers, body framing, the bearer-token gate, the session and
//! protocol-version gate, and the Origin/Host/media-type rejections — then
//! checks that a second `initialize` opens an independent session that DELETE
//! ends.
//!
//! A case builds `<method> / HTTP/1.1` with `Host` (default `127.0.0.1:{port}`),
//! `Authorization: Bearer <token>` (the smoke server's per-launch token;
//! `"auth": false` leaves it out), its `headers`, body framing (`length` with
//! an optional `content_length` override, `chunked`, or `none`), and
//! `Connection: close`; `raw` sends bytes verbatim. Header, host, and
//! `contains` templates expand `{session}` (the recorded smoke session),
//! `{port}`, and `{token}` (the bearer token). The reply must start with
//! `HTTP/1.1 <status> ` and contain every `contains` needle.

const std = @import("std");
const smoke = @import("../smoke_support.zig");

const Io = std.Io;
const JsonValue = std.json.Value;
const stderrPrint = smoke.stderrPrint;

const initialize_body =
    \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"zigars-smoke-second","version":"0"}}}
;
const ping_body =
    \\{"jsonrpc":"2.0","id":7,"method":"ping"}
;

/// Runs every fixture case plus the multi-session scenario.
pub fn run(allocator: std.mem.Allocator, io: Io, port: u16, expected: JsonValue, scenarios: *usize) !void {
    const cases = smoke.valueAt(expected, "transport_cases") orelse return error.AssertionFailed;
    if (cases != .array or cases.array.items.len == 0) return error.AssertionFailed;
    for (cases.array.items) |case| {
        try runCase(allocator, io, port, case);
        scenarios.* += 1;
    }
    try assertIndependentSessions(allocator, io, port);
    scenarios.* += 1;
}

fn runCase(allocator: std.mem.Allocator, io: Io, port: u16, case: JsonValue) !void {
    if (case != .object) return error.AssertionFailed;
    const name = stringField(case, "name") orelse return error.AssertionFailed;
    const status = case.object.get("status") orelse return error.AssertionFailed;
    if (status != .integer) return error.AssertionFailed;
    const request = try buildRequest(allocator, port, case);
    defer allocator.free(request);
    const response = try smoke.rawHttp(allocator, io, port, request);
    defer allocator.free(response);
    var ok = hasStatus(response, status.integer);
    if (case.object.get("contains")) |needles| {
        if (needles != .array) return error.AssertionFailed;
        for (needles.array.items) |needle| {
            if (needle != .string) return error.AssertionFailed;
            var expanded: Io.Writer.Allocating = .init(allocator);
            defer expanded.deinit();
            try writeTemplate(&expanded.writer, needle.string, port);
            if (std.mem.indexOf(u8, response, expanded.written()) == null) ok = false;
        }
    }
    if (!ok) {
        try stderrPrint(io, "http transport case {s}: expected HTTP {d}, got:\n{s}\n", .{ name, status.integer, response });
        return error.AssertionFailed;
    }
}

fn buildRequest(allocator: std.mem.Allocator, port: u16, case: JsonValue) ![]u8 {
    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const w = &out.writer;
    if (stringField(case, "raw")) |raw| {
        try w.writeAll(raw);
        return out.toOwnedSlice();
    }
    const body = stringField(case, "body") orelse "";
    try w.print("{s} / HTTP/1.1\r\nHost: ", .{stringField(case, "method") orelse "POST"});
    try writeTemplate(w, stringField(case, "host") orelse "127.0.0.1:{port}", port);
    try w.writeAll("\r\n");
    const send_token = if (case.object.get("auth")) |auth| auth != .bool or auth.bool else true;
    if (send_token) {
        if (smoke.httpBearerToken()) |token| try w.print("Authorization: Bearer {s}\r\n", .{token});
    }
    if (case.object.get("headers")) |headers| {
        if (headers != .array) return error.AssertionFailed;
        for (headers.array.items) |header| {
            if (header != .string) return error.AssertionFailed;
            try writeTemplate(w, header.string, port);
            try w.writeAll("\r\n");
        }
    }
    const framing = stringField(case, "framing") orelse "length";
    if (std.mem.eql(u8, framing, "chunked")) {
        // Two chunks, so the decoder has to join them.
        const half = body.len / 2;
        try w.print("Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n{x}\r\n{s}\r\n{x}\r\n{s}\r\n0\r\n\r\n", .{ half, body[0..half], body.len - half, body[half..] });
        return out.toOwnedSlice();
    }
    if (std.mem.eql(u8, framing, "length")) {
        const declared: i64 = if (case.object.get("content_length")) |value| value.integer else @intCast(body.len);
        try w.print("Content-Length: {d}\r\n", .{declared});
    } else if (!std.mem.eql(u8, framing, "none")) return error.AssertionFailed;
    try w.print("Connection: close\r\n\r\n{s}", .{body});
    return out.toOwnedSlice();
}

/// Writes `template`, expanding `{session}`, `{port}`, and `{token}`.
fn writeTemplate(w: *Io.Writer, template: []const u8, port: u16) !void {
    var rest = template;
    while (std.mem.indexOfScalar(u8, rest, '{')) |open| {
        try w.writeAll(rest[0..open]);
        const tail = rest[open..];
        if (std.mem.startsWith(u8, tail, "{session}")) {
            try w.writeAll(smoke.httpSession() orelse return error.AssertionFailed);
            rest = tail["{session}".len..];
        } else if (std.mem.startsWith(u8, tail, "{port}")) {
            try w.print("{d}", .{port});
            rest = tail["{port}".len..];
        } else if (std.mem.startsWith(u8, tail, "{token}")) {
            try w.writeAll(smoke.httpBearerToken() orelse return error.AssertionFailed);
            rest = tail["{token}".len..];
        } else {
            try w.writeByte('{');
            rest = tail[1..];
        }
    }
    try w.writeAll(rest);
}

/// A second `initialize` opens its own session: both answer, DELETE ends the
/// second, and the recorded smoke session keeps working.
fn assertIndependentSessions(allocator: std.mem.Allocator, io: Io, port: u16) !void {
    const first = smoke.httpSession() orelse return error.AssertionFailed;
    const init_reply = try sessionRequest(allocator, io, port, "POST", null, initialize_body);
    defer allocator.free(init_reply);
    try expectStatus(io, init_reply, 200, "second initialize");
    const second = smoke.sessionHeader(init_reply) orelse return error.AssertionFailed;
    if (std.mem.eql(u8, first, second)) return error.AssertionFailed;

    const steps = [_]struct { method: []const u8, session: []const u8, body: []const u8, status: i64, label: []const u8 }{
        .{ .method = "POST", .session = second, .body = ping_body, .status = 200, .label = "ping in second session" },
        .{ .method = "DELETE", .session = second, .body = "", .status = 200, .label = "DELETE second session" },
        .{ .method = "POST", .session = second, .body = ping_body, .status = 404, .label = "ping in deleted session" },
        .{ .method = "POST", .session = first, .body = ping_body, .status = 200, .label = "ping in first session" },
    };
    for (steps) |step| {
        const reply = try sessionRequest(allocator, io, port, step.method, step.session, step.body);
        defer allocator.free(reply);
        try expectStatus(io, reply, step.status, step.label);
    }
}

fn sessionRequest(allocator: std.mem.Allocator, io: Io, port: u16, method: []const u8, session: ?[]const u8, body: []const u8) ![]u8 {
    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const w = &out.writer;
    try w.print("{s} / HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n", .{ method, port });
    if (smoke.httpBearerToken()) |token| try w.print("Authorization: Bearer {s}\r\n", .{token});
    if (session) |id| try w.print("Mcp-Session-Id: {s}\r\n", .{id});
    if (body.len > 0) try w.print("Content-Type: application/json\r\nContent-Length: {d}\r\n", .{body.len});
    try w.print("Connection: close\r\n\r\n{s}", .{body});
    return smoke.rawHttp(allocator, io, port, out.written());
}

fn expectStatus(io: Io, response: []const u8, status: i64, label: []const u8) !void {
    if (hasStatus(response, status)) return;
    try stderrPrint(io, "http transport {s}: expected HTTP {d}, got:\n{s}\n", .{ label, status, response });
    return error.AssertionFailed;
}

fn hasStatus(response: []const u8, status: i64) bool {
    var prefix: [24]u8 = undefined;
    const expected = std.fmt.bufPrint(&prefix, "HTTP/1.1 {d} ", .{status}) catch return false;
    return std.mem.startsWith(u8, response, expected);
}

fn stringField(value: JsonValue, name: []const u8) ?[]const u8 {
    const field = value.object.get(name) orelse return null;
    return if (field == .string) field.string else null;
}
