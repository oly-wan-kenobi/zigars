//! Pure policy for the HTTP transport's per-launch bearer token.
//!
//! Every HTTP request must send `Authorization: Bearer <token>`. By default
//! the server generates the token at startup from 32 random bytes, written as
//! 64 lowercase hex characters to a 0600 file under the zigars cache
//! directory (`http-<port>.token`). `--http-token-file <path>` supplies the
//! token instead, and `--http-no-auth` turns the check off for local testing.
//!
//! The rules here (token syntax, token-file contents, the generated file
//! name) never touch the file system; bootstrap reads and writes the files.
const std = @import("std");

/// Startup flag naming a file whose contents are the bearer token.
pub const token_file_flag = "--http-token-file";
/// Startup flag that serves HTTP without the bearer-token check.
pub const no_auth_flag = "--http-no-auth";

/// Random bytes behind a generated token.
pub const generated_token_bytes: usize = 32;
/// Length of a generated token: the random bytes as lowercase hex.
pub const generated_token_len: usize = generated_token_bytes * 2;

/// Shortest token accepted from `--http-token-file` (128 bits of hex).
pub const min_token_len: usize = 32;
/// Longest token accepted from `--http-token-file` or an `Authorization` header.
pub const max_token_len: usize = 512;
/// Largest `--http-token-file` read: the token plus surrounding whitespace.
pub const max_token_file_bytes: usize = 4096;

/// Why a token is unusable.
pub const TokenError = error{
    /// The token file holds no token (empty or whitespace only).
    EmptyHttpToken,
    /// Shorter than `min_token_len`.
    HttpTokenTooShort,
    /// Longer than `max_token_len`.
    HttpTokenTooLong,
    /// A character outside the RFC 6750 `b64token` alphabet (letters, digits,
    /// `-._~+/`, then trailing `=` padding), such as a space or a second line.
    InvalidHttpTokenCharacter,
};

/// Renders `bytes` as a generated token (lowercase hex).
pub fn tokenFromRandom(bytes: [generated_token_bytes]u8) [generated_token_len]u8 {
    return std.fmt.bytesToHex(bytes, .lower);
}

/// Checks that `token` can travel as an RFC 6750 bearer credential and is
/// long enough to resist guessing.
pub fn validateToken(token: []const u8) TokenError!void {
    if (token.len == 0) return error.EmptyHttpToken;
    if (token.len > max_token_len) return error.HttpTokenTooLong;
    if (!isB64Token(token)) return error.InvalidHttpTokenCharacter;
    if (token.len < min_token_len) return error.HttpTokenTooShort;
}

/// The token held in a token file: its contents without surrounding ASCII
/// whitespace (a trailing newline is common), validated by `validateToken`.
/// The result borrows `contents`.
pub fn tokenFromFileContents(contents: []const u8) TokenError![]const u8 {
    const token = std.mem.trim(u8, contents, " \t\r\n");
    try validateToken(token);
    return token;
}

/// True when `value` matches the RFC 6750 `b64token` production:
/// 1*( ALPHA / DIGIT / "-" / "." / "_" / "~" / "+" / "/" ) *"=".
pub fn isB64Token(value: []const u8) bool {
    var end = value.len;
    while (end > 0 and value[end - 1] == '=') end -= 1;
    if (end == 0) return false;
    for (value[0..end]) |c| {
        const ok = std.ascii.isAlphanumeric(c) or switch (c) {
            '-', '.', '_', '~', '+', '/' => true,
            else => false,
        };
        if (!ok) return false;
    }
    return true;
}

/// Longest generated token file name (`http-65535.token`).
pub const max_token_file_name_len = "http-65535.token".len;

/// Name of the generated token file for a server on `port`, placed directly
/// in the zigars cache directory. One file per port, so servers for the same
/// workspace on different ports keep separate tokens.
pub fn tokenFileName(buffer: *[max_token_file_name_len]u8, port: u16) []const u8 {
    return std.fmt.bufPrint(buffer, "http-{d}.token", .{port}) catch unreachable;
}

/// Where a bearer token came from.
pub const TokenSource = enum {
    /// Generated at startup and written to the cache directory.
    generated,
    /// Read from `--http-token-file`.
    file,

    /// Stable name used in the trust manifest.
    pub fn text(self: TokenSource) []const u8 {
        return @tagName(self);
    }
};
