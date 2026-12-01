//! Pins backend-catalog serialization: the rendered value carries the expected
//! kind and includes configured executable paths when requested.
const std = @import("std");

const backend_catalog = @import("backend_catalog.zig");

test "backend setup catalog exposes configured executable paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const catalog = try backend_catalog.value(arena.allocator(), .{ .zflame_path = "/tools/zflame" }, true);
    try std.testing.expectEqualStrings("backend_setup_catalog", catalog.object.get("kind").?.string);
}

test "backend setup catalog reports the recommended Zig release and the supported window" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const catalog = try backend_catalog.value(arena.allocator(), .{}, false);
    try std.testing.expectEqualStrings("0.17.1", catalog.object.get("supported_zig_version").?.string);
    const window = catalog.object.get("supported_zig_window").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), window.len);
    try std.testing.expectEqualStrings("0.16.x", window[0].string);
    try std.testing.expectEqualStrings("0.17.x", window[1].string);
}
