//! Pins the HTTP transport request policy (MEDIUM-3 and Streamable HTTP
//! 2025-11-25): non-loopback binds are refused without explicit opt-in, Host
//! must be loopback, a present Origin must be this server's own origin (scheme,
//! loopback host, and port), the JSON media type gate, protocol-version
//! validation, and session-id shape rules.

const std = @import("std");
const http = std.http;

const http_runner = @import("../../../../../adapters/mcp/server/http_runner.zig");
const http_policy = @import("../../../../../adapters/mcp/server/http_policy.zig");
const http_auth = @import("../../../../../adapters/mcp/server/http_auth.zig");

/// Most header tests run with authentication off.
const no_auth: http_auth.Auth = .disabled;

const TestAccess = http_runner.TestAccess;

test "non-loopback bind is refused without explicit opt-in (MEDIUM-3)" {
    // 0.0.0.0 / public IPs are non-loopback; without the opt-in the bind is
    // refused (serve returns error.NonLoopbackBindRefused before any socket).
    try std.testing.expect(http_runner.bindRefused(.{ .auth = .disabled, .host = "0.0.0.0", .port = 8080 }));
    try std.testing.expect(http_runner.bindRefused(.{ .auth = .disabled, .host = "203.0.113.5", .port = 8080 }));
    // The explicit opt-in allows the non-loopback bind.
    try std.testing.expect(!http_runner.bindRefused(.{ .auth = .disabled, .host = "0.0.0.0", .port = 8080, .allow_non_loopback_bind = true }));
    // Loopback hosts are never refused, with or without the opt-in.
    try std.testing.expect(!http_runner.bindRefused(.{ .auth = .disabled, .host = "127.0.0.1", .port = 8080 }));
    try std.testing.expect(!http_runner.bindRefused(.{ .auth = .disabled, .host = "localhost", .port = 8080 }));
    try std.testing.expect(!http_runner.bindRefused(.{ .auth = .disabled, .host = "::1", .port = 8080 }));
    // localhost resolves to the loopback IPv4 literal for binding.
    try std.testing.expectEqualStrings("127.0.0.1", http_runner.bindHostFor(.{ .auth = .disabled, .host = "localhost" }));
    try std.testing.expectEqualStrings("0.0.0.0", http_runner.bindHostFor(.{ .auth = .disabled, .host = "0.0.0.0" }));
}

test "loopback host classification covers ipv4 ipv6 and localhost" {
    try std.testing.expect(TestAccess.isLoopbackHost("127.0.0.1"));
    try std.testing.expect(TestAccess.isLoopbackHost("::1"));
    try std.testing.expect(TestAccess.isLoopbackHost("[::1]"));
    try std.testing.expect(TestAccess.isLoopbackHost("localhost"));
    try std.testing.expect(TestAccess.isLoopbackHost("LOCALHOST"));
    try std.testing.expect(!TestAccess.isLoopbackHost("0.0.0.0"));
    try std.testing.expect(!TestAccess.isLoopbackHost("192.168.1.10"));
    try std.testing.expect(!TestAccess.isLoopbackHost("evil.example.com"));
}

test "host parsing strips ports and keeps bracketed ipv6 literals" {
    try std.testing.expectEqualStrings("127.0.0.1", TestAccess.hostWithoutPort("127.0.0.1:8080"));
    try std.testing.expectEqualStrings("[::1]", TestAccess.hostWithoutPort("[::1]:8080"));
    try std.testing.expectEqualStrings("localhost", TestAccess.hostWithoutPort("localhost"));

    try std.testing.expect(TestAccess.hostHeaderIsLoopback("127.0.0.1:8080"));
    try std.testing.expect(TestAccess.hostHeaderIsLoopback("localhost:8080"));
    try std.testing.expect(!TestAccess.hostHeaderIsLoopback("attacker.example.com:8080"));
}

test "origin must be this server's own http origin" {
    // Same scheme, loopback host, and the server's port: allowed.
    try std.testing.expect(TestAccess.originMatchesServer("http://127.0.0.1:8080", 8080));
    try std.testing.expect(TestAccess.originMatchesServer("http://localhost:8080", 8080));
    try std.testing.expect(TestAccess.originMatchesServer("http://[::1]:8080", 8080));
    try std.testing.expect(TestAccess.originMatchesServer("HTTP://LOCALHOST:8080", 8080));
    // A page served from another local port (a dev server) is another origin.
    try std.testing.expect(!TestAccess.originMatchesServer("http://localhost:5173", 8080));
    // No port means 80.
    try std.testing.expect(!TestAccess.originMatchesServer("http://localhost", 8080));
    try std.testing.expect(TestAccess.originMatchesServer("http://localhost", 80));
    // Other schemes, hosts, the opaque origin, and malformed values.
    try std.testing.expect(!TestAccess.originMatchesServer("https://localhost:8080", 8080));
    try std.testing.expect(!TestAccess.originMatchesServer("http://attacker.example.com:8080", 8080));
    try std.testing.expect(!TestAccess.originMatchesServer("null", 8080));
    try std.testing.expect(!TestAccess.originMatchesServer("http://localhost:8080/path", 8080));
    try std.testing.expect(!TestAccess.originMatchesServer("http://user@localhost:8080", 8080));
    try std.testing.expect(!TestAccess.originMatchesServer("http://localhost:80800", 8080));
    try std.testing.expect(!TestAccess.originMatchesServer("http://localhost:", 8080));
    try std.testing.expect(!TestAccess.originMatchesServer("http://", 8080));
}

test "content type gate accepts only application/json" {
    try std.testing.expect(http_policy.isJsonContentType("application/json"));
    try std.testing.expect(http_policy.isJsonContentType("Application/JSON"));
    try std.testing.expect(http_policy.isJsonContentType("application/json; charset=utf-8"));
    try std.testing.expect(!http_policy.isJsonContentType("text/plain"));
    try std.testing.expect(!http_policy.isJsonContentType("application/x-www-form-urlencoded"));
    try std.testing.expect(!http_policy.isJsonContentType("multipart/form-data; boundary=x"));
    try std.testing.expect(!http_policy.isJsonContentType("application/jsonp"));
    try std.testing.expect(!http_policy.isJsonContentType(""));
}

test "protocol version header must name a supported revision" {
    try std.testing.expect(http_policy.protocolVersionSupported("2025-11-25"));
    try std.testing.expect(http_policy.protocolVersionSupported("2025-06-18"));
    try std.testing.expect(http_policy.protocolVersionSupported(http_policy.default_protocol_version));
    try std.testing.expect(!http_policy.protocolVersionSupported("1900-01-01"));
    try std.testing.expect(!http_policy.protocolVersionSupported(""));
    try std.testing.expect(!http_policy.protocolVersionSupported("2025-11-25 "));
}

test "session ids must be visible ascii within the length bound" {
    try std.testing.expect(http_policy.sessionIdWellFormed("abc123"));
    try std.testing.expect(http_policy.sessionIdWellFormed("!~"));
    try std.testing.expect(!http_policy.sessionIdWellFormed(""));
    try std.testing.expect(!http_policy.sessionIdWellFormed("has space"));
    try std.testing.expect(!http_policy.sessionIdWellFormed("tab\there"));
    try std.testing.expect(!http_policy.sessionIdWellFormed("caf\xc3\xa9"));
    const too_long: [http_policy.max_session_id_len + 1]u8 = @splat('a');
    try std.testing.expect(!http_policy.sessionIdWellFormed(&too_long));
}

/// Builds a `Request` over fixed header bytes, mirroring std's own
/// `iterateHeaders` test harness, so header collection can be exercised
/// without a live socket.
fn requestFromHeadBytes(server: *http.Server, head_bytes: []const u8) http.Server.Request {
    return .{
        .server = server,
        .head = undefined,
        .head_buffer = @constCast(head_bytes),
    };
}

fn receivedHeadServer() http.Server {
    return .{
        .reader = .{
            .in = undefined,
            .state = .received_head,
            .interface = undefined,
            .max_head_len = 4096,
            .side = .request,
        },
        .out = undefined,
    };
}

test "header collection applies the Host and Origin gate (DNS rebinding)" {
    var server = receivedHeadServer();

    // No Origin, loopback Host: allowed (non-browser MCP host clients).
    {
        const request = requestFromHeadBytes(&server, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:8080\r\n\r\n");
        const headers = http_policy.collect(&request, 8080, &no_auth);
        try std.testing.expect(headers.host_ok and headers.origin_ok);
    }
    // Same-origin page on the server's port: allowed.
    {
        const request = requestFromHeadBytes(&server, "POST /mcp HTTP/1.1\r\nHost: localhost:8080\r\nOrigin: http://localhost:8080\r\n\r\n");
        const headers = http_policy.collect(&request, 8080, &no_auth);
        try std.testing.expect(headers.host_ok and headers.origin_ok);
    }
    // A local dev server page on another port: rejected on Origin.
    {
        const request = requestFromHeadBytes(&server, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nOrigin: http://localhost:5173\r\n\r\n");
        try std.testing.expect(!http_policy.collect(&request, 8080, &no_auth).origin_ok);
    }
    // Cross-origin (attacker page rebinding to loopback): rejected on Origin.
    {
        const request = requestFromHeadBytes(&server, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nOrigin: http://attacker.example.com\r\n\r\n");
        try std.testing.expect(!http_policy.collect(&request, 8080, &no_auth).origin_ok);
    }
    // Rebound Host header (non-loopback): rejected on Host.
    {
        const request = requestFromHeadBytes(&server, "POST /mcp HTTP/1.1\r\nHost: attacker.example.com\r\n\r\n");
        try std.testing.expect(!http_policy.collect(&request, 8080, &no_auth).host_ok);
    }
    // No headers at all: nothing to reject, but no JSON media type either.
    {
        const request = requestFromHeadBytes(&server, "POST /mcp HTTP/1.1\r\n\r\n");
        const headers = http_policy.collect(&request, 8080, &no_auth);
        try std.testing.expect(headers.host_ok and headers.origin_ok);
        try std.testing.expect(!headers.json_content_type);
    }
}

test "header collection copies session and protocol version values" {
    var server = receivedHeadServer();
    {
        const request = requestFromHeadBytes(&server, "POST / HTTP/1.1\r\nContent-Type: application/json\r\nmcp-session-id: abc\r\nMCP-Protocol-Version: 2025-11-25\r\nMcp-Session-Id: second\r\n\r\n");
        const headers = http_policy.collect(&request, 8080, &no_auth);
        try std.testing.expect(headers.json_content_type);
        // The first occurrence wins.
        try std.testing.expectEqualStrings("abc", headers.session_id.get().?);
        try std.testing.expectEqualStrings("2025-11-25", headers.protocol_version.get().?);
    }
    {
        const long_id = "Mcp-Session-Id: " ++ @as([http_policy.max_session_id_len + 1]u8, @splat('x'));
        const request = requestFromHeadBytes(&server, "POST / HTTP/1.1\r\n" ++ long_id ++ "\r\n\r\n");
        const headers = http_policy.collect(&request, 8080, &no_auth);
        try std.testing.expect(headers.session_id.present);
        try std.testing.expect(headers.session_id.get() == null);
        try std.testing.expect(!headers.protocol_version.present);
    }
}

test "header collection folds Authorization headers into the bearer verdict" {
    var server = receivedHeadServer();
    const token = "0123456789abcdef0123456789abcdef";
    const auth: http_auth.Auth = .{ .bearer = .fromToken(token) };
    {
        const request = requestFromHeadBytes(&server, "POST / HTTP/1.1\r\nHost: 127.0.0.1:8080\r\n\r\n");
        try std.testing.expectEqual(http_auth.Verdict.missing, http_policy.collect(&request, 8080, &auth).auth);
        try std.testing.expectEqual(http_auth.Verdict.ok, http_policy.collect(&request, 8080, &no_auth).auth);
    }
    {
        const request = requestFromHeadBytes(&server, "POST / HTTP/1.1\r\nAUTHORIZATION: Bearer " ++ token ++ "\r\n\r\n");
        try std.testing.expectEqual(http_auth.Verdict.ok, http_policy.collect(&request, 8080, &auth).auth);
    }
    {
        const request = requestFromHeadBytes(&server, "POST / HTTP/1.1\r\nAuthorization: Bearer wrong\r\n\r\n");
        try std.testing.expectEqual(http_auth.Verdict.invalid, http_policy.collect(&request, 8080, &auth).auth);
    }
    {
        const request = requestFromHeadBytes(&server, "POST / HTTP/1.1\r\nAuthorization: Bearer " ++ token ++ "\r\nAuthorization: Bearer " ++ token ++ "\r\n\r\n");
        try std.testing.expectEqual(http_auth.Verdict.invalid, http_policy.collect(&request, 8080, &auth).auth);
    }
}
