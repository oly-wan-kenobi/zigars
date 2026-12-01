//! Pure multi round-trip request tests (MCP 2026-07-28): `requestState`
//! integrity (MAC, expiry, target), the envelope types, strict elicitation
//! answer classification, and how `resolve` issues, re-issues, answers, and
//! rejects input requests.
const std = @import("std");
const mrtr = @import("../../../../../adapters/mcp/server/mrtr.zig");

const key_a: [mrtr.key_len]u8 = @splat(0x11);
const key_b: [mrtr.key_len]u8 = @splat(0x22);
const now_ms: i64 = 1_800_000_000_000;

fn parse(text: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, std.testing.allocator, text, .{});
}

test "requestState verifies only under its key, target, and expiry" {
    const target = mrtr.targetDigest("tools/call", "zigars_patch_session_apply");
    const binding = mrtr.bindingDigest("confirm_apply", "session-1");
    var buf: [mrtr.encoded_state_len]u8 = undefined;
    const state = mrtr.encodeState(&buf, key_a, now_ms + 1000, target, binding);
    try std.testing.expectEqual(mrtr.encoded_state_len, state.len);

    switch (mrtr.verifyState(key_a, now_ms, target, state)) {
        .ok => |carried| try std.testing.expectEqualSlices(u8, &binding, &carried),
        .invalid => return error.TestUnexpectedResult,
    }
    // Another process (another key) did not issue it.
    try std.testing.expect(mrtr.verifyState(key_b, now_ms, target, state) == .invalid);
    // Expired.
    try std.testing.expect(mrtr.verifyState(key_a, now_ms + 1001, target, state) == .invalid);
    // Another tool.
    try std.testing.expect(mrtr.verifyState(key_a, now_ms, mrtr.targetDigest("tools/call", "zig_check"), state) == .invalid);
    // Any altered character fails the MAC or the encoding.
    var tampered: [mrtr.encoded_state_len]u8 = undefined;
    for (0..state.len) |index| {
        @memcpy(&tampered, state);
        tampered[index] = if (tampered[index] == 'A') 'B' else 'A';
        try std.testing.expect(mrtr.verifyState(key_a, now_ms, target, &tampered) == .invalid);
    }
    // Wrong length and non-base64 text.
    try std.testing.expect(mrtr.verifyState(key_a, now_ms, target, state[0 .. state.len - 1]) == .invalid);
    try std.testing.expect(mrtr.verifyState(key_a, now_ms, target, "") == .invalid);
    @memcpy(&tampered, state);
    tampered[0] = '!';
    try std.testing.expect(mrtr.verifyState(key_a, now_ms, target, &tampered) == .invalid);
}

test "the envelope requires an object of responses and a string state" {
    const ok = try parse("{\"inputResponses\":{\"confirm_apply\":{\"action\":\"accept\"}},\"requestState\":\"abc\"}");
    defer ok.deinit();
    const envelope = mrtr.parseEnvelope(ok.value).ok;
    try std.testing.expect(envelope.input_responses.?.get("confirm_apply") != null);
    try std.testing.expectEqualStrings("abc", envelope.request_state.?);

    const none = mrtr.parseEnvelope(null).ok;
    try std.testing.expect(none.input_responses == null and none.request_state == null);

    const bad_responses = try parse("{\"inputResponses\":[]}");
    defer bad_responses.deinit();
    try std.testing.expect(mrtr.parseEnvelope(bad_responses.value) == .invalid);
    const bad_state = try parse("{\"requestState\":7}");
    defer bad_state.deinit();
    try std.testing.expect(mrtr.parseEnvelope(bad_state.value) == .invalid);
}

test "elicitation answers need accept and a true confirm field" {
    const cases = [_]struct { json: []const u8, status: @TypeOf(mrtr.classifyElicitation(.null, null)) }{
        .{ .json = "{\"action\":\"accept\",\"content\":{\"confirm\":true}}", .status = .accepted },
        .{ .json = "{\"action\":\"accept\",\"content\":{\"confirm\":false}}", .status = .declined },
        .{ .json = "{\"action\":\"accept\",\"content\":{}}", .status = .malformed },
        .{ .json = "{\"action\":\"accept\"}", .status = .malformed },
        .{ .json = "{\"action\":\"accept\",\"content\":{\"confirm\":\"true\"}}", .status = .malformed },
        .{ .json = "{\"action\":\"decline\"}", .status = .declined },
        .{ .json = "{\"action\":\"cancel\"}", .status = .cancelled },
        // Only the schema's spellings count.
        .{ .json = "{\"action\":\"accepted\",\"content\":{\"confirm\":true}}", .status = .malformed },
        .{ .json = "{\"content\":{\"confirm\":true}}", .status = .malformed },
        .{ .json = "[]", .status = .malformed },
    };
    for (cases) |case| {
        const parsed = try parse(case.json);
        defer parsed.deinit();
        try std.testing.expectEqual(case.status, mrtr.classifyElicitation(parsed.value, "confirm"));
    }
    // Without a confirm field an accept is enough.
    const plain = try parse("{\"action\":\"accept\"}");
    defer plain.deinit();
    try std.testing.expectEqual(.accepted, mrtr.classifyElicitation(plain.value, null));
}

test "resolve asks, answers a verified retry, and rejects other arguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const target = mrtr.targetDigest("tools/call", "apply");
    const params = try parse("{\"mode\":\"form\",\"message\":\"Apply?\"}");
    defer params.deinit();
    const request: @import("../../../../../app/ports.zig").ProtocolRequest = .{
        .feature = .elicitation,
        .method = "elicitation/create",
        .params = params.value,
        .input_key = "confirm_apply",
        .binding = "session-1",
        .confirm_field = "confirm",
    };

    // First call: no state, so the input is requested.
    var first: mrtr.Exchange = .{ .target = target, .key = key_a, .now_ms = now_ms, .allocator = allocator };
    const asked = try mrtr.resolve(&first, allocator, request);
    try std.testing.expectEqual(.input_required, asked.status);
    const pending = first.outcome.input_required;
    try std.testing.expectEqualStrings("confirm_apply", pending.key);
    try std.testing.expectEqualStrings("elicitation/create", pending.method);
    try std.testing.expectEqualStrings("Apply?", pending.params.object.get("message").?.string);
    const result = try mrtr.inputRequiredValue(allocator, pending);
    try std.testing.expectEqualStrings("input_required", result.get("resultType").?.string);
    try std.testing.expect(result.get("inputRequests").?.object.get("confirm_apply") != null);

    // An unsolicited answer without state is ignored: the input is asked again.
    const answer = try parse("{\"confirm_apply\":{\"action\":\"accept\",\"content\":{\"confirm\":true}}}");
    defer answer.deinit();
    var unsolicited: mrtr.Exchange = .{ .target = target, .key = key_a, .now_ms = now_ms, .allocator = allocator, .input_responses = answer.value.object };
    try std.testing.expectEqual(.input_required, (try mrtr.resolve(&unsolicited, allocator, request)).status);

    // Retry with the verified state and the answer: accepted.
    const binding = switch (mrtr.verifyState(key_a, now_ms + 5, target, pending.request_state)) {
        .ok => |value| value,
        .invalid => return error.TestUnexpectedResult,
    };
    var retry: mrtr.Exchange = .{ .target = target, .key = key_a, .now_ms = now_ms + 5, .allocator = allocator, .input_responses = answer.value.object, .verified_binding = binding };
    const accepted = try mrtr.resolve(&retry, allocator, request);
    try std.testing.expectEqual(.accepted, accepted.status);
    try std.testing.expect(accepted.used);
    try std.testing.expect(retry.outcome == .none);

    // Verified state without the answer: asked again (state re-issued).
    var missing: mrtr.Exchange = .{ .target = target, .key = key_a, .now_ms = now_ms + 5, .allocator = allocator, .verified_binding = binding };
    try std.testing.expectEqual(.input_required, (try mrtr.resolve(&missing, allocator, request)).status);

    // The same state on different arguments is rejected.
    var other_args = request;
    other_args.binding = "session-2";
    var replay: mrtr.Exchange = .{ .target = target, .key = key_a, .now_ms = now_ms + 5, .allocator = allocator, .input_responses = answer.value.object, .verified_binding = binding };
    const replayed = try mrtr.resolve(&replay, allocator, other_args);
    try std.testing.expectEqual(.malformed, replayed.status);
    try std.testing.expect(replay.outcome == .rejected);

    // No key (no secure randomness): fail closed.
    var keyless: mrtr.Exchange = .{ .target = target, .key = null, .now_ms = now_ms, .allocator = allocator };
    const failed = try mrtr.resolve(&keyless, allocator, request);
    try std.testing.expectEqual(.malformed, failed.status);
    try std.testing.expect(keyless.outcome == .none);
}

test "form elicitation support follows the declared modes" {
    try std.testing.expect(!mrtr.supportsFormElicitation(.{}));
    try std.testing.expect(mrtr.supportsFormElicitation(.{ .elicitation = .{} }));
    try std.testing.expect(mrtr.supportsFormElicitation(.{ .elicitation = .{ .form = .{} } }));
    try std.testing.expect(mrtr.supportsFormElicitation(.{ .elicitation = .{ .form = .{}, .url = .{} } }));
    try std.testing.expect(!mrtr.supportsFormElicitation(.{ .elicitation = .{ .url = .{} } }));
}
