//! MCP resource subscriptions (`resources/subscribe`, `resources/unsubscribe`,
//! `notifications/resources/updated`) and the resource part of MCP 2026-07-28
//! `subscriptions/listen` streams (see listen.zig).
//!
//! Only resources the server marked subscribable (`Server.allowResourceSubscription`)
//! are watched; zigars marks its runtime-state resources (`zigars://jobs`,
//! `zigars://run/events`, `zigars://metrics`). `resources/subscribe` for any
//! other URI is acknowledged without a watch, and the result's
//! `_meta["dev.zigars/subscription"]` says so and lists the watched ones (the
//! 2025-era counterpart of a listen acknowledgment that leaves an unhonored
//! URI out). A subscription records a digest of the resource content. After
//! every request that can change runtime state (`tools/call`, `tasks/cancel`)
//! the server re-reads each subscribed resource under the runtime lock and
//! sends `notifications/resources/updated` for every one whose digest
//! changed: once per legacy subscriber, and once per listen stream that asked
//! for the URI, tagged with that stream's `io.modelcontextprotocol/subscriptionId`.
//!
//! The legacy table is per client: stdio keeps it on the server, an HTTP
//! session on its `call_scope.SessionLink`, whose updates go to the session's
//! GET stream. Listen streams live on the server; an HTTP one carries the
//! channel of its own SSE response. Updates need a channel the server can
//! write to between replies, so the capability is only advertised where the
//! transport offers one (see `Server.advertisesStreams`).
const std = @import("std");
const mcp = @import("mcp");

const call_scope = @import("call_scope.zig");
const dispatch = @import("dispatch.zig");
const subscription_table = @import("subscription_table.zig");

const jsonrpc = mcp.jsonrpc;
const types = mcp.types;

/// Most resources that can be marked subscribable.
pub const max_subscribable = subscription_table.max_subscribable;

/// Most `subscriptions/listen` streams open at once.
pub const max_listens = 16;

/// Most legacy subscriber tables one update pass visits: the stdio client or
/// every HTTP session.
pub const max_subscribers = 65;

/// Result `_meta` key describing an acknowledged `resources/subscribe`.
pub const subscription_meta_key = "dev.zigars/subscription";

/// Longest string id of a `subscriptions/listen` request. The id is the
/// subscription id, stored inline so a stream owns no allocation.
pub const max_listen_id_len = 128;

/// JSON-RPC id of a `subscriptions/listen` request, owned inline.
pub const ListenId = struct {
    is_string: bool = false,
    integer: i64 = 0,
    buffer: [max_listen_id_len]u8 = undefined,
    len: usize = 0,

    /// Copies `id`; null for a string id longer than `max_listen_id_len`.
    pub fn from(id: types.RequestId) ?ListenId {
        return switch (id) {
            .integer => |number| .{ .integer = number },
            .string => |text| {
                if (text.len > max_listen_id_len) return null;
                var out: ListenId = .{ .is_string = true, .len = text.len };
                @memcpy(out.buffer[0..text.len], text);
                return out;
            },
        };
    }

    /// The id as a JSON-RPC id; a string id borrows `self`.
    pub fn value(self: *const ListenId) types.RequestId {
        if (self.is_string) return .{ .string = self.buffer[0..self.len] };
        return .{ .integer = self.integer };
    }

    /// Whether `self` is `id`, never conflating integer and string ids.
    pub fn eql(self: *const ListenId, id: types.RequestId) bool {
        return switch (id) {
            .integer => |other| !self.is_string and self.integer == other,
            .string => |other| self.is_string and std.mem.eql(u8, self.buffer[0..self.len], other),
        };
    }
};

/// One open `subscriptions/listen` stream: its id and the resources it asked
/// for, with the digests last reported on it. Guarded by the dispatch
/// bookkeeping (protocol) lock, like the legacy table.
pub const Listen = struct {
    active: bool = false,
    /// Distinguishes a reused slot from the stream a snapshot was taken of.
    generation: u64 = 0,
    id: ListenId = .{},
    table: Table = .{},
    /// The HTTP SSE stream the listen request is answered on; null on stdio,
    /// where every stream shares the transport.
    channel: ?call_scope.Channel = null,
};

/// One client's subscriptions, indexed like `Server.subscribable_uris`.
pub const Table = subscription_table.Table;

/// Records a subscription to a subscribable resource after reading its
/// current content as the baseline, or acknowledges one zigars does not
/// watch with `_meta` saying so. Runs under the runtime lock (the dispatcher
/// routes `resources/subscribe` like `resources/read`).
pub fn handleSubscribe(server: anytype, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request) !void {
    if (!server.resourceSubscriptionsAdvertised()) return server.sendInvalidParams(io, allocator, request.id, unsupported_message);
    const uri = requestUri(request) orelse return server.sendInvalidParams(io, allocator, request.id, "resources/subscribe requires params.uri to be a string");
    const index = subscribableIndex(server, uri) orelse return sendNotWatched(server, io, allocator, request.id);
    const digest = contentDigest(server, io, allocator, server.subscribable_uris[index]);
    {
        dispatch.lockProtocol(server);
        defer dispatch.unlockProtocol(server);
        tableFor(server).entries[index] = .{ .active = true, .digest = digest };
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
        tableFor(server).entries[index] = .{};
    }
    try sendEmpty(server, io, allocator, request.id);
}

/// The subscription table of the client whose request runs on this thread:
/// its HTTP session's, else the server's own (stdio).
pub fn tableFor(server: anytype) *Table {
    if (call_scope.current(server)) |scope| {
        if (scope.session) |session| return &session.subscriptions;
    }
    return &server.subscriptions;
}

/// True for methods after which subscribed resources are re-read: the ones
/// that can change zigars runtime state (jobs, events, counters).
pub fn changesRuntimeState(method: []const u8) bool {
    return std.mem.eql(u8, method, "tools/call") or std.mem.eql(u8, method, "tasks/cancel");
}

/// Re-reads every subscribed resource and sends `notifications/resources/updated`
/// for each whose content changed since it was last reported, to every legacy
/// subscriber (on its session channel over HTTP) and to every listen stream
/// that asked for it (on its own channel over HTTP). Each resource is read
/// once per call. Takes the runtime lock (re-entrant when the caller already
/// holds it), so call it only from a thread allowed to block on that lock: a
/// tool worker, the dispatcher when no worker runs, or an HTTP request thread
/// holding the dispatch lock.
pub fn publishUpdates(server: anytype, io: std.Io, allocator: std.mem.Allocator) void {
    // Legacy subscribers: the stdio client, or every HTTP session (the
    // fanout lists them while the caller holds the HTTP dispatch lock, which
    // keeps every session table alive until this pass ends).
    var subscribers: [max_subscribers]call_scope.Subscriber = undefined;
    var subscriber_count: usize = 0;
    if (server.fanout) |fanout| {
        subscriber_count = fanout.subscribers(fanout.context, subscribers[0..]);
    } else {
        subscribers[0] = .{ .table = &server.subscriptions, .channel = null };
        subscriber_count = 1;
    }
    var snapshots: [max_subscribers]Table = undefined;
    var listens: [max_listens]Listen = undefined;
    {
        dispatch.lockProtocol(server);
        defer dispatch.unlockProtocol(server);
        for (subscribers[0..subscriber_count], 0..) |subscriber, index| snapshots[index] = subscriber.table.*;
        listens = server.listens;
    }
    var wanted: [max_subscribable]bool = @splat(false);
    for (snapshots[0..subscriber_count]) |snapshot| {
        for (snapshot.entries, 0..) |entry, index| wanted[index] = wanted[index] or entry.active;
    }
    for (listens) |listen| {
        if (!listen.active) continue;
        for (listen.table.entries, 0..) |entry, index| wanted[index] = wanted[index] or entry.active;
    }
    if (std.mem.indexOfScalar(bool, &wanted, true) == null) return;

    var digests: [max_subscribable]u64 = @splat(0);
    {
        const guard = dispatch.lockRuntime(server, io);
        defer guard.release();
        for (wanted, 0..) |is_wanted, index| {
            if (is_wanted) digests[index] = contentDigest(server, io, allocator, server.subscribable_uris[index]);
        }
    }

    var changed: [max_subscribers][max_subscribable]bool = @splat(@splat(false));
    var listen_changed: [max_listens][max_subscribable]bool = @splat(@splat(false));
    {
        dispatch.lockProtocol(server);
        defer dispatch.unlockProtocol(server);
        for (snapshots[0..subscriber_count], 0..) |snapshot, subscriber| {
            for (snapshot.entries, 0..) |entry, index| {
                if (!entry.active or digests[index] == entry.digest) continue;
                // Skip a subscription dropped while the resource was being read.
                const current = &subscribers[subscriber].table.entries[index];
                if (!current.active) continue;
                current.digest = digests[index];
                changed[subscriber][index] = true;
            }
        }
        for (listens, 0..) |listen, slot| {
            if (!listen.active) continue;
            // Skip a stream closed (or its slot reused) meanwhile.
            const current = &server.listens[slot];
            if (!current.active or current.generation != listen.generation) continue;
            for (listen.table.entries, 0..) |entry, index| {
                if (!entry.active or digests[index] == entry.digest) continue;
                current.table.entries[index].digest = digests[index];
                listen_changed[slot][index] = true;
            }
        }
    }
    for (changed[0..subscriber_count], 0..) |row, subscriber| {
        for (row, 0..) |was_changed, index| {
            if (!was_changed) continue;
            server.notifyResourceUpdated(io, allocator, server.subscribable_uris[index], null, subscribers[subscriber].channel) catch {
                server.logError(io, "Failed to send notifications/resources/updated");
            };
        }
    }
    for (listen_changed, 0..) |row, slot| {
        for (row, 0..) |was_changed, index| {
            if (!was_changed) continue;
            server.notifyResourceUpdated(io, allocator, server.subscribable_uris[index], listens[slot].id.value(), listens[slot].channel) catch {
                server.logError(io, "Failed to send notifications/resources/updated");
            };
        }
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
/// Call it under the runtime lock.
pub fn contentDigest(server: anytype, io: std.Io, allocator: std.mem.Allocator, uri: []const u8) u64 {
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

/// Acknowledges a subscription to a resource zigars does not watch: the
/// result is otherwise empty, and `_meta["dev.zigars/subscription"]` reports
/// `watched: false` with the resources that are watched, so a client learns
/// that no `notifications/resources/updated` will follow for this URI.
fn sendNotWatched(server: anytype, io: std.Io, allocator: std.mem.Allocator, id: mcp.types.RequestId) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var subscribable: std.json.Array = .init(a);
    for (server.subscribable_uris[0..server.subscribable_count]) |candidate| try subscribable.append(.{ .string = candidate });
    var detail: std.json.ObjectMap = .empty;
    try detail.put(a, "watched", .{ .bool = false });
    try detail.put(a, "reason", .{ .string = not_watched_reason });
    try detail.put(a, "subscribable", .{ .array = subscribable });
    var meta: std.json.ObjectMap = .empty;
    try meta.put(a, subscription_meta_key, .{ .object = detail });
    var result: std.json.ObjectMap = .empty;
    try result.put(a, "_meta", .{ .object = meta });
    try server.sendResponse(io, allocator, .{ .response = jsonrpc.createResponse(id, .{ .object = result }) });
}

const not_watched_reason = "zigars watches only its runtime-state resources and no filesystem; no notifications/resources/updated is sent for this URI";

/// Sends the empty JSON object response required for subscription ack.
fn sendEmpty(server: anytype, io: std.Io, allocator: std.mem.Allocator, id: mcp.types.RequestId) !void {
    var result: std.json.ObjectMap = .empty;
    defer result.deinit(allocator);
    try server.sendResponse(io, allocator, .{ .response = jsonrpc.createResponse(id, .{ .object = result }) });
}
