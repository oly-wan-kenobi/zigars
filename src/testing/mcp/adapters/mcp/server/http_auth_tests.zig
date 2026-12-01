//! Pins the HTTP bearer-token check: Bearer credential parsing, digest
//! matching, the per-request verdict over repeated headers, and challenges.
const std = @import("std");

const subject = @import("../../../../../adapters/mcp/server/http_auth.zig");

const token = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

test "bearer credentials are parsed case-insensitively and other schemes are ignored" {
    try std.testing.expectEqualStrings("abc", subject.bearerCredentials("Bearer abc").?);
    try std.testing.expectEqualStrings("abc", subject.bearerCredentials("bearer   abc ").?);
    try std.testing.expectEqualStrings("abc", subject.bearerCredentials(" BEARER abc").?);
    try std.testing.expectEqualStrings("", subject.bearerCredentials("Bearer").?);
    try std.testing.expectEqualStrings("", subject.bearerCredentials("Bearer   ").?);
    try std.testing.expect(subject.bearerCredentials("Basic dXNlcjpwYXNz") == null);
    try std.testing.expect(subject.bearerCredentials("Bearerabc") == null);
    try std.testing.expect(subject.bearerCredentials("Bear") == null);
    try std.testing.expect(subject.bearerCredentials("") == null);
}

test "only the exact token matches its digest" {
    const bearer: subject.BearerToken = .fromToken(token);
    try std.testing.expect(bearer.matches(token));
    try std.testing.expect(!bearer.matches(token[0..63]));
    try std.testing.expect(!bearer.matches(token ++ "0"));
    try std.testing.expect(!bearer.matches(""));
    try std.testing.expect(!bearer.matches(&@as([513]u8, @splat('x'))));
    var upper: [token.len]u8 = undefined;
    _ = std.ascii.upperString(&upper, token);
    try std.testing.expect(!bearer.matches(&upper));
}

test "the verdict covers every Authorization header of a request" {
    const auth: subject.Auth = .{ .bearer = .fromToken(token) };
    {
        const check: subject.Check = .{ .auth = &auth };
        try std.testing.expectEqual(subject.Verdict.missing, check.verdict());
    }
    {
        var check: subject.Check = .{ .auth = &auth };
        check.add("Bearer " ++ token);
        try std.testing.expectEqual(subject.Verdict.ok, check.verdict());
        check.add("Bearer " ++ token);
        try std.testing.expectEqual(subject.Verdict.invalid, check.verdict());
    }
    {
        var check: subject.Check = .{ .auth = &auth };
        check.add("Bearer nope");
        try std.testing.expectEqual(subject.Verdict.invalid, check.verdict());
    }
    {
        var check: subject.Check = .{ .auth = &auth };
        check.add("Basic abc");
        try std.testing.expectEqual(subject.Verdict.missing, check.verdict());
    }
    const disabled: subject.Auth = .disabled;
    {
        var check: subject.Check = .{ .auth = &disabled };
        try std.testing.expectEqual(subject.Verdict.ok, check.verdict());
        check.add("Bearer anything");
        check.add("Bearer twice");
        try std.testing.expectEqual(subject.Verdict.ok, check.verdict());
    }
}

test "challenges follow RFC 6750" {
    try std.testing.expect(subject.Verdict.ok.challenge() == null);
    try std.testing.expectEqualStrings("Bearer realm=\"zigars\"", subject.Verdict.missing.challenge().?);
    try std.testing.expectEqualStrings("Bearer realm=\"zigars\", error=\"invalid_token\"", subject.Verdict.invalid.challenge().?);
}
