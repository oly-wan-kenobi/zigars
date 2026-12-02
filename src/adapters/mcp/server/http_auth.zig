//! Bearer-token check for the Streamable HTTP transport.
//!
//! Unless the server runs with `--http-no-auth`, every HTTP request must send
//! `Authorization: Bearer <token>` with the per-launch token (see
//! src/domain/http_auth.zig for where the token comes from). A request without
//! it gets 401 with `WWW-Authenticate: Bearer realm="zigars"`; a wrong,
//! malformed, or repeated credential gets the same status with
//! `error="invalid_token"` added (RFC 6750 section 3).
//!
//! The server keeps only the SHA-256 digest of the token. A presented token is
//! hashed and the two fixed-size digests are compared with
//! `std.crypto.timing_safe.eql`, so the comparison time does not depend on how
//! many leading characters of the secret a guess got right.
const std = @import("std");

const http_token = @import("../../../domain/http_auth.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;

/// Realm named in every challenge.
pub const realm = "zigars";

/// `WWW-Authenticate` value for a request that sent no bearer credential.
pub const challenge_missing = "Bearer realm=\"" ++ realm ++ "\"";
/// `WWW-Authenticate` value for a request whose bearer credential is wrong.
pub const challenge_invalid = "Bearer realm=\"" ++ realm ++ "\", error=\"invalid_token\"";

/// The token requests must present, held only as its SHA-256 digest.
pub const BearerToken = struct {
    digest: [Sha256.digest_length]u8,

    /// Digests `token`; the caller may wipe its copy afterwards.
    pub fn fromToken(token: []const u8) BearerToken {
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(token, &digest, .{});
        return .{ .digest = digest };
    }

    /// True when `presented` is the token. Constant-time in the secret: the
    /// presented value is hashed and the digests compared in fixed time.
    pub fn matches(self: *const BearerToken, presented: []const u8) bool {
        if (presented.len == 0 or presented.len > http_token.max_token_len) return false;
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(presented, &digest, .{});
        return std.crypto.timing_safe.eql([Sha256.digest_length]u8, digest, self.digest);
    }
};

/// Authentication the HTTP transport enforces.
pub const Auth = union(enum) {
    /// Every request must send `Authorization: Bearer <token>`.
    bearer: BearerToken,
    /// No check: `--http-no-auth`, or an in-process test that opts out.
    disabled,
};

/// Outcome of the check for one request.
pub const Verdict = enum {
    /// Authorized, or authentication is disabled.
    ok,
    /// No `Authorization` header, or one with a scheme other than Bearer.
    missing,
    /// A Bearer credential that is not the token, is malformed, or a
    /// repeated `Authorization` header.
    invalid,

    /// The `WWW-Authenticate` value of the 401 reply, or null when `ok`.
    pub fn challenge(self: Verdict) ?[]const u8 {
        return switch (self) {
            .ok => null,
            .missing => challenge_missing,
            .invalid => challenge_invalid,
        };
    }
};

/// Folds a request's `Authorization` headers into a verdict, one header at a
/// time, so the check runs while the headers are still in the read buffer.
pub const Check = struct {
    auth: *const Auth,
    count: usize = 0,
    first: Verdict = .missing,

    /// Records one `Authorization` header value.
    pub fn add(self: *Check, value: []const u8) void {
        self.count += 1;
        if (self.count > 1) return;
        self.first = switch (self.auth.*) {
            .disabled => .ok,
            .bearer => |*token| verdictFor(token, value),
        };
    }

    /// The verdict over every header added.
    pub fn verdict(self: *const Check) Verdict {
        return switch (self.auth.*) {
            .disabled => .ok,
            .bearer => if (self.count > 1) .invalid else self.first,
        };
    }
};

fn verdictFor(token: *const BearerToken, value: []const u8) Verdict {
    const credentials = bearerCredentials(value) orelse return .missing;
    return if (token.matches(credentials)) .ok else .invalid;
}

/// The credentials of an `Authorization` value that uses the Bearer scheme
/// (matched case-insensitively and followed by spaces), with surrounding
/// spaces removed; empty for a bare `Bearer`. Null for any other scheme.
pub fn bearerCredentials(value: []const u8) ?[]const u8 {
    const scheme = "Bearer";
    const trimmed = std.mem.trim(u8, value, " \t");
    if (trimmed.len < scheme.len or !std.ascii.eqlIgnoreCase(trimmed[0..scheme.len], scheme)) return null;
    const rest = trimmed[scheme.len..];
    if (rest.len == 0) return rest;
    if (rest[0] != ' ') return null;
    return std.mem.trimStart(u8, rest, " ");
}
