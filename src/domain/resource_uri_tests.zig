//! Pins file-resource URI parsing: the raw and percent-encoded path spellings
//! decode to the same path, the selector is split at the last literal slash,
//! and malformed or NUL-producing escapes are rejected.
const std = @import("std");
const resource_uri = @import("resource_uri.zig");

test "file resource URI accepts raw and percent-encoded path spellings" {
    const allocator = std.testing.allocator;

    const raw = try resource_uri.parseFileResourceUri(allocator, "zigars://file/src/main.zig/imports");
    defer raw.deinit(allocator);
    try std.testing.expectEqualStrings("src/main.zig", raw.path);
    try std.testing.expectEqualStrings("imports", raw.kind);

    // RFC 6570 simple expansion of {path} encodes "/" as %2F.
    const encoded = try resource_uri.parseFileResourceUri(allocator, "zigars://file/src%2Fmain.zig/imports");
    defer encoded.deinit(allocator);
    try std.testing.expectEqualStrings("src/main.zig", encoded.path);
    try std.testing.expectEqualStrings("imports", encoded.kind);

    // Lowercase hex, mixed encoded and literal separators, and encoded spaces.
    const mixed = try resource_uri.parseFileResourceUri(allocator, "zigars://file/src%2fnested/my%20file.zig/symbols");
    defer mixed.deinit(allocator);
    try std.testing.expectEqualStrings("src/nested/my file.zig", mixed.path);
    try std.testing.expectEqualStrings("symbols", mixed.kind);

    // A literal percent sign arrives as %25 and is decoded exactly once.
    const percent = try resource_uri.parseFileResourceUri(allocator, "zigars://file/100%25.zig/diagnostics");
    defer percent.deinit(allocator);
    try std.testing.expectEqualStrings("100%.zig", percent.path);

    const double = try resource_uri.parseFileResourceUri(allocator, "zigars://file/a%252Fb.zig/imports");
    defer double.deinit(allocator);
    try std.testing.expectEqualStrings("a%2Fb.zig", double.path);
}

test "file resource URI rejects malformed shapes and escapes" {
    const allocator = std.testing.allocator;

    try std.testing.expectError(error.NotFileResource, resource_uri.parseFileResourceUri(allocator, "zigars://jobs"));
    try std.testing.expectError(error.InvalidResourceUri, resource_uri.parseFileResourceUri(allocator, "zigars://file/no-mode"));
    try std.testing.expectError(error.InvalidResourceUri, resource_uri.parseFileResourceUri(allocator, "zigars://file//imports"));
    try std.testing.expectError(error.InvalidResourceUri, resource_uri.parseFileResourceUri(allocator, "zigars://file/src/main.zig/"));
    // An encoded separator is never a selector boundary.
    try std.testing.expectError(error.InvalidResourceUri, resource_uri.parseFileResourceUri(allocator, "zigars://file/src%2Fmain.zig%2Fimports"));
    // Malformed escapes: truncated, non-hex, and a bare trailing percent.
    try std.testing.expectError(error.InvalidResourceUri, resource_uri.parseFileResourceUri(allocator, "zigars://file/src%2/imports"));
    try std.testing.expectError(error.InvalidResourceUri, resource_uri.parseFileResourceUri(allocator, "zigars://file/src%G1main.zig/imports"));
    try std.testing.expectError(error.InvalidResourceUri, resource_uri.parseFileResourceUri(allocator, "zigars://file/main.zig%/imports"));
    // NUL, decoded or literal, would truncate the path at the OS boundary.
    try std.testing.expectError(error.InvalidResourceUri, resource_uri.parseFileResourceUri(allocator, "zigars://file/main.zig%00.txt/imports"));
    try std.testing.expectError(error.InvalidResourceUri, resource_uri.parseFileResourceUri(allocator, "zigars://file/main\x00.zig/imports"));
}

test "percent decoding keeps traversal for the sandbox to reject" {
    // Decoding is not a security boundary: an encoded traversal decodes
    // verbatim and is left for the workspace sandbox to refuse.
    const allocator = std.testing.allocator;
    const traversal = try resource_uri.parseFileResourceUri(allocator, "zigars://file/..%2F..%2Fetc%2Fpasswd/imports");
    defer traversal.deinit(allocator);
    try std.testing.expectEqualStrings("../../etc/passwd", traversal.path);

    const plain = try resource_uri.percentDecode(allocator, "plain.zig");
    defer allocator.free(plain);
    try std.testing.expectEqualStrings("plain.zig", plain);
    try std.testing.expectError(error.InvalidPercentEncoding, resource_uri.percentDecode(allocator, "%"));
    try std.testing.expectError(error.InvalidPercentEncoding, resource_uri.percentDecode(allocator, "%0"));
}

test "percent decoding reports allocation failure without leaking" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, resource_uri.parseFileResourceUri(failing.allocator(), "zigars://file/src%2Fmain.zig/imports"));
}
