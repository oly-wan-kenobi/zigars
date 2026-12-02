//! MCP 2026-07-28 `subscriptions/listen`: one long-lived request per stream
//! of opted-in change notifications ("Subscriptions" in the specification).
//!
//! A modern client sends `subscriptions/listen` with a `notifications`
//! filter. The server answers with `notifications/subscriptions/acknowledged`
//! carrying the subset it honors, then sends each honored notification tagged
//! with `_meta["io.modelcontextprotocol/subscriptionId"]` (the listen
//! request's JSON-RPC id). The request itself gets no response while the
//! stream is open, and it never blocks the dispatcher: the handler registers
//! the stream and returns, so every other request keeps flowing.
//!
//! What zigars honors:
//! - `resourceSubscriptions`: the URIs among the subscribable runtime
//!   resources (`zigars://jobs`, `zigars://run/events`, `zigars://metrics`).
//!   After a request that can change runtime state the server re-reads them
//!   and sends `notifications/resources/updated` on every stream whose
//!   resource changed (resource_subscriptions.zig).
//! - `toolsListChanged`, `promptsListChanged`, `resourcesListChanged`: never.
//!   The registries are fixed for the process lifetime (every `listChanged`
//!   capability is false), so these types are omitted from the
//!   acknowledgment rather than promised and never sent.
//!
//! On stdio a stream ends when the client sends `notifications/cancelled`
//! for its id (no response follows, per the cancellation rules) or when the
//! message loop stops, which answers every open stream with the
//! graceful-closure result (`resultType: "complete"` and the subscription id
//! in `_meta`). Over HTTP the listen request is answered with an SSE stream
//! that stays open: the stream's channel (`Listen.channel`) carries the
//! acknowledgment and every update, closing the stream ends the subscription
//! (`closeChannel`), and server shutdown sends the graceful-closure result on
//! it. A listen request whose reply cannot be a stream (stdio aside, an HTTP
//! client that does not accept `text/event-stream`) is refused with -32600.
//!
//! Functions take the server as `anytype` (always `*Server`) so this module
//! never imports server.zig.
const std = @import("std");
const mcp = @import("mcp");

const call_scope = @import("call_scope.zig");
const delivery = @import("delivery.zig");
const dispatch = @import("dispatch.zig");
const era = @import("era.zig");
const resource_subscriptions = @import("resource_subscriptions.zig");

const jsonrpc = mcp.jsonrpc;
const types = mcp.types;

/// Notification that opens every stream.
pub const acknowledged_method = "notifications/subscriptions/acknowledged";

const filter_shape_message = "subscriptions/listen requires params.notifications to be an object";
const flag_shape_message = "subscriptions/listen params.notifications toolsListChanged, promptsListChanged, and resourcesListChanged must be booleans";
const uris_shape_message = "subscriptions/listen params.notifications.resourceSubscriptions must be an array of strings";
const no_stream_message = "subscriptions/listen needs a reply stream that carries notifications: over HTTP send Accept: application/json, text/event-stream so the server can answer with an SSE stream";
const duplicate_id_message = "subscriptions/listen request id is already the id of an open subscription";
const long_id_message = std.fmt.comptimePrint("subscriptions/listen string request ids are limited to {d} bytes", .{resource_subscriptions.max_listen_id_len});
const capacity_message = std.fmt.comptimePrint("Too many open subscriptions (limit {d}); cancel one with notifications/cancelled first", .{resource_subscriptions.max_listens});

/// The part of a filter zigars honors: the requested subscribable resources,
/// by subscribable index, in request order without duplicates.
pub const Honored = struct {
    resources: [resource_subscriptions.max_subscribable]bool = @splat(false),

    /// Whether any resource is honored.
    pub fn anyResource(self: Honored) bool {
        return std.mem.indexOfScalar(bool, &self.resources, true) != null;
    }
};

/// Validates `params.notifications` and works out what zigars honors, or
/// returns the invalid-params message. Unknown filter members are ignored so
/// a filter written for a later revision or an extension still opens.
pub fn honoredFilter(server: anytype, params: ?std.json.Value) union(enum) { honored: Honored, invalid: []const u8 } {
    const object = if (params) |value| (if (value == .object) value.object else null) else null;
    const filter = (object orelse return .{ .invalid = filter_shape_message }).get("notifications") orelse return .{ .invalid = filter_shape_message };
    if (filter != .object) return .{ .invalid = filter_shape_message };
    for ([_][]const u8{ "toolsListChanged", "promptsListChanged", "resourcesListChanged" }) |flag| {
        const value = filter.object.get(flag) orelse continue;
        if (value != .bool) return .{ .invalid = flag_shape_message };
    }
    var honored: Honored = .{};
    const uris = filter.object.get("resourceSubscriptions") orelse return .{ .honored = honored };
    if (uris != .array) return .{ .invalid = uris_shape_message };
    const subscribable = server.resourceSubscriptionsAdvertised();
    for (uris.array.items) |uri| {
        if (uri != .string) return .{ .invalid = uris_shape_message };
        if (!subscribable) continue;
        const index = resource_subscriptions.subscribableIndex(server, uri.string) orelse continue;
        honored.resources[index] = true;
    }
    return .{ .honored = honored };
}

/// Handles a modern `subscriptions/listen` (routed under the runtime lock, so
/// the baseline reads see no tool mid-update). Sends the acknowledgment and
/// registers the stream, or answers with an error; never sends a result.
pub fn handleListen(server: anytype, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request) !void {
    if (!server.deliversNotifications()) return sendError(server, io, allocator, request.id, jsonrpc.ErrorCode.INVALID_REQUEST, no_stream_message);
    const honored = switch (honoredFilter(server, request.params)) {
        .honored => |value| value,
        .invalid => |message| return server.sendInvalidParams(io, allocator, request.id, message),
    };
    const id = resource_subscriptions.ListenId.from(request.id) orelse return sendError(server, io, allocator, request.id, jsonrpc.ErrorCode.INVALID_REQUEST, long_id_message);

    // Over HTTP the stream is the SSE response of this very request.
    const channel: ?call_scope.Channel = if (call_scope.current(server)) |scope| scope.listen_channel else null;
    var stream: resource_subscriptions.Listen = .{ .active = true, .id = id, .channel = channel };
    for (honored.resources, 0..) |wanted, index| {
        if (!wanted) continue;
        stream.table.entries[index] = .{ .active = true, .digest = resource_subscriptions.contentDigest(server, io, allocator, server.subscribable_uris[index]) };
    }

    // Reserve the slot first: the acknowledgment must not promise a stream
    // that cannot be kept. Only the dispatcher adds streams, so the reserved
    // slot stays free until it is filled below.
    const slot = reserve: {
        dispatch.lockProtocol(server);
        defer dispatch.unlockProtocol(server);
        var free: ?usize = null;
        for (&server.listens, 0..) |*existing, index| {
            if (existing.active) {
                // Ids identify streams on the shared stdio channel only; an
                // HTTP stream is its own channel, and clients without a
                // session may reuse each other's ids.
                if (channel == null and existing.channel == null and existing.id.eql(request.id)) break :reserve error.DuplicateId;
            } else if (free == null) free = index;
        }
        break :reserve free orelse error.Full;
    } catch |err| return switch (err) {
        error.DuplicateId => sendError(server, io, allocator, request.id, jsonrpc.ErrorCode.INVALID_REQUEST, duplicate_id_message),
        error.Full => sendError(server, io, allocator, request.id, jsonrpc.ErrorCode.INVALID_REQUEST, capacity_message),
    };

    // The acknowledgment is the first message carrying this subscription id:
    // the stream is registered only after it is written, so an update sent by
    // a tool worker can never overtake it.
    try sendAcknowledged(server, io, allocator, &stream.id, honored);
    dispatch.lockProtocol(server);
    defer dispatch.unlockProtocol(server);
    server.listen_generation +%= 1;
    stream.generation = server.listen_generation;
    server.listens[slot] = stream;
}

/// Ends the open stdio stream whose id is `target` (a client
/// `notifications/cancelled`). Returns whether one was open. No response is
/// sent for a cancelled request. HTTP streams end when their SSE response is
/// closed instead (`closeChannel`).
pub fn cancel(server: anytype, target: types.RequestId) bool {
    dispatch.lockProtocol(server);
    defer dispatch.unlockProtocol(server);
    for (&server.listens) |*stream| {
        if (!stream.active or stream.channel != null or !stream.id.eql(target)) continue;
        stream.* = .{};
        return true;
    }
    return false;
}

/// Ends the HTTP stream whose channel id is `channel_id` (its SSE response
/// closed or failed) without a response. Returns whether one was open.
pub fn closeChannel(server: anytype, channel_id: u64) bool {
    dispatch.lockProtocol(server);
    defer dispatch.unlockProtocol(server);
    for (&server.listens) |*stream| {
        const channel = stream.channel orelse continue;
        if (!stream.active or channel.id != channel_id) continue;
        stream.* = .{};
        return true;
    }
    return false;
}

/// Whether an HTTP stream with channel id `channel_id` is registered.
pub fn channelOpen(server: anytype, channel_id: u64) bool {
    dispatch.lockProtocol(server);
    defer dispatch.unlockProtocol(server);
    for (server.listens) |stream| {
        const channel = stream.channel orelse continue;
        if (stream.active and channel.id == channel_id) return true;
    }
    return false;
}

/// Number of open streams.
pub fn openCount(server: anytype) usize {
    dispatch.lockProtocol(server);
    defer dispatch.unlockProtocol(server);
    var count: usize = 0;
    for (server.listens) |stream| count += @intFromBool(stream.active);
    return count;
}

/// Ends every open stream with the graceful-closure result: the
/// `subscriptions/listen` response with `resultType: "complete"`,
/// `_meta["io.modelcontextprotocol/subscriptionId"]`, and serverInfo, on the
/// stream's own channel over HTTP. Called once the message loop has stopped
/// and joined its workers, or when the HTTP transport stops serving.
pub fn closeAll(server: anytype, io: std.Io, allocator: std.mem.Allocator) void {
    var streams: [resource_subscriptions.max_listens]resource_subscriptions.Listen = undefined;
    {
        dispatch.lockProtocol(server);
        defer dispatch.unlockProtocol(server);
        streams = server.listens;
        server.listens = @splat(.{});
    }
    for (&streams) |*stream| {
        if (!stream.active) continue;
        sendClosure(server, io, allocator, &stream.id, stream.channel) catch {
            server.logError(io, "Failed to close a subscriptions/listen stream");
        };
    }
}

/// `_meta` with the subscription id of `id`. Containers live in `allocator`.
pub fn subscriptionMeta(allocator: std.mem.Allocator, id: types.RequestId) !std.json.Value {
    var meta: std.json.ObjectMap = .empty;
    try meta.put(allocator, era.meta_subscription_id, requestIdValue(id));
    return .{ .object = meta };
}

fn sendAcknowledged(server: anytype, io: std.Io, allocator: std.mem.Allocator, id: *const resource_subscriptions.ListenId, honored: Honored) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var filter: std.json.ObjectMap = .empty;
    if (honored.anyResource()) {
        var uris: std.json.Array = .init(a);
        for (honored.resources, 0..) |wanted, index| {
            if (wanted) try uris.append(.{ .string = server.subscribable_uris[index] });
        }
        try filter.put(a, "resourceSubscriptions", .{ .array = uris });
    }
    var params: std.json.ObjectMap = .empty;
    try params.put(a, "_meta", try subscriptionMeta(a, id.value()));
    try params.put(a, "notifications", .{ .object = filter });
    try server.sendNotification(io, allocator, acknowledged_method, .{ .object = params });
}

fn sendClosure(server: anytype, io: std.Io, allocator: std.mem.Allocator, id: *const resource_subscriptions.ListenId, channel: ?call_scope.Channel) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const response = try closureMessage(server, arena.allocator(), id.value());
    if (channel) |target| return delivery.deliverOn(server, target, io, allocator, response);
    try server.sendResponse(io, allocator, response);
}

/// The serialized graceful-closure result for the stream whose request id is
/// `id`; the caller owns the bytes. An HTTP listen stream writes it itself
/// when serving stops, since it may end before `closeAll` reaches it.
pub fn closureJson(server: anytype, allocator: std.mem.Allocator, id: types.RequestId) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    return jsonrpc.serializeMessage(allocator, try closureMessage(server, arena.allocator(), id));
}

/// The graceful-closure response for `id`; containers live in `a`.
fn closureMessage(server: anytype, a: std.mem.Allocator, id: types.RequestId) !jsonrpc.Message {
    var result: std.json.ObjectMap = .empty;
    try result.put(a, "_meta", try subscriptionMeta(a, id));
    const stamped = try era.stampResult(a, .{ .object = result }, try server.serverInfoValue(a));
    return .{ .response = jsonrpc.createResponse(id, stamped) };
}

fn sendError(server: anytype, io: std.Io, allocator: std.mem.Allocator, id: types.RequestId, code: i32, message: []const u8) !void {
    try server.sendResponse(io, allocator, .{ .error_response = jsonrpc.createErrorResponse(id, code, message, null) });
}

fn requestIdValue(id: types.RequestId) std.json.Value {
    return switch (id) {
        .integer => |value| .{ .integer = value },
        .string => |value| .{ .string = value },
    };
}
