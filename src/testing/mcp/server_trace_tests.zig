//! W3C trace context in request `_meta` (MCP 2026-07-28 reserves
//! `traceparent`, `tracestate`, and `baggage`). Pins: a valid `traceparent`
//! makes the request's correlation join the caller's trace (trace id, the
//! caller's span as parent, a fresh random span id, `trace_source`) in both
//! eras; the trace environment a tool's commands receive names this
//! request's span; malformed values are ignored the W3C way (a bad
//! `traceparent` voids its `tracestate`, a bad `tracestate` alone is dropped).

const std = @import("std");
const mcp = @import("mcp");
const server_mod = @import("../../adapters/mcp/server.zig");

const Server = server_mod.Server;

const caller_trace = "0af7651916cd43dd8448eb211c80319c";
const caller_span = "b7ad6b7169203331";
const traceparent = "00-" ++ caller_trace ++ "-" ++ caller_span ++ "-01";

/// Send-only transport keeping the last frame the server wrote.
const CaptureTransport = struct {
    last: ?[]u8 = null,

    fn deinit(self: *CaptureTransport) void {
        if (self.last) |frame| std.testing.allocator.free(frame);
    }

    fn transport(self: *CaptureTransport) mcp.transport.Transport {
        return .{ .ptr = self, .vtable = &.{ .send = send, .receive = receive, .close = close } };
    }

    fn send(ptr: *anyopaque, _: std.Io, _: std.mem.Allocator, message: []const u8) mcp.transport.Transport.SendError!void {
        const self: *CaptureTransport = @ptrCast(@alignCast(ptr));
        const owned = std.testing.allocator.dupe(u8, message) catch return error.OutOfMemory;
        if (self.last) |old| std.testing.allocator.free(old);
        self.last = owned;
    }

    fn receive(_: *anyopaque, _: std.Io, _: std.mem.Allocator) mcp.transport.Transport.ReceiveError!?[]const u8 {
        return error.EndOfStream;
    }

    fn close(_: *anyopaque) void {}
};

/// What the tool saw of its request's trace environment.
const Seen = struct {
    called: bool = false,
    traceparent: ?[55]u8 = null,
    tracestate_buf: [64]u8 = undefined,
    tracestate_len: ?usize = null,

    fn tracestate(self: *const Seen) ?[]const u8 {
        return if (self.tracestate_len) |len| self.tracestate_buf[0..len] else null;
    }
};

/// Records the trace environment commands spawned by this call would get.
fn traceTool(user_data: ?*anyopaque, server: *Server, _: std.Io, _: std.mem.Allocator, _: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    const seen: *Seen = @ptrCast(@alignCast(user_data.?));
    seen.* = .{ .called = true };
    if (server.currentCorrelation()) |context| {
        if (context.traceEnvironment()) |trace| {
            seen.traceparent = trace.traceparent_buf;
            if (trace.tracestate()) |state| {
                @memcpy(seen.tracestate_buf[0..state.len], state);
                seen.tracestate_len = state.len;
            }
        }
    }
    const content = comptime [_]mcp.types.ContentBlock{.{ .text = .{ .text = "ok" } }};
    return .{ .content = &content };
}

const Harness = struct {
    server: Server,
    capture: CaptureTransport = .{},
    seen: Seen = .{},

    fn init(self: *Harness) !void {
        self.* = .{ .server = Server.init(std.testing.allocator, .{ .name = "trace-server", .version = "1" }) };
        errdefer self.server.deinit();
        try self.server.addTool(.{ .name = "trace", .handler = traceTool, .user_data = &self.seen });
        self.server.transport = self.capture.transport();
    }

    fn deinit(self: *Harness) void {
        self.server.deinit();
        self.capture.deinit();
    }

    /// Calls the `trace` tool with `meta_json` as `params._meta` and returns
    /// the reply's `_meta["dev.zigars/correlation"]`, parsed.
    fn call(self: *Harness, meta_json: []const u8) !std.json.Parsed(std.json.Value) {
        const frame = try std.fmt.allocPrint(std.testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{{\"name\":\"trace\",\"arguments\":{{}},\"_meta\":{s}}}}}", .{meta_json});
        defer std.testing.allocator.free(frame);
        try self.server.handleMessage(std.testing.io, std.testing.allocator, frame);
        return std.json.parseFromSlice(std.json.Value, std.testing.allocator, self.capture.last.?, .{});
    }
};

fn correlationOf(parsed: std.json.Parsed(std.json.Value)) std.json.ObjectMap {
    return parsed.value.object.get("result").?.object.get("_meta").?.object.get("dev.zigars/correlation").?.object;
}

fn modernMeta(comptime trace_keys: []const u8) []const u8 {
    return "{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{}" ++ trace_keys ++ "}";
}

fn expectLowerHex(text: []const u8) !void {
    for (text) |c| try std.testing.expect(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'));
}

test "a modern request with a valid traceparent joins the caller's trace" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const reply = try h.call(modernMeta(",\"traceparent\":\"" ++ traceparent ++ "\",\"tracestate\":\"congo=t61rcWkgMzE\",\"baggage\":\"userId=alice\""));
    defer reply.deinit();
    const corr = correlationOf(reply);
    try std.testing.expectEqualStrings(caller_trace, corr.get("trace_id").?.string);
    try std.testing.expectEqualStrings(caller_span, corr.get("parent_span_id").?.string);
    try std.testing.expectEqualStrings("traceparent", corr.get("trace_source").?.string);
    const span = corr.get("span_id").?.string;
    try std.testing.expectEqual(@as(usize, 16), span.len);
    try expectLowerHex(span);
    try std.testing.expect(!std.mem.eql(u8, span, caller_span));
    try std.testing.expect(!std.mem.allEqual(u8, span, '0'));

    // Commands spawned by the call join the same trace under this span.
    try std.testing.expect(h.seen.called);
    const child = h.seen.traceparent.?;
    var expected: [55]u8 = undefined;
    _ = try std.fmt.bufPrint(&expected, "00-{s}-{s}-01", .{ caller_trace, span });
    try std.testing.expectEqualStrings(&expected, &child);
    try std.testing.expectEqualStrings("congo=t61rcWkgMzE", h.seen.tracestate().?);
}

test "a handshake-era request joins the caller's trace too" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.server.handleMessage(std.testing.io, std.testing.allocator,
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}
    );
    try h.server.handleMessage(std.testing.io, std.testing.allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");

    const reply = try h.call("{\"traceparent\":\"" ++ traceparent ++ "\"}");
    defer reply.deinit();
    const corr = correlationOf(reply);
    try std.testing.expectEqualStrings(caller_trace, corr.get("trace_id").?.string);
    try std.testing.expectEqualStrings("traceparent", corr.get("trace_source").?.string);
    try std.testing.expect(h.seen.traceparent != null);
    try std.testing.expect(h.seen.tracestate() == null);
}

test "a malformed traceparent is ignored with its tracestate" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    // Uppercase hex is not a valid traceparent; the server mints its own trace.
    const reply = try h.call(modernMeta(",\"traceparent\":\"00-0AF7651916CD43DD8448EB211C80319C-B7AD6B7169203331-01\",\"tracestate\":\"congo=t61rcWkgMzE\""));
    defer reply.deinit();
    const corr = correlationOf(reply);
    try std.testing.expectEqualStrings("zigars", corr.get("trace_source").?.string);
    try std.testing.expect(corr.get("parent_span_id").? == .null);
    try std.testing.expect(!std.mem.eql(u8, caller_trace, corr.get("trace_id").?.string));
    try std.testing.expect(h.seen.called);
    try std.testing.expect(h.seen.traceparent == null);

    // Not a string at all: also ignored.
    const numeric = try h.call(modernMeta(",\"traceparent\":42"));
    defer numeric.deinit();
    try std.testing.expectEqualStrings("zigars", correlationOf(numeric).get("trace_source").?.string);
}

test "a malformed tracestate is dropped while the traceparent stays" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const reply = try h.call(modernMeta(",\"traceparent\":\"" ++ traceparent ++ "\",\"tracestate\":\"Bad Key=1\",\"baggage\":\"not baggage\""));
    defer reply.deinit();
    const corr = correlationOf(reply);
    try std.testing.expectEqualStrings("traceparent", corr.get("trace_source").?.string);
    try std.testing.expectEqualStrings(caller_trace, corr.get("trace_id").?.string);
    try std.testing.expect(h.seen.traceparent != null);
    try std.testing.expect(h.seen.tracestate() == null);
}

test "a request without trace context keeps the generated correlation" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const reply = try h.call(modernMeta(""));
    defer reply.deinit();
    const corr = correlationOf(reply);
    try std.testing.expectEqualStrings("zigars", corr.get("trace_source").?.string);
    try std.testing.expect(corr.get("parent_span_id").? == .null);
    try std.testing.expect(h.seen.traceparent == null);
}
