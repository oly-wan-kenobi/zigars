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

/// True when `head`, the raw bytes of one request head as `std.http.Server`
/// hands them over, has the line structure RFC 9112 requires: a request line
/// and zero or more `name: value` field lines, each ended by CRLF, closed by one
/// empty line that is also the end of the buffer.
///
/// std's `HeadParser` reports heads complete that do not have this shape (a
/// bare LF, a line without a colon, an empty line that is not the last), and
/// std's `HeaderIterator` then unwraps a failed `\r\n` search and aborts the
/// process. The exchange therefore runs this check before anything walks the
/// head, and answers 400 when it fails. Rejecting bare CR and LF also keeps one
/// peer-chosen field value from carrying a second, smuggled field line.
pub fn headWellFormed(head: []const u8) bool {
    const terminator = "\r\n\r\n";
    if (!std.mem.endsWith(u8, head, terminator)) return false;
    var lines = std.mem.splitSequence(u8, head[0 .. head.len - terminator.len], "\r\n");
    const request_line = lines.first();
    if (request_line.len == 0) return false;
    for (request_line) |c| {
        if (c < 0x20 or c == 0x7f) return false;
    }
    while (lines.next()) |line| {
        // An empty line here is a `\r\n\r\n` before the end of the buffer.
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return false;
        if (colon == 0) return false;
        for (line[0..colon]) |c| {
            if (!isFieldNameChar(c)) return false;
        }
        for (line[colon + 1 ..]) |c| {
            if (!isFieldValueChar(c)) return false;
        }
    }
    return true;
}

/// RFC 9110 `tchar`: the characters a field name may contain. Space and tab
/// are excluded, which also rejects obsolete line folding.
fn isFieldNameChar(c: u8) bool {
    return switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9' => true,
        '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
        else => false,
    };
}

/// RFC 9110 `field-vchar`, space, and tab. Control bytes (CR, LF, and NUL
/// among them) are never part of a field value.
fn isFieldValueChar(c: u8) bool {
    return c == '\t' or (c >= 0x20 and c != 0x7f);
}

/// One field line of a request head.
pub const HeaderField = struct {
    name: []const u8,
    /// The field value without surrounding spaces and tabs.
    value: []const u8,
};

/// Walks the field lines of a raw request head. Unlike std's `HeaderIterator`
/// it has no assertion to trip: on bytes that are not `headWellFormed` it stops
/// early instead of aborting.
pub const HeaderFields = struct {
    bytes: []const u8,
    index: usize,

    /// Starts after the request line of `head`.
    pub fn init(head: []const u8) HeaderFields {
        const request_line_end = std.mem.indexOf(u8, head, "\r\n") orelse return .{ .bytes = head, .index = head.len };
        return .{ .bytes = head, .index = request_line_end + 2 };
    }

    /// The next field, or null at the empty line that ends the head (and at
    /// the first line that is not a field).
    pub fn next(self: *HeaderFields) ?HeaderField {
        if (self.index >= self.bytes.len) return null;
        const rest = self.bytes[self.index..];
        const end = std.mem.indexOf(u8, rest, "\r\n") orelse return null;
        const line = rest[0..end];
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return null;
        self.index += end + 2;
        return .{ .name = line[0..colon], .value = std.mem.trim(u8, line[colon + 1 ..], " \t") };
    }
};

/// Header facts the exchange needs, gathered in one pass before the body read.
pub const RequestHeaders = struct {
    /// Exactly one `Host` header is present and it names a loopback host. A
    /// request without `Host`, or with two of them, is refused: the name the
    /// client was told to reach is the whole DNS-rebinding check.
    host_ok: bool = false,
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
/// only valid until the body is read. The caller has checked `headWellFormed`;
/// on other bytes the walk stops early rather than aborting.
pub fn collect(request: *const http.Server.Request, port: u16, auth: *const http_auth.Auth) RequestHeaders {
    var headers: RequestHeaders = .{};
    var auth_check: http_auth.Check = .{ .auth = auth };
    var host_count: usize = 0;
    var hosts_loopback = true;
    var it: HeaderFields = .init(request.head_buffer);
    while (it.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "authorization")) {
            auth_check.add(header.value);
        } else if (std.ascii.eqlIgnoreCase(header.name, "host")) {
            host_count += 1;
            if (!hostHeaderIsLoopback(header.value)) hosts_loopback = false;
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
    headers.host_ok = host_count == 1 and hosts_loopback;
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
    const authority = parseAuthority(origin[scheme.len..]) orelse return false;
    if (!isLoopbackHost(authority.host)) return false;
    return (authority.port orelse 80) == port;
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

/// True when a `Host`/authority value is exactly `host[:port]` with a loopback
/// host. Anything `parseAuthority` refuses is not loopback.
pub fn hostHeaderIsLoopback(authority: []const u8) bool {
    const parsed = parseAuthority(authority) orelse return false;
    return isLoopbackHost(parsed.host);
}

/// The two parts of an authority.
pub const Authority = struct {
    /// The host as written; a bracketed IPv6 literal keeps its brackets.
    host: []const u8,
    port: ?u16,
};

/// Splits an authority into host and port, accepting only `host`,
/// `host:digits`, `[v6]`, and `[v6]:digits`: the port is one to five decimal
/// digits that fit a `u16`, and nothing may follow a closing bracket except
/// `:digits`. Returns null for every other shape (an empty host or port, a
/// sign or separator in the port, a second colon, trailing bytes), so a value
/// such as `[::1]evil.example` or `127.0.0.1:x` is never judged by its prefix.
pub fn parseAuthority(authority: []const u8) ?Authority {
    if (authority.len == 0) return null;
    const host_end = if (authority[0] == '[')
        (std.mem.indexOfScalar(u8, authority, ']') orelse return null) + 1
    else
        std.mem.indexOfScalar(u8, authority, ':') orelse authority.len;
    const host = authority[0..host_end];
    if (host.len == 0) return null;
    for (host) |c| {
        // Visible ASCII only, and none of the URI delimiters that would start
        // userinfo, a path, a query, or a fragment.
        if (c <= 0x20 or c >= 0x7f) return null;
        if (std.mem.indexOfScalar(u8, "/?#@\\", c) != null) return null;
    }
    const rest = authority[host_end..];
    if (rest.len == 0) return .{ .host = host, .port = null };
    if (rest[0] != ':') return null;
    const digits = rest[1..];
    if (digits.len == 0 or digits.len > 5) return null;
    for (digits) |c| {
        if (!std.ascii.isDigit(c)) return null;
    }
    const port = std.fmt.parseInt(u16, digits, 10) catch return null;
    return .{ .host = host, .port = port };
}

/// True only for loopback hosts the built-in HTTP transport may bind or accept.
pub fn isLoopbackHost(host: []const u8) bool {
    return std.mem.eql(u8, host, "127.0.0.1") or
        std.mem.eql(u8, host, "::1") or
        std.mem.eql(u8, host, "[::1]") or
        std.ascii.eqlIgnoreCase(host, "localhost");
}
