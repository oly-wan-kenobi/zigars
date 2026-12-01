//! Pins the bearer-token syntax, token-file parsing, and generated file name.
const std = @import("std");
const subject = @import("http_auth.zig");

test "generated tokens are 64 lowercase hex characters that validate" {
    var bytes: [subject.generated_token_bytes]u8 = undefined;
    for (&bytes, 0..) |*byte, index| byte.* = @intCast((index * 7 + 0xA0) & 0xff);
    const token = subject.tokenFromRandom(bytes);
    try std.testing.expectEqual(@as(usize, 64), token.len);
    for (token) |c| try std.testing.expect(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'));
    try subject.validateToken(&token);
    try std.testing.expectEqualStrings("a0a7aeb5", token[0..8]);
}

test "token validation enforces the b64token alphabet and length bounds" {
    try subject.validateToken("abcdefghijklmnopqrstuvwxyz0123456789");
    try subject.validateToken("AZaz09-._~+/AZaz09-._~+/AZaz09-._==");
    try std.testing.expectError(error.EmptyHttpToken, subject.validateToken(""));
    try std.testing.expectError(error.HttpTokenTooShort, subject.validateToken("abc123"));
    try std.testing.expectError(error.InvalidHttpTokenCharacter, subject.validateToken("abcdefghijklmnop qrstuvwxyz0123456789"));
    try std.testing.expectError(error.InvalidHttpTokenCharacter, subject.validateToken("abcdefghijklmnopqrstuvwxyz0123456789\nsecond"));
    try std.testing.expectError(error.InvalidHttpTokenCharacter, subject.validateToken("abcdefghijklmnopqrstuvwxyz\"0123456789"));
    // Padding is only allowed at the end, and padding alone is no token.
    try std.testing.expectError(error.InvalidHttpTokenCharacter, subject.validateToken("abcdefghijklmnop=qrstuvwxyz0123456789"));
    try std.testing.expectError(error.InvalidHttpTokenCharacter, subject.validateToken(&@as([40]u8, @splat('='))));
    const long: [subject.max_token_len + 1]u8 = @splat('a');
    try std.testing.expectError(error.HttpTokenTooLong, subject.validateToken(&long));
    try subject.validateToken(long[0..subject.max_token_len]);
}

test "token files may carry surrounding whitespace but one token only" {
    const token = "0123456789abcdef0123456789abcdef";
    try std.testing.expectEqualStrings(token, try subject.tokenFromFileContents(token ++ "\n"));
    try std.testing.expectEqualStrings(token, try subject.tokenFromFileContents("  " ++ token ++ "\r\n\n"));
    try std.testing.expectError(error.EmptyHttpToken, subject.tokenFromFileContents(" \n\t\r\n"));
    try std.testing.expectError(error.InvalidHttpTokenCharacter, subject.tokenFromFileContents(token ++ "\n" ++ token ++ "\n"));
}

test "isB64Token follows RFC 6750" {
    try std.testing.expect(subject.isB64Token("a"));
    try std.testing.expect(subject.isB64Token("a=="));
    try std.testing.expect(!subject.isB64Token(""));
    try std.testing.expect(!subject.isB64Token("a b"));
    try std.testing.expect(!subject.isB64Token("a,b"));
    try std.testing.expect(!subject.isB64Token("\xc3\xa9"));
}

test "generated token file names are per port" {
    var buffer: [subject.max_token_file_name_len]u8 = undefined;
    try std.testing.expectEqualStrings("http-8080.token", subject.tokenFileName(&buffer, 8080));
    try std.testing.expectEqualStrings("http-65535.token", subject.tokenFileName(&buffer, 65535));
    try std.testing.expectEqualStrings("http-1.token", subject.tokenFileName(&buffer, 1));
}

test "token sources have stable names" {
    try std.testing.expectEqualStrings("generated", subject.TokenSource.generated.text());
    try std.testing.expectEqualStrings("file", subject.TokenSource.file.text());
}
