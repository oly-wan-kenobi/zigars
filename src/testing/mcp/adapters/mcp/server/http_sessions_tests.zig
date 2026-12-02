//! Pins the HTTP session table: random visible-ASCII ids, lookup and removal,
//! least-recently-used eviction that frees the evicted lifecycle, and the
//! per-session lifecycle swap that keeps clients isolated on one server.

const std = @import("std");
const mcp = @import("mcp");

const http_sessions = @import("../../../../../adapters/mcp/server/http_sessions.zig");
const http_policy = @import("../../../../../adapters/mcp/server/http_policy.zig");
const server_mod = @import("../../../../../adapters/mcp/server.zig");

const Server = server_mod.Server;
const Table = http_sessions.Table(Server.Lifecycle);

/// Gives a lifecycle owned client info so eviction and removal must free it.
fn setClient(lifecycle: *Server.Lifecycle, name: []const u8) !void {
    const owned_name = try std.testing.allocator.dupe(u8, name);
    errdefer std.testing.allocator.free(owned_name);
    const owned_version = try std.testing.allocator.dupe(u8, "1.0");
    lifecycle.client_info = .{ .name = owned_name, .version = owned_version };
}

test "session ids are distinct lowercase hex and well formed" {
    var table: Table = .{};
    defer table.deinit(std.testing.allocator);
    const first = try table.create(std.testing.io, std.testing.allocator);
    const second = try table.create(std.testing.io, std.testing.allocator);
    try std.testing.expect(!std.mem.eql(u8, &first.id, &second.id));
    for ([_][]const u8{ &first.id, &second.id }) |id| {
        try std.testing.expect(http_policy.sessionIdWellFormed(id));
        for (id) |c| try std.testing.expect(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'));
    }
    try std.testing.expectEqual(@as(usize, 2), table.count());
}

test "find matches exact ids only and remove ends the session" {
    var table: Table = .{};
    defer table.deinit(std.testing.allocator);
    const session = try table.create(std.testing.io, std.testing.allocator);
    try setClient(&session.lifecycle, "client-a");
    const id = session.id;

    try std.testing.expect(table.find(&id) == session);
    try std.testing.expect(table.find(id[0 .. id.len - 1]) == null);
    var wrong = id;
    wrong[0] = if (wrong[0] == 'a') 'b' else 'a';
    try std.testing.expect(table.find(&wrong) == null);

    try std.testing.expect(table.remove(std.testing.allocator, session));
    try std.testing.expect(table.find(&id) == null);
    try std.testing.expectEqual(@as(usize, 0), table.count());
}

test "a full table evicts the least recently used session and frees it" {
    var table: Table = .{};
    defer table.deinit(std.testing.allocator);
    var ids: [http_sessions.max_sessions][http_sessions.id_len]u8 = undefined;
    for (&ids, 0..) |*id, index| {
        const session = try table.create(std.testing.io, std.testing.allocator);
        try setClient(&session.lifecycle, if (index == 0) "oldest" else "client");
        id.* = session.id;
    }
    // Touch the oldest so the second-oldest becomes the eviction candidate.
    try std.testing.expect(table.find(&ids[0]) != null);
    const newest = try table.create(std.testing.io, std.testing.allocator);
    try std.testing.expectEqual(http_sessions.max_sessions, table.count());
    try std.testing.expect(table.find(&ids[0]) != null);
    try std.testing.expect(table.find(&ids[1]) == null);
    try std.testing.expect(table.find(&newest.id) != null);
}

test "swapping lifecycles keeps each client's handshake, identity, and log level" {
    var server: Server = .init(std.testing.allocator, .{ .name = "test-server", .version = "1.0.0" });
    defer server.deinit();
    var table: Table = .{};
    defer table.deinit(std.testing.allocator);
    const a = try table.create(std.testing.io, std.testing.allocator);
    const b = try table.create(std.testing.io, std.testing.allocator);

    // Work done while a is swapped in lands in a's lifecycle.
    server.swapLifecycle(&a.lifecycle);
    var scratch: Server.Lifecycle = .{};
    try setClient(&scratch, "client-a");
    server.client_info = scratch.client_info;
    server.state = .ready;
    server.log_level = .debug;
    server.swapLifecycle(&a.lifecycle);

    // The server is back to its neutral lifecycle; session b is untouched.
    try std.testing.expectEqual(server_mod.ServerState.uninitialized, server.state);
    try std.testing.expect(server.client_info == null);
    try std.testing.expectEqual(mcp.protocol.LogLevel.info, server.log_level);
    try std.testing.expectEqual(server_mod.ServerState.uninitialized, b.lifecycle.state);

    try std.testing.expectEqual(server_mod.ServerState.ready, a.lifecycle.state);
    try std.testing.expectEqual(mcp.protocol.LogLevel.debug, a.lifecycle.log_level);
    try std.testing.expectEqualStrings("client-a", a.lifecycle.client_info.?.name);
}
