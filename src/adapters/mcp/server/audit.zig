//! Audit records of the first-party server: the sink append that never fails
//! a request or touches stdout, the record built for each outbound JSON-RPC
//! message after serialization, and the correlation fields a record carries.
//!
//! Functions take the server as `anytype` (always `*Server`) so this module
//! never imports server.zig.
const std = @import("std");
const mcp = @import("mcp");

const app_ports = @import("../../../app/ports.zig");
const correlation = @import("../correlation.zig");
const request_context = @import("request_context.zig");

const jsonrpc = mcp.jsonrpc;

/// Appends an audit record when audit logging is enabled; audit failures never touch stdout or fail the request.
pub fn appendAudit(server: anytype, allocator: std.mem.Allocator, event: app_ports.AuditEvent) void {
    const sink = server.audit_sink orelse return;
    sink.append(allocator, event) catch |err| {
        if (server.observability) |recorder| recorder.recordAuditWriteError(@errorName(err));
        return;
    };
    if (server.observability) |recorder| recorder.recordAuditWriteOk();
}

/// Appends the audit record for an outbound JSON-RPC message after
/// serialization. The record's request id text lives in this frame for the
/// whole append: an integer id is rendered into `request_id`, and the event
/// only borrows that rendering.
pub fn appendOutboundAudit(server: anytype, allocator: std.mem.Allocator, message: jsonrpc.Message, payload: []const u8) void {
    if (server.audit_sink == null) return;
    var request_id: correlation.RequestId = .absent();
    appendAudit(server, allocator, auditEventForOutboundMessage(server, message, payload, &request_id));
}

/// Builds the audit record for an outbound JSON-RPC message after
/// serialization. The message's id is normalized into `request_id`, which the
/// caller owns: the returned event's `mcp_request_id_value` points into it, so
/// it must stay alive, and unmoved, for as long as the event is used. (The
/// record used to point at a `RequestId` local to this function, and audit
/// lines for integer ids carried whatever the stack held by then.)
pub fn auditEventForOutboundMessage(server: anytype, message: jsonrpc.Message, payload: []const u8, request_id: *correlation.RequestId) app_ports.AuditEvent {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const active = request_context.currentCorrelation(server);
    const corr = if (active) |context| auditCorrelation(context) else null;
    request_id.* = switch (message) {
        .request => |request| .from(request.id),
        .notification => .absent(),
        .response => |response| .from(response.id),
        .error_response => |err| .fromOptional(err.id),
    };
    return switch (message) {
        .request => |request| .{
            .event = "request",
            .direction = "outbound",
            .transport = server.transport_name,
            .mcp_method = request.method,
            .mcp_request_id_type = request_id.typeName(),
            .mcp_request_id_value = request_id.valueString(),
            .correlation = corr,
            .payload = payload,
        },
        .notification => |notification| .{
            .event = "notification",
            .direction = "outbound",
            .transport = server.transport_name,
            .mcp_method = notification.method,
            .correlation = corr,
            .payload = payload,
        },
        .response => .{
            .event = "response",
            .direction = "outbound",
            .transport = server.transport_name,
            .mcp_method = if (active) |context| context.mcp_method else null,
            .mcp_request_id_type = request_id.typeName(),
            .mcp_request_id_value = request_id.valueString(),
            .correlation = corr,
            .tool_name = if (active) |context| context.tool_name else null,
            .ok = true,
            .payload = payload,
        },
        .error_response => .{
            .event = "response",
            .direction = "outbound",
            .transport = server.transport_name,
            .mcp_method = if (active) |context| context.mcp_method else null,
            .mcp_request_id_type = request_id.typeName(),
            .mcp_request_id_value = request_id.valueString(),
            .correlation = corr,
            .tool_name = if (active) |context| context.tool_name else null,
            .ok = false,
            .is_error = true,
            .payload = payload,
        },
    };
}

/// Captures adapter correlation metadata for the audit sink.
pub fn auditCorrelation(context: *const correlation.Context) app_ports.AuditCorrelation {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return .{
        .schema_version = 1,
        .mcp_request_id_type = context.request_id.typeName(),
        .mcp_request_id_value = context.request_id.valueString(),
        .mcp_method = context.mcp_method,
        .tool_name = context.tool_name,
        .trace_id = context.traceId(),
        .span_id = context.spanId(),
        .parent_span_id = context.parent_span_id,
        .tool_call_id = context.toolCallId(),
    };
}
