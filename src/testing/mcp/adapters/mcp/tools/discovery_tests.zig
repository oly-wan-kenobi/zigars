//! Pins the discovery adapter wrapper contract: zigarsCapabilities (with its
//! catalog views), zigarsMetrics, and zigarsHttpStatus must each emit both a
//! text fallback and structuredContent with the expected top-level fields.

const std = @import("std");

const app_context = @import("../../../../../app/context.zig");
const discovery = @import("../../../../../adapters/mcp/tools/discovery.zig");
const fake_tool_catalog = @import("../../../../fakes/tool_catalog.zig");

test "discovery adapter wrappers expose text and structured status results" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var catalog = fake_tool_catalog.FakeToolCatalog.init("{\"name\":\"zigars\",\"manifest_tool_count\":262,\"tools\":[\"zigars_capabilities\"],\"registry_tool_arguments\":{\"zig_build\":{}},\"registry_tool_planning\":{}}");
    const context: app_context.Context = .{
        .workspace = .{ .root = "/workspace", .cache_root = "/workspace/.zigars-cache", .transport = "stdio", .host = "127.0.0.1", .port = 8088 },
        .zls_state = .{ .status = "connected", .running = true },
        .tool_surface = .{ .profile = "core", .registered_tool_count = 75 },
        .ports = .{ .tool_catalog = catalog.port() },
    };

    // The default index view keeps the catalog identity and index sections and
    // leaves out the per-tool registry maps.
    const capabilities = try discovery.zigarsCapabilities(allocator, context, null);
    try std.testing.expect(std.mem.indexOf(u8, capabilities.content[0].text.text, "zigars_capabilities") != null);
    const index = capabilities.structuredContent.?.object;
    try std.testing.expectEqualStrings("zigars_capabilities", index.get("kind").?.string);
    try std.testing.expectEqualStrings("index", index.get("view").?.string);
    try std.testing.expectEqualStrings("zigars_capabilities", index.get("tools").?.array.items[0].string);
    try std.testing.expect(index.get("registry_tool_arguments") == null);
    try std.testing.expect(index.get("registry_tool_planning") == null);
    // registered_tool_count counts the active profile's tools, not the
    // manifest total, which stays under manifest_tool_count.
    try std.testing.expectEqualStrings("core", index.get("active_profile").?.string);
    try std.testing.expectEqual(@as(i64, 75), index.get("registered_tool_count").?.integer);
    try std.testing.expectEqual(@as(i64, 262), index.get("manifest_tool_count").?.integer);
    try std.testing.expectEqual(@as(usize, 1), catalog.calls);

    var arguments_args = std.json.ObjectMap.empty;
    try arguments_args.put(allocator, "view", .{ .string = "arguments" });
    const arguments = try discovery.zigarsCapabilities(allocator, context, .{ .object = arguments_args });
    const arguments_view = arguments.structuredContent.?.object;
    try std.testing.expectEqualStrings("arguments", arguments_view.get("view").?.string);
    try std.testing.expectEqualStrings("zigars", arguments_view.get("name").?.string);
    try std.testing.expect(arguments_view.get("registry_tool_arguments").?.object.get("zig_build") != null);
    try std.testing.expect(arguments_view.get("registry_tool_planning") == null);
    try std.testing.expect(arguments_view.get("tools") == null);
    try std.testing.expectEqual(@as(i64, 75), arguments_view.get("registered_tool_count").?.integer);
    try std.testing.expectEqual(@as(i64, 262), arguments_view.get("manifest_tool_count").?.integer);

    var full_args = std.json.ObjectMap.empty;
    try full_args.put(allocator, "view", .{ .string = "full" });
    const full = try discovery.zigarsCapabilities(allocator, context, .{ .object = full_args });
    const full_view = full.structuredContent.?.object;
    try std.testing.expect(full_view.get("registry_tool_arguments") != null);
    try std.testing.expect(full_view.get("registry_tool_planning") != null);
    try std.testing.expect(full_view.get("tools") != null);

    var bogus_args = std.json.ObjectMap.empty;
    try bogus_args.put(allocator, "view", .{ .string = "schema" });
    const bogus = try discovery.zigarsCapabilities(allocator, context, .{ .object = bogus_args });
    try std.testing.expect(bogus.is_error);
    try std.testing.expectEqual(@as(usize, 3), catalog.calls);

    const metrics = try discovery.zigarsMetrics(allocator, context, null);
    try std.testing.expectEqualStrings("connected", metrics.structuredContent.?.object.get("zls_status").?.string);

    const http = try discovery.zigarsHttpStatus(allocator, context, null);
    try std.testing.expectEqual(@as(i64, 8088), http.structuredContent.?.object.get("port").?.integer);
}
