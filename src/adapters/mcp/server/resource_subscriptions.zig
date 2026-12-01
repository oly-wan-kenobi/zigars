//! MCP resource subscriptions (`resources/subscribe`, `resources/unsubscribe`,
//! `notifications/resources/updated`).
//!
//! Only resources the server marked subscribable (`Server.allowResourceSubscription`)
//! accept a subscription; zigars marks its runtime-state resources
//! (`zigars://jobs`, `zigars://run/events`, `zigars://metrics`). A subscription
//! records a digest of the resource content. After every request that can change
//! runtime state (`tools/call`, `tasks/cancel`) the server re-reads each
//! subscribed resource under the runtime lock and sends
//! `notifications/resources/updated` for every one whose digest changed.
//!
//! The table is per client: stdio keeps it on the server, the HTTP transport
//! swaps a session's table in with its lifecycle. Updates need a channel the
//! server can write to between replies, so the capability is only advertised
//! where notifications are delivered (see `Server.deliversNotifications`).
const std = @import("std");
const mcp = @import("mcp");

const dispatch = @import("dispatch.zig");

const jsonrpc = mcp.jsonrpc;

/// Most resources that can be marked subscribable.
pub const max_subscribable = 8;

/// One client's subscriptions, indexed like `Server.subscribable_uris`.
/// Guarded by the dispatch bookkeeping (protocol) lock: the dispatcher thread
/// subscribes while a tool worker publishes updates.
pub const Table = struct {
    entries: [max_subscribable]Entry = @splat(.{}),

    pub const Entry = struct {
        active: bool = false,
        /// Digest of the content last reported to the client (or read when it subscribed).
        digest: u64 = 0,
    };

    /// True when any subscription is active.
    pub fn any(self: *const Table) bool {
        for (self.entries) |entry| if (entry.active) return true;
        return false;
    }
};

/// Records a subscription to a subscribable resource after reading its
/// current content as the baseline. Runs under the runtime lock (the dispatcher
/// routes `resources/subscribe` like `resources/read`).
pub fn handleSubscribe(server: anytype, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request) !void {
    if (!server.resourceSubscriptionsAdvertised()) return server.sendInvalidParams(io, allocator, request.id, unsupported_message);
    const uri = requestUri(request) orelse return server.sendInvalidParams(io, allocator, request.id, "resources/subscribe requires params.uri to be a string");
    const index = subscribableIndex(server, uri) orelse return sendNotSubscribable(server, io, allocator, request.id);
    const digest = contentDigest(server, io, allocator, server.subscribable_uris[index]);
    {
        dispatch.lockProtocol(server);
        defer dispatch.unlockProtocol(server);
        server.subscriptions.entries[index] = .{ .active = true, .digest = digest };
    }
    try sendEmpty(server, io, allocator, request.id);
}

/// Drops a subscription. Unsubscribing from a resource that has none is
/// acknowledged too, so the call is idempotent.
pub fn handleUnsubscribe(server: anytype, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request) !void {
    if (!server.resourceSubscriptionsAdvertised()) return server.sendInvalidParams(io, allocator, request.id, unsupported_message);
    const uri = requestUri(request) orelse return server.sendInvalidParams(io, allocator, request.id, "resources/unsubscribe requires params.uri to be a string");
    if (subscribableIndex(server, uri)) |index| {
        dispatch.lockProtocol(server);
        defer dispatch.unlockProtocol(server);
        server.subscriptions.entries[index] = .{};
    }
    try sendEmpty(server, io, allocator, request.id);
}

/// True for methods after which subscribed resources are re-read: the ones
/// that can change zigars runtime state (jobs, events, counters).
pub fn changesRuntimeState(method: []const u8) bool {
    return std.mem.eql(u8, method, "tools/call") or std.mem.eql(u8, method, "tasks/cancel");
}

/// Re-reads every subscribed resource and sends `notifications/resources/updated`
/// for each whose content changed since it was last reported. Takes the runtime
/// lock (re-entrant when the caller already holds it), so call it only from a
/// thread allowed to block on that lock: a tool worker, or the dispatcher when
/// no worker runs.
pub fn publishUpdates(server: anytype, io: std.Io, allocator: std.mem.Allocator) void {
    var snapshot: Table = undefined;
    {
        dispatch.lockProtocol(server);
        defer dispatch.unlockProtocol(server);
        snapshot = server.subscriptions;
    }
    if (!snapshot.any()) return;

    var changed: [max_subscribable]bool = @splat(false);
    {
        const guard = dispatch.lockRuntime(server, io);
        defer guard.release();
        for (snapshot.entries, 0..) |entry, index| {
            if (!entry.active) continue;
            const digest = contentDigest(server, io, allocator, server.subscribable_uris[index]);
            if (digest == entry.digest) continue;
            dispatch.lockProtocol(server);
            defer dispatch.unlockProtocol(server);
            // Skip a subscription dropped while the resource was being read.
            if (!server.subscriptions.entries[index].active) continue;
            server.subscriptions.entries[index].digest = digest;
            changed[index] = true;
        }
    }
    for (changed, 0..) |was_changed, index| {
        if (!was_changed) continue;
        server.notifyResourceUpdated(io, allocator, server.subscribable_uris[index]) catch {
            server.logError(io, "Failed to send notifications/resources/updated");
        };
    }
}

/// Index of `uri` among the subscribable resources, or null.
pub fn subscribableIndex(server: anytype, uri: []const u8) ?usize {
    for (server.subscribable_uris[0..server.subscribable_count], 0..) |candidate, index| {
        if (std.mem.eql(u8, candidate, uri)) return index;
    }
    return null;
}

/// Digest of a registered resource's current content. A read failure hashes to
/// a fixed value, so a resource that starts or stops failing counts as changed.
fn contentDigest(server: anytype, io: std.Io, allocator: std.mem.Allocator, uri: []const u8) u64 {
    const resource = server.resources.get(uri) orelse return 0;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const content = resource.handler(resource.user_data, io, scratch, uri) catch return 1;
    defer if (server.resource_content_deinits.get(uri)) |deinit_content| deinit_content(scratch, content);
    var hasher = std.hash.Wyhash.init(0);
    if (content.text) |text| hasher.update(text);
    hasher.update("\x00");
    if (content.blob) |blob| hasher.update(blob);
    return hasher.final();
}

const unsupported_message = "Resource subscriptions are not supported by this server";

fn requestUri(request: jsonrpc.Request) ?[]const u8 {
    return mcp.tools.getString(request.params, "uri");
}

/// Answers a subscription to a resource that cannot be watched, naming the ones that can.
fn sendNotSubscribable(server: anytype, io: std.Io, allocator: std.mem.Allocator, id: mcp.types.RequestId) !void {
    var buffer: [768]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    writer.writeAll("This resource does not support subscriptions. Subscribable resources:") catch {};
    for (server.subscribable_uris[0..server.subscribable_count], 0..) |candidate, index| {
        writer.print("{s} {s}", .{ if (index == 0) "" else ",", candidate }) catch {};
    }
    return server.sendInvalidParams(io, allocator, id, writer.buffered());
}

/// Sends the empty JSON object response required for subscription ack.
fn sendEmpty(server: anytype, io: std.Io, allocator: std.mem.Allocator, id: mcp.types.RequestId) !void {
    var result: std.json.ObjectMap = .empty;
    defer result.deinit(allocator);
    try server.sendResponse(io, allocator, .{ .response = jsonrpc.createResponse(id, .{ .object = result }) });
}
