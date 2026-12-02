//! tools/call answer for retired tool ids. A client that still calls a tool
//! merged into a selector-driven tool (or removed) gets the ordinary
//! "Tool not found" JSON-RPC error, extended with the replacement call from
//! the manifest migration table so it can retry without reading docs.
const std = @import("std");
const migrations = @import("../../../manifest/migrations.zig");

/// Error message and `error.data` payload for one retired tool id.
pub const Answer = struct {
    message: []const u8,
    data: std.json.Value,
};

/// Builds the error answer for `tool_name` when it is a retired id, or
/// returns null for any other unknown name. Every allocation lives in
/// `arena`; the caller frees it after the response is sent.
pub fn answer(arena: std.mem.Allocator, tool_name: []const u8) !?Answer {
    const migration = migrations.find(tool_name) orelse return null;
    var data: std.json.ObjectMap = .empty;
    try data.put(arena, "retired_tool", .{ .string = migration.old });
    try data.put(arena, "replacement", if (migration.replacement) |name| .{ .string = name } else .null);
    const replacement_arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, migration.replacement_args, .{});
    try data.put(arena, "replacement_arguments", replacement_arguments);
    try data.put(arena, "note", .{ .string = migration.note });
    try data.put(arena, "migration_guide", .{ .string = "docs/tool-migration.md" });
    const message = if (migration.replacement) |name|
        try std.fmt.allocPrint(arena, "Tool not found: {s} was retired; call {s} with {s}. {s}", .{ migration.old, name, migration.replacement_args, migration.note })
    else
        try std.fmt.allocPrint(arena, "Tool not found: {s} was retired. {s}", .{ migration.old, migration.note });
    return .{ .message = message, .data = .{ .object = data } };
}

test "retired tool ids answer with their replacement call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect(try answer(arena.allocator(), "zig_build") == null);
    for (migrations.retired_tools) |migration| {
        const found = (try answer(arena.allocator(), migration.old)).?;
        try std.testing.expect(std.mem.startsWith(u8, found.message, "Tool not found: "));
        try std.testing.expect(std.mem.indexOf(u8, found.message, migration.old) != null);
        const data = found.data.object;
        try std.testing.expectEqualStrings(migration.old, data.get("retired_tool").?.string);
        try std.testing.expect(data.get("replacement_arguments").? == .object);
        if (migration.replacement) |name| {
            try std.testing.expectEqualStrings(name, data.get("replacement").?.string);
            try std.testing.expect(std.mem.indexOf(u8, found.message, name) != null);
        } else {
            try std.testing.expect(data.get("replacement").? == .null);
        }
    }
}
