//! Pure request policy for the Streamable HTTP transport: loopback Host and
//! same-origin `Origin` checks (DNS-rebinding defense), the bearer-token
//! verdict (http_auth.zig), the JSON media-type gate, whether `Accept` admits
//! an SSE reply, `MCP-Protocol-Version` validation, and `Mcp-Session-Id`
//! shape rules,
//! plus collection of the MCP 2026-07-28 standard request headers
//! (`Mcp-Method`, `Mcp-Name`) that http_modern.zig validates. Nothing here
//! touches sockets or server state, so every rule is unit-testable.
const std = @import("std");
const http = std.http;
const mcp = @import("mcp");

const http_auth = @import("http_auth.zig");

/// Maximum accepted JSON-RPC POST body size; larger bodies get 413.
pub const max_body_size: usize = 4 * 1024 * 1024;

/// Longest `Mcp-Session-Id` value accepted from a client. Server-issued ids are
/// shorter; anything longer cannot name a session and is rejected as malformed.
pub const max_session_id_len: usize = 128;

/// Longest `MCP-Protocol-Version` value kept for validation (dates are 10 bytes).
pub const max_protocol_version_len: usize = 32;

/// Longest `Mcp-Method` value kept for validation; MCP method names are short.
pub const max_mcp_method_len: usize = 128;

/// Longest `Mcp-Name` value kept for validation: a tool or prompt name, or a
/// resource URI, possibly Base64-encoded.
pub const max_mcp_name_len: usize = 4096;

/// Protocol version assumed when a request omits `MCP-Protocol-Version`, as the
/// 2025-11-25 Streamable HTTP transport requires.
pub const default_protocol_version = "2025-03-26";

/// Fixed-capacity copy of one header value. Header slices point into the
/// connection's read buffer and are invalidated once the body is read, so the
/// values the exchange needs after that point are copied here first.
pub fn Copied(comptime capacity: usize) type {
    return struct {
        buf: [capacity]u8 = undefined,
        len: usize = 0,
        present: bool = false,
        /// The value was longer than `capacity`; `buf` holds nothing usable.
        overflow: bool = false,
        /// The header appeared more than once; only the first value is kept.
        repeated: bool = false,

        const Self = @This();

        /// Records `value`, keeping only the first occurrence of the header.
        pub fn set(self: *Self, value: []const u8) void {
            if (self.present) {
                self.repeated = true;
                return;
            }
            self.present = true;
            if (value.len > capacity) {
                self.overflow = true;
                return;
            }
            @memcpy(self.buf[0..value.len], value);
            self.len = value.len;
        }

        /// The copied value, or null when the header was absent or oversized.
        pub fn get(self: *const Self) ?[]const u8 {
            if (!self.present or self.overflow) return null;
            return self.buf[0..self.len];
        }
    };
}

/// Header facts the exchange needs, gathered in one pass before the body read.
pub const RequestHeaders = struct {
    /// Every `Host` header names a loopback host (vacuously true when absent).
    host_ok: bool = true,
    /// Every `Origin` header is this server's own origin (true when absent).
    origin_ok: bool = true,
    /// The `Authorization` check (always `ok` when authentication is disabled).
    auth: http_auth.Verdict = .missing,
    /// `Content-Type` is `application/json` (parameters such as charset allowed).
    json_content_type: bool = false,
    /// An `Accept` header lists `text/event-stream` (with a nonzero `q`): the
    /// reply may be an SSE stream.
    accepts_event_stream: bool = false,
    session_id: Copied(max_session_id_len) = .{},
    protocol_version: Copied(max_protocol_version_len) = .{},
    /// `Mcp-Method` (MCP 2026-07-28 standard request header).
    mcp_method: Copied(max_mcp_method_len) = .{},
    /// `Mcp-Name` (MCP 2026-07-28 standard request header).
    mcp_name: Copied(max_mcp_name_len) = .{},
};

/// Collects the policy-relevant headers of `request`. `port` is the port the
/// server listens on; a present `Origin` must name it. `auth` decides the
/// `Authorization` verdict, which is computed here because header values are
/// only valid until the body is read.
pub fn collect(request: *const http.Server.Request, port: u16, auth: *const http_auth.Auth) RequestHeaders {
    var headers: RequestHeaders = .{};
    var auth_check: http_auth.Check = .{ .auth = auth };
    var it = request.iterateHeaders();
    while (it.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "authorization")) {
            auth_check.add(header.value);
        } else if (std.ascii.eqlIgnoreCase(header.name, "host")) {
            if (!hostHeaderIsLoopback(header.value)) headers.host_ok = false;
        } else if (std.ascii.eqlIgnoreCase(header.name, "origin")) {
            if (!originMatchesServer(header.value, port)) headers.origin_ok = false;
        } else if (std.ascii.eqlIgnoreCase(header.name, "content-type")) {
            headers.json_content_type = isJsonContentType(header.value);
        } else if (std.ascii.eqlIgnoreCase(header.name, "accept")) {
            if (acceptsEventStream(header.value)) headers.accepts_event_stream = true;
        } else if (std.ascii.eqlIgnoreCase(header.name, "mcp-session-id")) {
            headers.session_id.set(header.value);
        } else if (std.ascii.eqlIgnoreCase(header.name, "mcp-protocol-version")) {
            headers.protocol_version.set(header.value);
        } else if (std.ascii.eqlIgnoreCase(header.name, "mcp-method")) {
            headers.mcp_method.set(header.value);
        } else if (std.ascii.eqlIgnoreCase(header.name, "mcp-name")) {
            headers.mcp_name.set(header.value);
        }
    }
    headers.auth = auth_check.verdict();
    return headers;
}

/// True when an `Origin` value is this server's own origin: scheme `http`, a
/// loopback host, and an explicit port equal to `port` (an absent port means 80).
/// A page served from any other local port, from a non-loopback host, or the
/// opaque `null` origin of sandboxed and file pages is a different origin.
pub fn originMatchesServer(origin: []const u8, port: u16) bool {
    const scheme = "http://";
    if (origin.len < scheme.len or !std.ascii.eqlIgnoreCase(origin[0..scheme.len], scheme)) return false;
    const authority = origin[scheme.len..];
    if (authority.len == 0 or std.mem.indexOfAny(u8, authority, "/?#@") != null) return false;
    const host = hostWithoutPort(authority);
    if (!isLoopbackHost(host)) return false;
    const rest = authority[host.len..];
    if (rest.len == 0) return port == 80;
    if (rest[0] != ':') return false;
    const origin_port = std.fmt.parseInt(u16, rest[1..], 10) catch return false;
    return origin_port == port;
}

/// True when a `Content-Type` value's media type is `application/json`,
/// ignoring case and any parameters after `;`.
pub fn isJsonContentType(value: []const u8) bool {
    const media_end = std.mem.indexOfScalar(u8, value, ';') orelse value.len;
    const media = std.mem.trim(u8, value[0..media_end], " \t");
    return std.ascii.eqlIgnoreCase(media, "application/json");
}

/// True when an `Accept` value lists `text/event-stream` with a nonzero
/// quality: `application/json, text/event-stream` (what MCP clients send)
/// qualifies; `*/*`, `text/*`, and `text/event-stream;q=0` do not, so a client
/// that does not name the media type keeps getting single JSON bodies.
pub fn acceptsEventStream(value: []const u8) bool {
    var ranges = std.mem.splitScalar(u8, value, ',');
    while (ranges.next()) |range| {
        var parts = std.mem.splitScalar(u8, range, ';');
        const media = std.mem.trim(u8, parts.first(), " \t");
        if (!std.ascii.eqlIgnoreCase(media, "text/event-stream")) continue;
        var acceptable = true;
        while (parts.next()) |param| {
            const trimmed = std.mem.trim(u8, param, " \t");
            if (trimmed.len < 2 or !std.ascii.eqlIgnoreCase(trimmed[0..2], "q=")) continue;
            acceptable = !qualityIsZero(std.mem.trim(u8, trimmed[2..], " \t"));
        }
        if (acceptable) return true;
    }
    return false;
}

/// Whether an HTTP quality value (`0`, `0.`, `0.0` ... `0.000`) is zero.
fn qualityIsZero(weight: []const u8) bool {
    if (weight.len == 0 or weight[0] != '0') return false;
    if (weight.len == 1) return true;
    if (weight[1] != '.') return false;
    for (weight[2..]) |c| {
        if (c != '0') return false;
    }
    return true;
}

/// True when `version` is a protocol revision this server negotiates.
pub fn protocolVersionSupported(version: []const u8) bool {
    for (mcp.protocol.SUPPORTED_VERSIONS) |supported| {
        if (std.mem.eql(u8, version, supported)) return true;
    }
    return false;
}

/// True when `value` can be a session id: 1 to `max_session_id_len` visible
/// ASCII characters (0x21-0x7E), as the transport specification requires.
pub fn sessionIdWellFormed(value: []const u8) bool {
    if (value.len == 0 or value.len > max_session_id_len) return false;
    for (value) |c| {
        if (c < 0x21 or c > 0x7E) return false;
    }
    return true;
}

/// True when a `Host`/authority value (`host[:port]`) names a loopback host.
pub fn hostHeaderIsLoopback(authority: []const u8) bool {
    return isLoopbackHost(hostWithoutPort(authority));
}

/// Strips an optional `:port` suffix from an authority, preserving bracketed
/// IPv6 literals (`[::1]:8080` -> `[::1]`).
pub fn hostWithoutPort(authority: []const u8) []const u8 {
    if (authority.len == 0) return authority;
    if (authority[0] == '[') {
        const close = std.mem.indexOfScalar(u8, authority, ']') orelse return authority;
        return authority[0 .. close + 1];
    }
    if (std.mem.lastIndexOfScalar(u8, authority, ':')) |idx| return authority[0..idx];
    return authority;
}

/// True only for loopback hosts the built-in HTTP transport may bind or accept.
pub fn isLoopbackHost(host: []const u8) bool {
    return std.mem.eql(u8, host, "127.0.0.1") or
        std.mem.eql(u8, host, "::1") or
        std.mem.eql(u8, host, "[::1]") or
        std.ascii.eqlIgnoreCase(host, "localhost");
}
