//! Tests for the MCP server's `initialize` shape and its server-to-client
//! notifications. Pins: vendor data stays under `_meta` (no top-level fields
//! outside the MCP schema), `serverInfo.icons` is projected, and resources are
//! listed with identifier-style names plus display titles.

const std = @import("std");
const mcp = @import("mcp");
const server_mod = @import("../../adapters/mcp/server.zig");

const Server = server_mod.Server;

/// Scripted transport: replays a fixed message slice and captures sent frames.
const ScriptTransport = struct {
    messages: []const []const u8,
    index: usize = 0,
    sent: std.ArrayList([]const u8) = .empty,

    fn deinit(self: *ScriptTransport, allocator: std.mem.Allocator) void {
        for (self.sent.items) |message| allocator.free(message);
        self.sent.deinit(allocator);
    }

    fn transport(self: *ScriptTransport) mcp.transport.Transport {
        return .{
            .ptr = self,
            .vtable = &.{ .send = sendVtable, .receive = receiveVtable, .close = closeVtable },
        };
    }

    fn sendVtable(ptr: *anyopaque, _: std.Io, allocator: std.mem.Allocator, message: []const u8) mcp.transport.Transport.SendError!void {
        const self: *ScriptTransport = @ptrCast(@alignCast(ptr));
        const owned = allocator.dupe(u8, message) catch return error.OutOfMemory;
        self.sent.append(allocator, owned) catch {
            allocator.free(owned);
            return error.OutOfMemory;
        };
    }

    fn receiveVtable(ptr: *anyopaque, _: std.Io, allocator: std.mem.Allocator) mcp.transport.Transport.ReceiveError!?[]const u8 {
        const self: *ScriptTransport = @ptrCast(@alignCast(ptr));
        if (self.index >= self.messages.len) return error.EndOfStream;
        const message = self.messages[self.index];
        self.index += 1;
        return allocator.dupe(u8, message) catch return error.OutOfMemory;
    }

    fn closeVtable(_: *anyopaque) void {}
};

/// Returns the first sent frame that answers request `id`, parsed.
fn responseFor(allocator: std.mem.Allocator, transport: *ScriptTransport, id: i64) !std.json.Parsed(std.json.Value) {
    for (transport.sent.items) |frame| {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, frame, .{});
        const frame_id = parsed.value.object.get("id");
        if (frame_id != null and frame_id.? == .integer and frame_id.?.integer == id) return parsed;
        parsed.deinit();
    }
    return error.TestExpectedEqual;
}

fn textResourceHandler(_: ?*anyopaque, _: std.Io, _: std.mem.Allocator, uri: []const u8) !mcp.resources.ResourceContent {
    return .{ .uri = uri, .text = "fixture", .mimeType = "text/plain" };
}

const initialize_frame = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"tester\",\"version\":\"1\"}}}";
const initialized_frame = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}";

test "initialize keeps vendor data under _meta and projects server icons" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const icons = [_]server_mod.Icon{.{ .src = "data:image/svg+xml;base64,PHN2Zy8+", .mimeType = "image/svg+xml", .sizes = &.{"any"} }};
    var server: Server = .init(allocator, .{
        .name = "fixture-server",
        .version = "1.0.0",
        .icons = &icons,
        .instructions = "Use fixture tools.",
        .trustManifestUri = "zigars://trust/manifest",
    });
    defer server.deinit();

    const messages = [_][]const u8{initialize_frame};
    var transport: ScriptTransport = .{ .messages = messages[0..] };
    defer transport.deinit(allocator);
    try server.runWithTransport(std.testing.io, allocator, transport.transport());

    const parsed = try responseFor(allocator, &transport, 1);
    defer parsed.deinit();
    const result = parsed.value.object.get("result").?.object;
    // Only fields from the MCP InitializeResult schema sit at the top level.
    for (result.keys()) |key| {
        const allowed = [_][]const u8{ "protocolVersion", "capabilities", "serverInfo", "instructions", "_meta" };
        var known = false;
        for (allowed) |name| known = known or std.mem.eql(u8, key, name);
        try std.testing.expect(known);
    }
    const link = result.get("_meta").?.object.get(server_mod.trust_manifest_meta_key).?.object;
    try std.testing.expectEqualStrings("zigars://trust/manifest", link.get("uri").?.string);
    try std.testing.expectEqualStrings("application/json", link.get("mimeType").?.string);

    const icon = result.get("serverInfo").?.object.get("icons").?.array.items[0].object;
    try std.testing.expectEqualStrings("data:image/svg+xml;base64,PHN2Zy8+", icon.get("src").?.string);
    try std.testing.expectEqualStrings("image/svg+xml", icon.get("mimeType").?.string);
    try std.testing.expectEqualStrings("any", icon.get("sizes").?.array.items[0].string);
}

test "resources/list carries identifier names and display titles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var server: Server = .init(allocator, .{ .name = "fixture-server", .version = "1.0.0" });
    defer server.deinit();
    try server.addResource(.{ .uri = "zigars://jobs", .name = "jobs", .title = "Zigars Jobs", .handler = textResourceHandler });

    const messages = [_][]const u8{
        initialize_frame,
        initialized_frame,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"resources/list\"}",
    };
    var transport: ScriptTransport = .{ .messages = messages[0..] };
    defer transport.deinit(allocator);
    try server.runWithTransport(std.testing.io, allocator, transport.transport());

    const parsed = try responseFor(allocator, &transport, 2);
    defer parsed.deinit();
    const resource = parsed.value.object.get("result").?.object.get("resources").?.array.items[0].object;
    try std.testing.expectEqualStrings("jobs", resource.get("name").?.string);
    try std.testing.expectEqualStrings("Zigars Jobs", resource.get("title").?.string);
}
