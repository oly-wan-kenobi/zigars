//! Multi round-trip requests through the server (MCP 2026-07-28). Pins: a
//! 2026-07-28 `tools/call` whose tool asks for elicitation is answered with
//! an `InputRequiredResult` (stamped, with correlation `_meta`) and no tool
//! effect; the retry with `inputResponses` and the echoed `requestState`
//! hands the tool the answer; tampered, foreign, or argument-mismatched
//! state is invalid params; a request that did not declare form elicitation
//! gets the fallback; and a 2025-era session ignores the MRTR members.

const std = @import("std");
const mcp = @import("mcp");
const server_mod = @import("../../adapters/mcp/server.zig");

const Server = server_mod.Server;

/// Send-only transport keeping the last frame the server wrote.
const CaptureTransport = struct {
    last: ?[]u8 = null,
    count: usize = 0,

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
        self.count += 1;
    }

    fn receive(_: *anyopaque, _: std.Io, _: std.mem.Allocator) mcp.transport.Transport.ReceiveError!?[]const u8 {
        return error.EndOfStream;
    }

    fn close(_: *anyopaque) void {}
};

/// Counts the applies a tool actually performed.
const Effects = struct {
    applied: usize = 0,
};

/// Asks the client to confirm an "apply" bound to `arguments.session` and
/// reports the protocol status; counts an apply only when accepted.
fn confirmTool(user_data: ?*anyopaque, server: *Server, io: std.Io, allocator: std.mem.Allocator, arguments: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    const effects: *Effects = @ptrCast(@alignCast(user_data.?));
    const session = mcp.tools.getString(arguments, "session") orelse "session-1";
    const params = std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"mode":"form","message":"Apply?","requestedSchema":{"type":"object","properties":{"confirm":{"type":"boolean"}},"required":["confirm"]}}
    , .{}) catch return error.OutOfMemory;
    const response = server.requestClientProtocol(io, allocator, .{
        .feature = .elicitation,
        .method = "elicitation/create",
        .params = params,
        .timeout_ms = 50,
        .input_key = "confirm_apply",
        .binding = session,
        .confirm_field = "confirm",
    }) catch return error.OutOfMemory;
    if (response.status == .accepted) effects.applied += 1;
    const text = std.fmt.allocPrint(allocator, "status:{s}", .{@tagName(response.status)}) catch return error.OutOfMemory;
    const content = allocator.alloc(mcp.types.ContentBlock, 1) catch return error.OutOfMemory;
    content[0] = .{ .text = .{ .text = text } };
    return .{ .content = content };
}

const Harness = struct {
    server: Server,
    capture: CaptureTransport = .{},
    effects: Effects = .{},

    fn init(self: *Harness) !void {
        self.* = .{ .server = Server.init(std.testing.allocator, .{ .name = "mrtr-server", .version = "1" }) };
        errdefer self.server.deinit();
        try self.server.addTool(.{ .name = "apply", .handler = confirmTool, .user_data = &self.effects });
        try self.server.addTool(.{ .name = "other", .handler = confirmTool, .user_data = &self.effects });
        self.server.transport = self.capture.transport();
    }

    fn deinit(self: *Harness) void {
        self.server.deinit();
        self.capture.deinit();
    }

    /// Sends `frame` and returns the reply, parsed.
    fn exchange(self: *Harness, frame: []const u8) !std.json.Parsed(std.json.Value) {
        const before = self.capture.count;
        try self.server.handleMessage(std.testing.io, std.testing.allocator, frame);
        if (self.capture.count == before) return error.TestExpectedEqual;
        return std.json.parseFromSlice(std.json.Value, std.testing.allocator, self.capture.last.?, .{});
    }

    /// A 2026-07-28 `tools/call` of `tool` with `capabilities` declared and
    /// `extra` appended to its params.
    fn call(self: *Harness, tool: []const u8, session: []const u8, capabilities: []const u8, extra: []const u8) !std.json.Parsed(std.json.Value) {
        const frame = try std.fmt.allocPrint(std.testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{{\"name\":\"{s}\",\"arguments\":{{\"session\":\"{s}\"}},\"_meta\":{{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{s}}}{s}}}}}", .{ tool, session, capabilities, extra });
        defer std.testing.allocator.free(frame);
        return self.exchange(frame);
    }

    /// Calls `apply` until it returns an input request; returns its state.
    fn requestState(self: *Harness, out: []u8) ![]const u8 {
        const asked = try self.call("apply", "session-1", elicitation_caps, "");
        defer asked.deinit();
        const state = result(asked).get("requestState").?.string;
        @memcpy(out[0..state.len], state);
        return out[0..state.len];
    }
};

const elicitation_caps = "{\"elicitation\":{}}";
const accept_confirm = "{\"confirm_apply\":{\"action\":\"accept\",\"content\":{\"confirm\":true}}}";

fn result(parsed: std.json.Parsed(std.json.Value)) std.json.ObjectMap {
    return parsed.value.object.get("result").?.object;
}

fn toolText(parsed: std.json.Parsed(std.json.Value)) []const u8 {
    return result(parsed).get("content").?.array.items[0].object.get("text").?.string;
}

fn errorCode(parsed: std.json.Parsed(std.json.Value)) i64 {
    return parsed.value.object.get("error").?.object.get("code").?.integer;
}

fn retryExtra(buf: []u8, state: []const u8, responses: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buf, ",\"inputResponses\":{s},\"requestState\":\"{s}\"", .{ responses, state });
}

test "a modern call that needs confirmation returns input_required without applying" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const reply = try h.call("apply", "session-1", elicitation_caps, "");
    defer reply.deinit();
    const obj = result(reply);
    try std.testing.expectEqualStrings("input_required", obj.get("resultType").?.string);
    try std.testing.expect(obj.get("content") == null);
    const input = obj.get("inputRequests").?.object.get("confirm_apply").?.object;
    try std.testing.expectEqualStrings("elicitation/create", input.get("method").?.string);
    const params = input.get("params").?.object;
    try std.testing.expectEqualStrings("form", params.get("mode").?.string);
    try std.testing.expectEqualStrings("Apply?", params.get("message").?.string);
    try std.testing.expect(params.get("requestedSchema") != null);
    try std.testing.expect(obj.get("requestState").?.string.len > 0);
    const meta = obj.get("_meta").?.object;
    try std.testing.expect(meta.get("io.modelcontextprotocol/serverInfo") != null);
    try std.testing.expect(meta.get("dev.zigars/correlation") != null);
    try std.testing.expectEqual(@as(usize, 0), h.effects.applied);
}

test "the retry with an accepting answer and the echoed state applies once" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var state_buf: [256]u8 = undefined;
    const state = try h.requestState(&state_buf);

    var extra_buf: [512]u8 = undefined;
    const accepted = try h.call("apply", "session-1", elicitation_caps, try retryExtra(&extra_buf, state, accept_confirm));
    defer accepted.deinit();
    try std.testing.expectEqualStrings("complete", result(accepted).get("resultType").?.string);
    try std.testing.expectEqualStrings("status:accepted", toolText(accepted));
    try std.testing.expectEqual(@as(usize, 1), h.effects.applied);

    // Declining, cancelling, or confirm:false does not apply.
    const answers = [_]struct { json: []const u8, text: []const u8 }{
        .{ .json = "{\"confirm_apply\":{\"action\":\"decline\"}}", .text = "status:declined" },
        .{ .json = "{\"confirm_apply\":{\"action\":\"cancel\"}}", .text = "status:cancelled" },
        .{ .json = "{\"confirm_apply\":{\"action\":\"accept\",\"content\":{\"confirm\":false}}}", .text = "status:declined" },
        .{ .json = "{\"confirm_apply\":{\"action\":\"accept\"}}", .text = "status:malformed" },
    };
    for (answers) |answer| {
        const reply = try h.call("apply", "session-1", elicitation_caps, try retryExtra(&extra_buf, state, answer.json));
        defer reply.deinit();
        try std.testing.expectEqualStrings("complete", result(reply).get("resultType").?.string);
        try std.testing.expectEqualStrings(answer.text, toolText(reply));
    }
    try std.testing.expectEqual(@as(usize, 1), h.effects.applied);

    // Verified state without the answer: asked again.
    const again = try h.call("apply", "session-1", elicitation_caps, try retryExtra(&extra_buf, state, "{}"));
    defer again.deinit();
    try std.testing.expectEqualStrings("input_required", result(again).get("resultType").?.string);
}

test "unsolicited answers without requestState never apply" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const reply = try h.call("apply", "session-1", elicitation_caps, ",\"inputResponses\":" ++ accept_confirm);
    defer reply.deinit();
    try std.testing.expectEqualStrings("input_required", result(reply).get("resultType").?.string);
    try std.testing.expectEqual(@as(usize, 0), h.effects.applied);
}

test "tampered, foreign, and mismatched requestState is invalid params" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var state_buf: [256]u8 = undefined;
    const state = try h.requestState(&state_buf);
    var extra_buf: [512]u8 = undefined;

    // One altered character.
    var tampered_buf: [256]u8 = undefined;
    const tampered = tampered_buf[0..state.len];
    @memcpy(tampered, state);
    tampered[10] = if (tampered[10] == 'A') 'B' else 'A';
    const altered = try h.call("apply", "session-1", elicitation_caps, try retryExtra(&extra_buf, tampered, accept_confirm));
    defer altered.deinit();
    try std.testing.expectEqual(@as(i64, -32602), errorCode(altered));

    // Issued for another tool.
    const foreign = try h.call("other", "session-1", elicitation_caps, try retryExtra(&extra_buf, state, accept_confirm));
    defer foreign.deinit();
    try std.testing.expectEqual(@as(i64, -32602), errorCode(foreign));

    // Same tool, different arguments: the confirmation does not transfer.
    const mismatched = try h.call("apply", "session-2", elicitation_caps, try retryExtra(&extra_buf, state, accept_confirm));
    defer mismatched.deinit();
    try std.testing.expectEqual(@as(i64, -32602), errorCode(mismatched));

    // Wrong member types.
    const bad_responses = try h.call("apply", "session-1", elicitation_caps, ",\"inputResponses\":[]");
    defer bad_responses.deinit();
    try std.testing.expectEqual(@as(i64, -32602), errorCode(bad_responses));
    const bad_state = try h.call("apply", "session-1", elicitation_caps, ",\"requestState\":5");
    defer bad_state.deinit();
    try std.testing.expectEqual(@as(i64, -32602), errorCode(bad_state));

    try std.testing.expectEqual(@as(usize, 0), h.effects.applied);
}

test "a modern request without form elicitation takes the fallback" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const undeclared = try h.call("apply", "session-1", "{}", "");
    defer undeclared.deinit();
    try std.testing.expectEqualStrings("complete", result(undeclared).get("resultType").?.string);
    try std.testing.expectEqualStrings("status:unsupported", toolText(undeclared));

    const url_only = try h.call("apply", "session-1", "{\"elicitation\":{\"url\":{}}}", "");
    defer url_only.deinit();
    try std.testing.expectEqualStrings("status:unsupported", toolText(url_only));
}

test "a 2025-era session ignores inputResponses and requestState" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const init_reply = try h.exchange(
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}
    );
    init_reply.deinit();
    try h.server.handleMessage(std.testing.io, std.testing.allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");

    const reply = try h.exchange("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"apply\",\"arguments\":{},\"inputResponses\":" ++ accept_confirm ++ ",\"requestState\":\"forged\"}}");
    defer reply.deinit();
    const obj = result(reply);
    try std.testing.expect(obj.get("resultType") == null);
    // No elicitation capability in this session: the deterministic fallback.
    try std.testing.expectEqualStrings("status:unsupported", toolText(reply));
    try std.testing.expectEqual(@as(usize, 0), h.effects.applied);
}

test "a 2025-era HTTP session that declares elicitation takes the fallback" {
    const initialize_with_elicitation =
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{"elicitation":{"form":{}}},"clientInfo":{"name":"t","version":"1"}}}
    ;
    const call_apply = "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"apply\",\"arguments\":{}}}";

    // Over stdio the declared feature is used: elicitation/create goes out
    // and, with no reply before the transport closes, the call reports timeout.
    {
        var h: Harness = undefined;
        try h.init();
        defer h.deinit();
        const init_reply = try h.exchange(initialize_with_elicitation);
        init_reply.deinit();
        try h.server.handleMessage(std.testing.io, std.testing.allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");
        const before = h.capture.count;
        const reply = try h.exchange(call_apply);
        defer reply.deinit();
        try std.testing.expectEqualStrings("status:timeout", toolText(reply));
        try std.testing.expectEqual(before + 2, h.capture.count);
    }

    // The HTTP transport answers each POST with one JSON body and drops
    // server-to-client requests, so the same session gets the deterministic
    // fallback at once: no elicitation/create is written and nothing waits.
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    h.server.transport_name = "http";
    const init_reply = try h.exchange(initialize_with_elicitation);
    init_reply.deinit();
    try h.server.handleMessage(std.testing.io, std.testing.allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");
    try std.testing.expect(h.server.client_capabilities.?.elicitation != null);
    const before = h.capture.count;
    const reply = try h.exchange(call_apply);
    defer reply.deinit();
    try std.testing.expectEqualStrings("status:unsupported", toolText(reply));
    try std.testing.expectEqual(before + 1, h.capture.count);
    try std.testing.expectEqual(@as(usize, 0), h.server.pending_requests.count());
    try std.testing.expectEqual(@as(usize, 0), h.effects.applied);
}
