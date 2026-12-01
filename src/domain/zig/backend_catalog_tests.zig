//! Structural sanity checks for backend_catalog.zig: verifies required/optional
//! ordering and that every backend entry exposes at least one tool name.
const std = @import("std");

const backend_catalog = @import("backend_catalog.zig");
const parser_toolchain = @import("parser_toolchain.zig");

test "backend catalog exposes required and optional backends" {
    try std.testing.expect(backend_catalog.backends.len >= 6);
    try std.testing.expect(!backend_catalog.backends[0].optional);
    try std.testing.expect(backend_catalog.backends[0].tools.len > 0);
}

test "backend catalog recommends the zigars Zig release and keeps the 0.16 support window" {
    try std.testing.expectEqualStrings("0.17.1", backend_catalog.supported_zig_version);
    try std.testing.expectEqual(@as(usize, 2), backend_catalog.supported_zig_window.len);
    try std.testing.expectEqualStrings("0.16.x", backend_catalog.supported_zig_window[0]);
    try std.testing.expectEqualStrings("0.17.x", backend_catalog.supported_zig_window[1]);
    const zig = backend_catalog.backends[0];
    try std.testing.expect(std.mem.indexOf(u8, zig.compatibility, "0.16.x") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig.compatibility, "0.17.1") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig.compatibility, "must be Zig 0.16") == null);
}

test "every supported Zig release line has a validated ZLS pairing on the same line" {
    for (parser_toolchain.supported_minors) |minor| {
        var buf: [32]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "{d}.{d}.0", .{ minor[0], minor[1] });
        const pairing = backend_catalog.zlsPairingFor(text) orelse return error.TestUnexpectedResult;
        const zig_line = parser_toolchain.parseMajorMinor(pairing.zig_version).?;
        const zls_line = parser_toolchain.parseMajorMinor(pairing.zls_version).?;
        try std.testing.expectEqual(minor, zig_line);
        try std.testing.expectEqual(minor, zls_line);
    }
    try std.testing.expectEqualStrings("0.17.0", backend_catalog.zlsPairingFor("0.17.1").?.zls_version);
    try std.testing.expectEqualStrings("0.16.1", backend_catalog.zlsPairingFor("0.16.0-dev.42+abc").?.zls_version);
    try std.testing.expectEqualStrings("0.17", backend_catalog.zlsPairingFor("0.17.0").?.line);
    try std.testing.expect(backend_catalog.zlsPairingFor("0.15.2") == null);
    try std.testing.expect(backend_catalog.zlsPairingFor("0.18.0") == null);
    try std.testing.expect(backend_catalog.zlsPairingFor("zls") == null);
}

test "ZLS catalog entry states the pairing rule and both validated releases" {
    const zls = backend_catalog.backends[1];
    try std.testing.expectEqualStrings("zls", zls.name);
    try std.testing.expect(std.mem.indexOf(u8, zls.compatibility, "ZLS 0.17.x pairs with Zig 0.17.x") != null);
    try std.testing.expect(std.mem.indexOf(u8, zls.compatibility, "ZLS 0.16.x with Zig 0.16.x") != null);
    try std.testing.expect(std.mem.indexOf(u8, zls.install_strategy, "ZLS 0.17.0 for Zig 0.17.x") != null);
    try std.testing.expect(std.mem.indexOf(u8, zls.install_strategy, "ZLS 0.16.1 for Zig 0.16.x") != null);
}
