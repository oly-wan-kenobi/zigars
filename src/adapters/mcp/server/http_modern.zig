//! Streamable HTTP rules for MCP 2026-07-28 messages ("Request Metadata",
//! "Server Validation", "Backward Compatibility").
//!
//! A POST body whose `params._meta` carries
//! `io.modelcontextprotocol/protocolVersion`, or whose `MCP-Protocol-Version`
//! header names 2026-07-28, is a 2026-07-28 message. It is served without a
//! session: no `Mcp-Session-Id` is required, a sent one is ignored, and none
//! is minted or echoed. `initialize` always opens a 2025-era session instead,
//! and everything else keeps the 2025-11-25 session rules.
//!
//! A 2026-07-28 request is checked in this order (the first failure answers):
//!
//! 1. `MCP-Protocol-Version`, when sent, must equal the body's
//!    `_meta` protocol version (else 400, `HeaderMismatch` -32020). A modern
//!    header on a body without that `_meta` key is a malformed request
//!    (400, -32602).
//! 2. A version zigars does not implement: 400 with the server's
//!    `UnsupportedProtocolVersionError` (-32022).
//! 3. Standard headers: `MCP-Protocol-Version` and `Mcp-Method` are required
//!    on every request and `Mcp-Name` on `tools/call`, `prompts/get` (the
//!    body's `params.name`), and `resources/read` (`params.uri`). Each must
//!    be present once, hold only visible ASCII, space, or tab, and equal the
//!    body value; `Mcp-Name` may use the `=?base64?...?=` form, decoded
//!    before the comparison. Any failure: 400, -32020.
//! 4. A malformed `_meta` envelope: 400 with the server's -32602.
//! 5. A method 2026-07-28 does not serve: 404 with the server's -32601.
//!
//! Everything else is dispatched and answered 200, including errors the
//! handlers produce, which stay in-band. Notifications skip the standard
//! header check and get 202, except one naming a version zigars does not
//! implement: it produces no response to carry the server's -32022, so it is
//! refused before dispatch with 400 and an id-less -32022 error listing the
//! supported versions ("Sending Messages": a notification the server cannot
//! accept gets an HTTP error status). Every rejection body is a JSON-RPC
//! error with the request id (null for a notification), a recognized modern
//! error, so a dual-era client that probes with a modern request stays
//! modern instead of falling back.
const std = @import("std");
const mcp = @import("mcp");

const era = @import("era.zig");
const http_policy = @import("http_policy.zig");

/// `Mcp-Name` value prefix of the Base64 form.
pub const base64_prefix = "=?base64?";
/// `Mcp-Name` value suffix of the Base64 form.
pub const base64_suffix = "?=";

/// A rejection answered before dispatch with HTTP 400.
pub const Rejection = struct {
    code: i32,
    message: []const u8,
    /// The requested version of an `UnsupportedProtocolVersionError`:
    /// `rejectionBody` adds its `data` (`supported` and `requested`).
    /// Borrowed from the body params.
    requested_version: ?[]const u8 = null,
};

/// How a POST body is served.
pub const Decision = union(enum) {
    /// No 2026-07-28 claim: the 2025-11-25 session rules apply.
    handshake,
    /// Dispatch outside any session and reply with this status.
    serve: std.http.Status,
    /// Reply 400 with this JSON-RPC error, without dispatching.
    reject: Rejection,
};

/// What the body says about itself.
pub const Body = struct {
    method: []const u8,
    params: ?std.json.Value,
    /// A request (with an id), not a notification.
    is_request: bool,
};

/// Decides how a JSON-RPC request or notification body is served (see the
/// module comment for the rules and their order).
pub fn decide(body: Body, headers: *const http_policy.RequestHeaders) Decision {
    if (body.is_request and std.mem.eql(u8, body.method, "initialize")) return .handshake;
    const version_header = &headers.protocol_version;
    const header_value = version_header.get();
    const body_version = protocolVersionValue(body.params) orelse {
        const header_modern = if (header_value) |value| era.modernVersion(value) != null else false;
        if (!header_modern) return .handshake;
        return reject(mcp.jsonrpc.ErrorCode.INVALID_PARAMS, "MCP-Protocol-Version names 2026-07-28, but params._meta[\"io.modelcontextprotocol/protocolVersion\"] is missing");
    };
    if (version_header.present) {
        if (!singleValid(version_header) or body_version != .string or !std.mem.eql(u8, header_value.?, body_version.string)) {
            return reject(era.header_mismatch_code, "Header mismatch: MCP-Protocol-Version does not match params._meta[\"io.modelcontextprotocol/protocolVersion\"]");
        }
    }
    const detection = era.detect(body.params);
    if (!body.is_request) {
        // Dispatching would answer nothing, so refuse it here, without an id.
        if (detection == .unsupported_version) return .{ .reject = .{
            .code = era.unsupported_protocol_version_code,
            .message = era.unsupported_version_message,
            .requested_version = detection.unsupported_version,
        } };
        return .{ .serve = .accepted };
    }
    if (detection == .unsupported_version) return .{ .serve = .bad_request };

    if (!version_header.present) return reject(era.header_mismatch_code, "Header mismatch: the MCP-Protocol-Version header is required");
    if (!headers.mcp_method.present) return reject(era.header_mismatch_code, "Header mismatch: the Mcp-Method header is required");
    if (!singleValid(&headers.mcp_method)) return reject(era.header_mismatch_code, "Header mismatch: Mcp-Method must be sent once, with visible ASCII characters only");
    if (!std.mem.eql(u8, headers.mcp_method.get().?, body.method)) return reject(era.header_mismatch_code, "Header mismatch: Mcp-Method does not match the request method");
    if (nameSource(body.method)) |field| {
        if (stringParam(body.params, field)) |body_name| {
            if (!headers.mcp_name.present) return reject(era.header_mismatch_code, nameMessage(field, .missing));
            if (!singleValid(&headers.mcp_name)) return reject(era.header_mismatch_code, nameMessage(field, .invalid));
            var decoded_buf: [http_policy.max_mcp_name_len]u8 = undefined;
            const header_name = decodeName(headers.mcp_name.get().?, &decoded_buf) orelse return reject(era.header_mismatch_code, nameMessage(field, .invalid));
            if (!std.mem.eql(u8, header_name, body_name)) return reject(era.header_mismatch_code, nameMessage(field, .mismatch));
        }
    }

    if (detection == .invalid) return .{ .serve = .bad_request };
    if (!era.servesModern(body.method)) return .{ .serve = .not_found };
    return .{ .serve = .ok };
}

/// The body field `Mcp-Name` mirrors for `method`, or null when the method
/// takes no `Mcp-Name`.
pub fn nameSource(method: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, method, "tools/call") or std.mem.eql(u8, method, "prompts/get")) return "name";
    if (std.mem.eql(u8, method, "resources/read")) return "uri";
    return null;
}

/// Decodes an `Mcp-Name` value: the `=?base64?<standard Base64>?=` form
/// yields the decoded bytes (in `buf`), any other value itself. Null when the
/// Base64 text is invalid or does not fit `buf`.
pub fn decodeName(value: []const u8, buf: []u8) ?[]const u8 {
    if (!(value.len >= base64_prefix.len + base64_suffix.len and std.mem.startsWith(u8, value, base64_prefix) and std.mem.endsWith(u8, value, base64_suffix))) return value;
    const encoded = value[base64_prefix.len .. value.len - base64_suffix.len];
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(encoded) catch return null;
    if (size > buf.len) return null;
    decoder.decode(buf[0..size], encoded) catch return null;
    return buf[0..size];
}

/// Whether a header value holds only visible ASCII, space, or tab.
pub fn validHeaderValue(value: []const u8) bool {
    for (value) |c| {
        if (c != '\t' and (c < 0x20 or c > 0x7E)) return false;
    }
    return true;
}

/// The JSON-RPC error body (with `id`, or `null` for a notification) of a
/// rejection. Owned by `allocator`.
pub fn rejectionBody(allocator: std.mem.Allocator, id: ?mcp.types.RequestId, rejection: Rejection) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const data: ?std.json.Value = if (rejection.requested_version) |requested| try era.unsupportedVersionData(arena.allocator(), requested) else null;
    return mcp.jsonrpc.serializeMessage(allocator, .{ .error_response = mcp.jsonrpc.createErrorResponse(id, rejection.code, rejection.message, data) });
}

const NameProblem = enum { missing, invalid, mismatch };

fn nameMessage(field: []const u8, problem: NameProblem) []const u8 {
    const uri = std.mem.eql(u8, field, "uri");
    return switch (problem) {
        .missing => if (uri) "Header mismatch: the Mcp-Name header (params.uri) is required" else "Header mismatch: the Mcp-Name header (params.name) is required",
        .invalid => "Header mismatch: Mcp-Name must be sent once, as visible ASCII or a valid =?base64?...?= value",
        .mismatch => if (uri) "Header mismatch: Mcp-Name does not match params.uri" else "Header mismatch: Mcp-Name does not match params.name",
    };
}

fn reject(code: i32, message: []const u8) Decision {
    return .{ .reject = .{ .code = code, .message = message } };
}

/// The header was sent once, fit its buffer, and holds valid characters.
fn singleValid(header: anytype) bool {
    if (header.repeated) return false;
    const value = header.get() orelse return false;
    return validHeaderValue(value);
}

/// `params._meta["io.modelcontextprotocol/protocolVersion"]`, any type.
fn protocolVersionValue(params: ?std.json.Value) ?std.json.Value {
    const value = params orelse return null;
    if (value != .object) return null;
    const meta = value.object.get("_meta") orelse return null;
    if (meta != .object) return null;
    return meta.object.get(era.meta_protocol_version);
}

fn stringParam(params: ?std.json.Value, field: []const u8) ?[]const u8 {
    const value = params orelse return null;
    if (value != .object) return null;
    const member = value.object.get(field) orelse return null;
    return if (member == .string) member.string else null;
}
