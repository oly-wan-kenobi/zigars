//! `notifications/cancelled` for the first-party server: applies a cancel to
//! an open `subscriptions/listen` stream, the running or queued tool worker
//! (over HTTP, a running or waiting tool call of the sending session), or the
//! request active on this thread, and classifies a cancel for a
//! request that already finished (`completed_late`) through a fixed-size ring
//! of recently completed request ids. Each outcome is recorded for
//! observability and the audit sink.
//!
//! Functions take the server as `anytype` (always `*Server`) so this module
//! never imports server.zig.
const std = @import("std");
const mcp = @import("mcp");

const correlation = @import("../correlation.zig");
const audit = @import("audit.zig");
const dispatch = @import("dispatch.zig");
const listen_mod = @import("listen.zig");
const request_context = @import("request_context.zig");

const jsonrpc = mcp.jsonrpc;
const types = mcp.types;

/// Recently completed request id retained to classify late cancellation notifications.
pub const CompletedRequest = struct {
    kind: correlation.RequestId.Kind = .absent,
    integer: i64 = 0,
    /// SHA-256 of a string id. String ids have no length cap, so the slot keeps
    /// a digest of the whole id: a truncated copy would miss a late cancel of a
    /// long id and match a different id that shares its prefix.
    string_digest: [string_digest_len]u8 = @splat(0),
    method: [64]u8 = @splat(0),
    method_len: usize = 0,

    const string_digest_len = std.crypto.hash.sha2.Sha256.digest_length;

    /// Whether this slot records `request_id`, without conflating integer and
    /// string forms; `digest` is `stringIdDigest` of the id when it is a string.
    fn matches(self: *const CompletedRequest, request_id: correlation.RequestId, digest: *const [string_digest_len]u8) bool {
        if (self.kind != request_id.kind) return false;
        return switch (self.kind) {
            .integer => self.integer == request_id.integer,
            .string => std.mem.eql(u8, &self.string_digest, digest),
            .absent => false,
        };
    }
};

/// Digest the ring stores for a string request id (all zero for other kinds).
fn stringIdDigest(request_id: correlation.RequestId) [CompletedRequest.string_digest_len]u8 {
    var digest: [CompletedRequest.string_digest_len]u8 = @splat(0);
    if (request_id.kind == .string) std.crypto.hash.sha2.Sha256.hash(request_id.string, &digest, .{});
    return digest;
}

/// Classifies and applies an MCP cancellation notification: to the running
/// tool worker or a queued call (via the dispatcher), else to the request
/// active on this thread, else as a late cancel of a completed request.
pub fn handleCancellationNotification(server: anytype, io: std.Io, notification: jsonrpc.Notification, notification_correlation: *const correlation.Context) void {
    // Translate internal outcomes into protocol-facing responses without leaking internal details.
    var target_id = cancellationTargetId(notification.params) orelse {
        recordCancellationEvent(server, "malformed", correlation.RequestId.absent(), null);
        audit.appendAudit(server, server.allocator, .{
            .event = "cancellation",
            .direction = "inbound",
            .transport = server.transport_name,
            .mcp_method = notification.method,
            .correlation = audit.auditCorrelation(notification_correlation),
            .ok = false,
            .is_error = true,
        });
        return;
    };
    const reason = cancellationReason(notification.params) orelse "client requested cancellation";

    var status: []const u8 = "unknown";
    var target_method: ?[]const u8 = null;
    var method_buf: [64]u8 = undefined;
    const listen_closed = if (cancellationTargetRequestId(notification.params)) |raw_id| listen_mod.cancel(server, raw_id) else false;
    if (listen_closed) {
        // An open subscriptions/listen stream ends here, with no response.
        status = "subscription_closed";
        target_method = "subscriptions/listen";
    } else if (dispatch.cancelTarget(server, io, target_id, reason)) |route| {
        target_method = "tools/call";
        status = switch (route) {
            .running => "requested_active",
            .queued => "requested_queued",
            .answered => "completed_late",
        };
    } else if (request_context.activeRequestSlot(server).*) |active| {
        if (requestIdEqual(active.request_id, target_id)) {
            target_method = active.method;
            if (active.cancellable) {
                active.state.request(reason);
                status = "requested_active";
            } else {
                status = "not_cancellable";
            }
        }
    }
    if (std.mem.eql(u8, status, "unknown")) {
        if (completedRequestMethod(server, target_id, &method_buf)) |method| {
            status = "completed_late";
            target_method = method;
        }
    }

    recordCancellationEvent(server, status, target_id, target_method);
    audit.appendAudit(server, server.allocator, .{
        .event = "cancellation",
        .direction = "inbound",
        .transport = server.transport_name,
        .mcp_method = notification.method,
        .mcp_request_id_type = target_id.typeName(),
        .mcp_request_id_value = target_id.valueString(),
        .correlation = audit.auditCorrelation(notification_correlation),
        .ok = std.mem.eql(u8, status, "requested_active") or std.mem.eql(u8, status, "requested_queued") or std.mem.eql(u8, status, "completed_late") or listen_closed,
        .is_error = std.mem.eql(u8, status, "unknown") or std.mem.eql(u8, status, "not_cancellable"),
    });
}

/// Records a completed request id in a fixed-size ring for late cancellation classification.
pub fn rememberCompletedRequest(server: anytype, request_id: correlation.RequestId, method: []const u8) void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (request_id.kind == .absent) return;
    const digest = stringIdDigest(request_id);
    dispatch.lockProtocol(server);
    defer dispatch.unlockProtocol(server);
    const index: usize = @intCast(server.completed_request_count % @as(u64, server.completed_requests.len));
    const slot = &server.completed_requests[index];
    slot.* = .{ .kind = request_id.kind, .integer = request_id.integer, .string_digest = digest };
    slot.method_len = @min(method.len, slot.method.len);
    @memcpy(slot.method[0..slot.method_len], method[0..slot.method_len]);
    server.completed_request_count +|= 1;
}

/// Finds the method for a recently completed request id, if still retained,
/// copying it into `buf` because a worker may reuse the ring slot afterwards.
fn completedRequestMethod(server: anytype, request_id: correlation.RequestId, buf: *[64]u8) ?[]const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const digest = stringIdDigest(request_id);
    dispatch.lockProtocol(server);
    defer dispatch.unlockProtocol(server);
    const retained: usize = @intCast(@min(server.completed_request_count, @as(u64, server.completed_requests.len)));
    var offset: usize = 0;
    while (offset < retained) : (offset += 1) {
        const index: usize = @intCast((server.completed_request_count - 1 - @as(u64, offset)) % @as(u64, server.completed_requests.len));
        const slot = &server.completed_requests[index];
        if (slot.matches(request_id, &digest)) {
            @memcpy(buf[0..slot.method_len], slot.method[0..slot.method_len]);
            return buf[0..slot.method_len];
        }
    }
    return null;
}

/// Records a cancellation event through the observability recorder when present.
fn recordCancellationEvent(server: anytype, status: []const u8, request_id: correlation.RequestId, method: ?[]const u8) void {
    if (server.observability) |recorder| {
        recorder.recordCancellation(status, request_id.typeName(), request_id.valueString(), method);
    }
}

/// Returns whether a request handled on the dispatcher thread can
/// cooperatively observe cancellation.
pub fn isCancellableMethod(method: []const u8) bool {
    _ = method;
    // Requests handled on the dispatcher thread block that thread, so a
    // notifications/cancelled for them cannot be read until they return; they
    // get no live token. Cancellable tools/call requests run on a tool worker
    // instead and adopt the worker's dispatcher-controlled token. Runtime jobs
    // remain cancellable through tasks/cancel.
    return false;
}

/// Extracts the target request id from an MCP cancellation notification.
fn cancellationTargetId(params: ?std.json.Value) ?correlation.RequestId {
    return correlation.RequestId.from(cancellationTargetRequestId(params) orelse return null);
}

/// The JSON-RPC `requestId` a cancellation notification names, borrowed from `params`.
fn cancellationTargetRequestId(params: ?std.json.Value) ?types.RequestId {
    const value = params orelse return null;
    if (value != .object) return null;
    const raw_id = value.object.get("requestId") orelse return null;
    return switch (raw_id) {
        .integer => |integer| .{ .integer = integer },
        .string => |string| .{ .string = string },
        else => null,
    };
}

/// Extracts the optional human-readable cancellation reason.
fn cancellationReason(params: ?std.json.Value) ?[]const u8 {
    const value = params orelse return null;
    if (value != .object) return null;
    const reason = value.object.get("reason") orelse return null;
    return if (reason == .string) reason.string else null;
}

/// Compares normalized MCP request ids without conflating integer and string forms.
fn requestIdEqual(left: correlation.RequestId, right: correlation.RequestId) bool {
    return left.eql(right);
}
