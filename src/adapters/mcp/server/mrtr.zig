//! Multi round-trip requests (MCP 2026-07-28, "Multi Round-Trip Requests").
//!
//! A 2026-07-28 request never receives a server-to-client request. When a
//! tool needs the client (zigars asks for one thing: elicitation of a patch
//! apply confirmation), the `tools/call` is answered with an
//! `InputRequiredResult` instead:
//!
//!     {"resultType":"input_required",
//!      "inputRequests":{"<key>":{"method":"elicitation/create","params":{...}}},
//!      "requestState":"<opaque>"}
//!
//! and the client retries the same call with `params.inputResponses`
//! (`{"<key>": <ElicitResult>}`) and the `requestState` echoed back.
//!
//! The server keeps nothing between the two requests: `requestState` carries
//! what the retry must match, integrity-protected with HMAC-SHA256 under a
//! per-process random key. It binds the method and tool name, a digest of the
//! input key with the tool's salient arguments (for a patch apply: session
//! id, edited files and content digests, expected preimages), and an expiry.
//! A retry whose state fails verification, has expired, names another tool,
//! or comes with different arguments is rejected (-32602). Only an answer
//! that arrives with verified state counts; an unsolicited `inputResponses`
//! entry is ignored and the input is requested again. Replays within the
//! expiry repeat the same confirmed operation; a patch apply is additionally
//! guarded by its expected preimages, which no longer match once applied.
const std = @import("std");
const mcp = @import("mcp");

const app_ports = @import("../../../app/ports.zig");
const mcp_result = @import("../result.zig");

const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// `resultType` of an `InputRequiredResult`.
pub const result_type = "input_required";

/// How long a client may take to answer an input request and retry: long
/// enough for a person to read and confirm a prompt, short enough to bound
/// replays.
pub const state_ttl_ms: i64 = 10 * 60 * 1000;

/// Length of the per-process HMAC key.
pub const key_len: usize = Hmac.key_length;

const digest_len: usize = Sha256.digest_length;
const state_version: u8 = 1;
/// version, expiry (ms, big endian), target digest, binding digest.
const payload_len: usize = 1 + 8 + digest_len + digest_len;
const state_len: usize = payload_len + Hmac.mac_length;
const encoder = std.base64.url_safe_no_pad.Encoder;
const decoder = std.base64.url_safe_no_pad.Decoder;

/// Length of an encoded `requestState`.
pub const encoded_state_len: usize = encoder.calcSize(state_len);

/// The input zigars is waiting for, returned instead of the tool result.
pub const InputRequired = struct {
    key: []const u8,
    method: []const u8,
    params: std.json.Value,
    request_state: []const u8,
};

/// How the request ends once the tool returns.
pub const Outcome = union(enum) {
    /// The tool result is the answer.
    none,
    /// Answer with an `InputRequiredResult`.
    input_required: InputRequired,
    /// Answer with invalid params: the verified state was issued for
    /// different arguments.
    rejected: []const u8,
};

/// MRTR state of one 2026-07-28 `tools/call`, owned by the call's frame and
/// reachable from its active request while the tool runs.
pub const Exchange = struct {
    /// `params.inputResponses`, borrowed from the request params.
    input_responses: ?std.json.ObjectMap = null,
    /// Binding digest carried by a verified `params.requestState`.
    verified_binding: ?[digest_len]u8 = null,
    /// Digest of the method and tool name this call targets.
    target: [digest_len]u8,
    /// Per-process key (see `Server.mrtrKey`); null when no secure randomness
    /// was available, in which case no input can be requested.
    key: ?[key_len]u8,
    /// Wall-clock milliseconds when the call started.
    now_ms: i64,
    /// Owns `outcome` data until the response is sent.
    allocator: std.mem.Allocator,
    outcome: Outcome = .none,
};

/// The MRTR members of request params, borrowed.
pub const Envelope = struct {
    input_responses: ?std.json.ObjectMap = null,
    request_state: ?[]const u8 = null,
};

/// Reads `inputResponses` (an object) and `requestState` (a string) from
/// request params. Returns the invalid-params message when either has the
/// wrong type.
pub fn parseEnvelope(params: ?std.json.Value) union(enum) { ok: Envelope, invalid: []const u8 } {
    const value = params orelse return .{ .ok = .{} };
    if (value != .object) return .{ .ok = .{} };
    var envelope: Envelope = .{};
    if (value.object.get("inputResponses")) |responses| {
        if (responses != .object) return .{ .invalid = "inputResponses must be an object of input responses keyed like the inputRequests they answer" };
        envelope.input_responses = responses.object;
    }
    if (value.object.get("requestState")) |state| {
        if (state != .string) return .{ .invalid = "requestState must be the string from the InputRequiredResult, echoed unchanged" };
        envelope.request_state = state.string;
    }
    return .{ .ok = envelope };
}

/// Digest naming the request a state belongs to: method and tool (or
/// prompt, or resource) name.
pub fn targetDigest(method: []const u8, name: []const u8) [digest_len]u8 {
    var hash = Sha256.init(.{});
    hash.update(method);
    hash.update(&.{0});
    hash.update(name);
    var out: [digest_len]u8 = undefined;
    hash.final(&out);
    return out;
}

/// Digest of an input key with the arguments it answers for.
pub fn bindingDigest(input_key: []const u8, binding: []const u8) [digest_len]u8 {
    var hash = Sha256.init(.{});
    hash.update(input_key);
    hash.update(&.{0});
    hash.update(binding);
    var out: [digest_len]u8 = undefined;
    hash.final(&out);
    return out;
}

/// Encodes an integrity-protected `requestState` into `out`.
pub fn encodeState(out: *[encoded_state_len]u8, key: [key_len]u8, expires_ms: i64, target: [digest_len]u8, binding: [digest_len]u8) []const u8 {
    var raw: [state_len]u8 = undefined;
    raw[0] = state_version;
    std.mem.writeInt(i64, raw[1..9], expires_ms, .big);
    @memcpy(raw[9 .. 9 + digest_len], &target);
    @memcpy(raw[9 + digest_len .. payload_len], &binding);
    Hmac.create(raw[payload_len..state_len], raw[0..payload_len], &key);
    return encoder.encode(out, &raw);
}

/// Result of checking a `requestState` a client sent.
pub const StateCheck = union(enum) {
    /// The binding digest it carries.
    ok: [digest_len]u8,
    /// Why it was refused (the invalid-params message).
    invalid: []const u8,
};

/// Verifies `encoded` against `key`: shape, MAC (constant time), expiry
/// against `now_ms`, and that it was issued for `target`.
pub fn verifyState(key: [key_len]u8, now_ms: i64, target: [digest_len]u8, encoded: []const u8) StateCheck {
    const malformed: StateCheck = .{ .invalid = "requestState failed verification: it was not issued by this server process or was altered" };
    if (encoded.len != encoded_state_len) return malformed;
    var raw: [state_len]u8 = undefined;
    decoder.decode(&raw, encoded) catch return malformed;
    var expected_mac: [Hmac.mac_length]u8 = undefined;
    Hmac.create(&expected_mac, raw[0..payload_len], &key);
    if (!std.crypto.timing_safe.eql([Hmac.mac_length]u8, expected_mac, raw[payload_len..state_len].*)) return malformed;
    if (raw[0] != state_version) return malformed;
    const expires_ms = std.mem.readInt(i64, raw[1..9], .big);
    if (now_ms > expires_ms) return .{ .invalid = "requestState expired; call the tool again without inputResponses or requestState" };
    if (!std.crypto.timing_safe.eql([digest_len]u8, target, raw[9 .. 9 + digest_len].*)) {
        return .{ .invalid = "requestState was issued for a different tool; retry only the request that returned it" };
    }
    return .{ .ok = raw[9 + digest_len .. payload_len].* };
}

/// Classifies an elicitation answer (`ElicitResult`) strictly: `action`
/// must be `accept`, `decline`, or `cancel`; with `confirm_field`, an accept
/// counts only when `content[confirm_field]` is true (false declines,
/// anything else is malformed).
pub fn classifyElicitation(answer: std.json.Value, confirm_field: ?[]const u8) app_ports.ProtocolResponseStatus {
    if (answer != .object) return .malformed;
    const action = answer.object.get("action") orelse return .malformed;
    if (action != .string) return .malformed;
    if (std.mem.eql(u8, action.string, "decline")) return .declined;
    if (std.mem.eql(u8, action.string, "cancel")) return .cancelled;
    if (!std.mem.eql(u8, action.string, "accept")) return .malformed;
    const field = confirm_field orelse return .accepted;
    const content = answer.object.get("content") orelse return .malformed;
    if (content != .object) return .malformed;
    const confirm = content.object.get(field) orelse return .malformed;
    if (confirm != .bool) return .malformed;
    return if (confirm.bool) .accepted else .declined;
}

/// Reason text for a classified answer.
fn answerReason(status: app_ports.ProtocolResponseStatus) []const u8 {
    return switch (status) {
        .accepted => "",
        .declined => "the client declined the input request",
        .cancelled => "the client cancelled the input request",
        else => "the client's input response did not match the requested schema",
    };
}

/// Answers a tool's protocol helper request during a 2026-07-28 call: the
/// verified answer from `inputResponses`, or (when there is none yet) a
/// pending `InputRequiredResult` recorded in `exchange.outcome` and status
/// `input_required`. The caller has already checked that the client declared
/// the feature. Answers are cloned into `allocator`.
pub fn resolve(exchange: *Exchange, allocator: std.mem.Allocator, request: app_ports.ProtocolRequest) !app_ports.ProtocolResponse {
    const binding = bindingDigest(request.input_key, request.binding);
    if (exchange.verified_binding) |verified| {
        if (!std.crypto.timing_safe.eql([digest_len]u8, verified, binding)) {
            exchange.outcome = .{ .rejected = "requestState was issued for different arguments; call the tool again without inputResponses or requestState" };
            return .{
                .supported = true,
                .used = false,
                .status = .malformed,
                .unavailable_reason = "requestState does not match this call's arguments",
            };
        }
        if (exchange.input_responses) |responses| {
            if (responses.get(request.input_key)) |answer| {
                const status = switch (request.feature) {
                    .elicitation => classifyElicitation(answer, request.confirm_field),
                };
                return .{
                    .supported = true,
                    .used = status == .accepted,
                    .status = status,
                    .result = try mcp_result.cloneValue(allocator, answer),
                    .owns_result = true,
                    .unavailable_reason = answerReason(status),
                };
            }
        }
    }
    if (exchange.outcome == .input_required) return inputRequiredResponse();
    const key = exchange.key orelse return .{
        .supported = true,
        .used = false,
        .status = .malformed,
        .unavailable_reason = "no secure randomness was available to protect requestState, so no input could be requested",
    };
    var state_buf: [encoded_state_len]u8 = undefined;
    const state = encodeState(&state_buf, key, exchange.now_ms +| state_ttl_ms, exchange.target, binding);
    exchange.outcome = .{ .input_required = .{
        .key = try exchange.allocator.dupe(u8, request.input_key),
        .method = try exchange.allocator.dupe(u8, request.method),
        .params = try mcp_result.cloneValue(exchange.allocator, request.params),
        .request_state = try exchange.allocator.dupe(u8, state),
    } };
    return inputRequiredResponse();
}

fn inputRequiredResponse() app_ports.ProtocolResponse {
    return .{
        .supported = true,
        .used = false,
        .status = .input_required,
        .unavailable_reason = "answered with an input_required result; the client retries with inputResponses and requestState",
    };
}

/// Builds the `InputRequiredResult` object for `pending` (containers in
/// `allocator`, an arena; strings borrowed).
pub fn inputRequiredValue(allocator: std.mem.Allocator, pending: InputRequired) !std.json.ObjectMap {
    var request: std.json.ObjectMap = .empty;
    try request.put(allocator, "method", .{ .string = pending.method });
    try request.put(allocator, "params", pending.params);
    var requests: std.json.ObjectMap = .empty;
    try requests.put(allocator, pending.key, .{ .object = request });
    var result: std.json.ObjectMap = .empty;
    try result.put(allocator, "resultType", .{ .string = result_type });
    try result.put(allocator, "inputRequests", .{ .object = requests });
    try result.put(allocator, "requestState", .{ .string = pending.request_state });
    return result;
}

/// Whether the client declared form-mode elicitation for this request: an
/// `elicitation` capability with `form`, or empty (which means form).
pub fn supportsFormElicitation(capabilities: mcp.types.ClientCapabilities) bool {
    const elicitation = capabilities.elicitation orelse return false;
    return elicitation.form != null or elicitation.url == null;
}
