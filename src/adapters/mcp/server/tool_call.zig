//! `tools/call` for the first-party server: runs the registered tool handler
//! under the runtime lock with the request's correlation installed, projects
//! its result (or a structured handler-failure result), names the
//! replacement of a retired tool id, and carries the MCP 2026-07-28 multi
//! round-trip exchange (server/mrtr.zig): verified `inputResponses` and
//! `requestState` in, an `InputRequiredResult` out.
//!
//! Functions take the server as `anytype` (always `*Server`) so this module
//! never imports server.zig; server.zig routes requests here.
const std = @import("std");
const mcp = @import("mcp");

const app_ports = @import("../../../app/ports.zig");
const correlation = @import("../correlation.zig");
const tool_errors = @import("../errors.zig");
const dispatch = @import("dispatch.zig");
const json_helpers = @import("json_helpers.zig");
const mrtr = @import("mrtr.zig");
const protocol_client = @import("protocol_client.zig");
const request_context = @import("request_context.zig");
const retired_tools = @import("retired_tools.zig");

const jsonrpc = mcp.jsonrpc;

/// Handles the tools call request and sends the JSON-RPC response or error.
///
/// A 2026-07-28 call may end with an `InputRequiredResult` instead of the
/// tool result (server/mrtr.zig): its `inputResponses` and `requestState`
/// are checked before the tool runs (a state that fails verification is
/// invalid params), and a tool that asks the client for input through the
/// protocol helper gets the verified answer or leaves a pending input
/// request that replaces its result.
pub fn handleToolsCall(server: anytype, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request, request_correlation: *correlation.Context) !void {
    const tool_name = mcp.tools.getString(request.params, "name") orelse "";
    request_correlation.setToolName(tool_name);

    if (server.tools.get(tool_name)) |tool| {
        // `arguments` is an object by the tool's published inputSchema; an
        // array, string, number, or boolean is refused here, before any
        // handler runs, instead of being read as "no arguments".
        const arguments: ?std.json.Value = switch (callArguments(request.params)) {
            .accepted => |accepted| accepted,
            .not_an_object => |actual| {
                request_context.logWithCorrelation(server, io, request_correlation, "Tool arguments are not a JSON object");
                return sendArgumentError(server, io, allocator, request, tool_name, "object", actual, request_correlation);
            },
        };
        var tool_arena = std.heap.ArenaAllocator.init(allocator);
        defer tool_arena.deinit();
        const tool_allocator = tool_arena.allocator();
        var exchange_arena = std.heap.ArenaAllocator.init(allocator);
        defer exchange_arena.deinit();
        var exchange: mrtr.Exchange = undefined;
        if (server.requestEra() == .modern) {
            exchange = .{
                .target = mrtr.targetDigest(request.method, tool_name),
                .key = mrtrKey(server, io),
                .now_ms = request_context.wallClockMs(io),
                .allocator = exchange_arena.allocator(),
            };
            switch (mrtr.parseEnvelope(request.params)) {
                .invalid => |message| return server.sendInvalidParams(io, allocator, request.id, message),
                .ok => |envelope| {
                    exchange.input_responses = envelope.input_responses;
                    if (envelope.request_state) |state| {
                        const key = exchange.key orelse return server.sendInvalidParams(io, allocator, request.id, "requestState cannot be verified: this server process has no request-state key");
                        switch (mrtr.verifyState(key, exchange.now_ms, exchange.target, state)) {
                            .invalid => |message| return server.sendInvalidParams(io, allocator, request.id, message),
                            .ok => |binding| exchange.verified_binding = binding,
                        }
                    }
                },
            }
            if (request_context.activeRequestSlot(server).*) |*active| active.mrtr = &exchange;
        }
        defer if (request_context.activeRequestSlot(server).*) |*active| {
            active.mrtr = null;
        };
        const correlation_restore = request_context.installCorrelation(server, request_correlation);
        defer correlation_restore.restore();
        // Tool handlers touch shared runtime state, so they run under the
        // runtime lock; a handler releases it around blocking waits through
        // its cancellation token (see dispatch.beginBlocking).
        const runtime_guard = dispatch.lockRuntime(server, io);
        const handler_result = tool.handler(tool.user_data, server, io, tool_allocator, arguments);
        runtime_guard.release();
        const tool_result = handler_result catch |err| {
            request_context.logWithCorrelation(server, io, request_correlation, "Tool handler failed");
            // A handler that refuses its input is an argument problem the
            // caller can fix, not a server fault: it gets the same
            // `argument_error` shape the argument validator produces.
            if (err == error.InvalidArguments) {
                return sendArgumentError(server, io, allocator, request, tool_name, "arguments the tool accepts (see its inputSchema)", "a value the tool rejected", request_correlation);
            }
            try sendToolHandlerErrorResponse(server, io, allocator, request, tool_name, err, request_correlation);
            return;
        };
        defer if (tool.deinit_result) |deinit_result| deinit_result(tool_allocator, tool_result);
        if (server.requestEra() == .modern) switch (exchange.outcome) {
            .none => {},
            .rejected => |message| return server.sendInvalidParams(io, allocator, request.id, message),
            .input_required => |pending| return sendInputRequired(server, io, allocator, request, pending, request_correlation),
        };
        try sendToolResult(server, io, allocator, request, tool_result, request_correlation);
    } else {
        request_context.logWithCorrelation(server, io, request_correlation, "Tool not found");
        // A retired id keeps the same error code but names its replacement call.
        var answer_arena = std.heap.ArenaAllocator.init(allocator);
        defer answer_arena.deinit();
        const retired = try retired_tools.answer(answer_arena.allocator(), tool_name);
        const error_response = if (retired) |found|
            jsonrpc.createErrorResponse(request.id, jsonrpc.ErrorCode.INVALID_PARAMS, found.message, found.data)
        else
            jsonrpc.createInvalidParams(request.id, "Tool not found");
        try server.sendResponse(io, allocator, .{ .error_response = error_response });
    }
}

/// What a `tools/call` carries as `arguments`.
const CallArguments = union(enum) {
    /// An object, or null when the member is absent or JSON `null`.
    accepted: ?std.json.Value,
    /// Any other JSON type, named for the error result.
    not_an_object: []const u8,
};

/// Reads the `arguments` member of `tools/call` params. Absent and `null`
/// both mean "no arguments"; only an object is otherwise acceptable.
fn callArguments(params: ?std.json.Value) CallArguments {
    const members = switch (params orelse return .{ .accepted = null }) {
        .object => |object| object,
        else => return .{ .accepted = null },
    };
    const raw = members.get("arguments") orelse return .{ .accepted = null };
    return switch (raw) {
        .null => .{ .accepted = null },
        .object => .{ .accepted = raw },
        .array => .{ .not_an_object = "array" },
        .string => .{ .not_an_object = "string" },
        .bool => .{ .not_an_object = "boolean" },
        .integer, .float, .number_string => .{ .not_an_object = "number" },
    };
}

/// Projects a tool result into the `tools/call` response (content, isError,
/// structuredContent, and the correlation `_meta`) and sends it.
fn sendToolResult(server: anytype, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request, tool_result: mcp.tools.ToolResult, request_correlation: *const correlation.Context) !void {
    // Ownership handoff: while building, the array is freed on any early
    // error. Once placed in `result`, `deinitToolCallResponseObject`
    // owns its cleanup instead, so the flag disarms this fallback.
    var content_array: std.json.Array = .init(allocator);
    var content_array_in_result = false;
    defer if (!content_array_in_result) json_helpers.deinitBorrowedJsonContainers(allocator, .{ .array = content_array });
    for (tool_result.content) |content_item| {
        try json_helpers.appendToolContentValue(allocator, &content_array, content_item);
    }

    var result: std.json.ObjectMap = .empty;
    defer json_helpers.deinitToolCallResponseObject(allocator, &result);
    try result.put(allocator, "content", .{ .array = content_array });
    content_array_in_result = true;
    try result.put(allocator, "isError", .{ .bool = tool_result.is_error });
    if (tool_result.structuredContent) |sc| {
        try result.put(allocator, "structuredContent", sc);
    }
    try request_correlation.putMeta(allocator, &result);

    const response = jsonrpc.createResponse(request.id, .{ .object = result });
    try server.sendResponse(io, allocator, .{ .response = response });
}

/// Answers a call whose `arguments` as a whole were refused with an
/// `argument_error` tool result (code `invalid_arguments`, `isError:true`),
/// built in a response arena that ends with this call.
fn sendArgumentError(server: anytype, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request, tool_name: []const u8, expected: []const u8, actual: []const u8, request_correlation: *const correlation.Context) !void {
    var response_arena = std.heap.ArenaAllocator.init(allocator);
    defer response_arena.deinit();
    const rejected = try tool_errors.argument(response_arena.allocator(), tool_name, "invalid_arguments", null, expected, actual);
    try sendToolResult(server, io, allocator, request, rejected, request_correlation);
}

/// Answers a 2026-07-28 call with an `InputRequiredResult` for `pending`
/// (the correlation `_meta` included); `sendResponse` adds the serverInfo.
fn sendInputRequired(server: anytype, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request, pending: mrtr.InputRequired, request_correlation: *const correlation.Context) !void {
    var response_arena = std.heap.ArenaAllocator.init(allocator);
    defer response_arena.deinit();
    const response_allocator = response_arena.allocator();
    var result = try mrtr.inputRequiredValue(response_allocator, pending);
    try request_correlation.putMeta(response_allocator, &result);
    request_context.logWithCorrelation(server, io, request_correlation, "Answered with input_required");
    const response = jsonrpc.createResponse(request.id, .{ .object = result });
    try server.sendResponse(io, allocator, .{ .response = response });
}

/// The per-process `requestState` key, drawn from secure randomness on
/// first use; null when the platform cannot supply it.
fn mrtrKey(server: anytype, io: std.Io) ?[mrtr.key_len]u8 {
    {
        dispatch.lockProtocol(server);
        defer dispatch.unlockProtocol(server);
        if (server.mrtr_key) |key| return key;
    }
    // Drawn outside the spin lock; the first key stored wins.
    var fresh: [mrtr.key_len]u8 = undefined;
    io.randomSecure(&fresh) catch return null;
    dispatch.lockProtocol(server);
    defer dispatch.unlockProtocol(server);
    if (server.mrtr_key) |key| return key;
    server.mrtr_key = fresh;
    return fresh;
}

/// Answers a protocol helper request from a tool running for a 2026-07-28
/// request (server/mrtr.zig). The helper must name its `input_key`, the
/// request must be a `tools/call`, and the client must have declared the
/// feature for this request (form-mode elicitation); otherwise the helper
/// is `unsupported` and the tool takes its fallback.
pub fn resolveModernInput(server: anytype, allocator: std.mem.Allocator, request: app_ports.ProtocolRequest) !app_ports.ProtocolResponse {
    const active = request_context.activeRequestSlot(server).* orelse return modernInputUnsupported(protocol_client.modern_unsupported_reason);
    const exchange = active.mrtr orelse return modernInputUnsupported(protocol_client.modern_unsupported_reason);
    if (request.input_key.len == 0) return modernInputUnsupported(protocol_client.modern_unsupported_reason);
    const declared = switch (request.feature) {
        .elicitation => mrtr.supportsFormElicitation(active.request_era.client_capabilities),
    };
    if (!declared) return modernInputUnsupported("the MCP 2026-07-28 request did not declare form-mode elicitation in io.modelcontextprotocol/clientCapabilities");
    return mrtr.resolve(exchange, allocator, request);
}

fn modernInputUnsupported(reason: []const u8) app_ports.ProtocolResponse {
    return .{ .supported = false, .used = false, .status = .unsupported, .unavailable_reason = reason };
}

/// Sends a structured tools/call error response using transient JSON owned by the response arena.
fn sendToolHandlerErrorResponse(server: anytype, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request, tool_name: []const u8, err: anyerror, request_correlation: *const correlation.Context) !void {
    var response_arena = std.heap.ArenaAllocator.init(allocator);
    defer response_arena.deinit();
    const response_allocator = response_arena.allocator();

    var content_array: std.json.Array = .init(response_allocator);
    // Client-visible content carries the coarsened, protocol-stable error
    // kind, never the raw Zig `@errorName` (LOW-1). The raw name stays in the
    // stderr log only (logged by the caller before this fallback runs).
    try json_helpers.appendToolContentValue(response_allocator, &content_array, .{ .text = .{ .text = tool_errors.kindForError(err) } });

    var result: std.json.ObjectMap = .empty;
    try result.put(response_allocator, "content", .{ .array = content_array });
    try result.put(response_allocator, "isError", .{ .bool = true });
    try result.put(response_allocator, "structuredContent", try toolHandlerErrorValue(response_allocator, tool_name, err));
    try request_correlation.putMeta(response_allocator, &result);

    const response = jsonrpc.createResponse(request.id, .{ .object = result });
    try server.sendResponse(io, allocator, .{ .response = response });
}

/// Returns the structured JSON payload for a failed tool callback.
fn toolHandlerErrorValue(allocator: std.mem.Allocator, tool_name: []const u8, err: anyerror) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return tool_errors.valueFromErrorKindOnly(allocator, .{
        .tool = tool_name,
        .operation = "dispatch_tool",
        .phase = "tool_handler",
        .code = "unexpected_tool_handler_error",
        .category = "server_state",
        .resolution = "Inspect zigars stderr logs, fix the tool handler failure, then retry. Expected user errors should return structured tool_error results before this fallback.",
    }, err);
}
