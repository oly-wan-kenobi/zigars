//! Requests the first-party server answers from what bootstrap registered:
//! `tools/list`, `resources/list`, `resources/read`,
//! `resources/templates/list`, `prompts/list`, and `prompts/get`. Lists page
//! through server/pagination.zig and carry 2026-07-28 cache hints for modern
//! requests; resource and prompt handlers run against a per-request arena,
//! with their registered deinit contracts applied before it is released.
//!
//! Functions take the server as `anytype` (always `*Server`) so this module
//! never imports server.zig; server.zig routes requests here.
const std = @import("std");
const mcp = @import("mcp");

const era = @import("era.zig");
const pagination = @import("pagination.zig");
const tool_errors = @import("../errors.zig");

const jsonrpc = mcp.jsonrpc;
const types = mcp.types;

/// Adds `ttlMs` and `cacheScope` to a cacheable result when the running
/// request is modern; legacy results stay unchanged.
fn putModernCacheHint(server: anytype, allocator: std.mem.Allocator, result: *std.json.ObjectMap, hint: era.CacheHint) !void {
    if (server.requestEra() != .modern) return;
    try era.putCacheHint(allocator, result, hint);
}

/// Handles the tools list request and sends the JSON-RPC response or error.
///
/// The order is deterministic: registration order (`tools` is an array
/// hash map, and registration walks the manifest in a fixed order), the
/// same for every request and every process with the same `--profile`, as
/// MCP 2026-07-28 asks for client-side and prompt caching. A modern result
/// carries cache hints and no `execution` member (removed in 2026-07-28).
pub fn handleToolsList(server: anytype, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request) !void {
    // Translate internal outcomes into protocol-facing responses without leaking internal details.
    var response_arena = std.heap.ArenaAllocator.init(allocator);
    defer response_arena.deinit();
    const response_allocator = response_arena.allocator();
    const page = pagination.fromParams(request.params) catch return server.sendInvalidParams(io, allocator, request.id, pagination.invalid_cursor_message);
    const modern = server.requestEra() == .modern;

    var tools_array: std.json.Array = .init(response_allocator);

    var iter = server.tools.iterator();
    var index: usize = 0;
    while (iter.next()) |entry| : (index += 1) {
        if (!pagination.shouldIncludeIndex(page, index)) continue;
        const tool = entry.value_ptr.*;
        var tool_obj: std.json.ObjectMap = .empty;
        try tool_obj.put(response_allocator, "name", .{ .string = tool.name });
        if (tool.description) |desc| {
            try tool_obj.put(response_allocator, "description", .{ .string = desc });
        }
        if (tool.title) |t| {
            try tool_obj.put(response_allocator, "title", .{ .string = t });
        }

        // Schemas are complete JSON Schema objects owned by the tool
        // registration; emit them verbatim so no keyword is dropped.
        if (tool.inputSchema) |schema| {
            try tool_obj.put(response_allocator, "inputSchema", schema);
        } else {
            var input_schema: std.json.ObjectMap = .empty;
            try input_schema.put(response_allocator, "type", .{ .string = "object" });
            try tool_obj.put(response_allocator, "inputSchema", .{ .object = input_schema });
        }
        if (tool.outputSchema) |schema| try tool_obj.put(response_allocator, "outputSchema", schema);

        if (tool.annotations) |ann| {
            var ann_obj: std.json.ObjectMap = .empty;
            if (ann.title) |t| try ann_obj.put(response_allocator, "title", .{ .string = t });
            try ann_obj.put(response_allocator, "readOnlyHint", .{ .bool = ann.readOnlyHint });
            try ann_obj.put(response_allocator, "destructiveHint", .{ .bool = ann.destructiveHint });
            try ann_obj.put(response_allocator, "idempotentHint", .{ .bool = ann.idempotentHint });
            try ann_obj.put(response_allocator, "openWorldHint", .{ .bool = ann.openWorldHint });
            try tool_obj.put(response_allocator, "annotations", .{ .object = ann_obj });
        }

        // `execution` (task support) is legacy vocabulary; 2026-07-28 removed it.
        const execution = if (modern) null else tool.execution;
        if (execution) |exec| {
            var exec_obj: std.json.ObjectMap = .empty;
            if (exec.taskSupport) |ts| {
                try exec_obj.put(response_allocator, "taskSupport", .{ .string = ts });
            }
            try tool_obj.put(response_allocator, "execution", .{ .object = exec_obj });
        }

        try tools_array.append(.{ .object = tool_obj });
    }

    var result: std.json.ObjectMap = .empty;
    try result.put(response_allocator, "tools", .{ .array = tools_array });
    try pagination.maybePutNextCursor(response_allocator, &result, page, server.tools.count());
    try putModernCacheHint(server, response_allocator, &result, era.registry_hint);

    const response = jsonrpc.createResponse(request.id, .{ .object = result });
    try server.sendResponse(io, allocator, .{ .response = response });
}

/// Handles the resources list request and sends the JSON-RPC response or error.
pub fn handleResourcesList(server: anytype, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request) !void {
    // Translate internal outcomes into protocol-facing responses without leaking internal details.
    var response_arena = std.heap.ArenaAllocator.init(allocator);
    defer response_arena.deinit();
    const response_allocator = response_arena.allocator();
    const page = pagination.fromParams(request.params) catch return server.sendInvalidParams(io, allocator, request.id, pagination.invalid_cursor_message);

    var resources_array: std.json.Array = .init(response_allocator);

    var iter = server.resources.iterator();
    var index: usize = 0;
    while (iter.next()) |entry| : (index += 1) {
        if (!pagination.shouldIncludeIndex(page, index)) continue;
        const resource = entry.value_ptr.*;
        var resource_obj: std.json.ObjectMap = .empty;
        try resource_obj.put(response_allocator, "uri", .{ .string = resource.uri });
        try resource_obj.put(response_allocator, "name", .{ .string = resource.name });
        if (resource.title) |t| {
            try resource_obj.put(response_allocator, "title", .{ .string = t });
        }
        if (resource.description) |desc| {
            try resource_obj.put(response_allocator, "description", .{ .string = desc });
        }
        if (resource.mimeType) |mime| {
            try resource_obj.put(response_allocator, "mimeType", .{ .string = mime });
        }
        if (resource.size) |s| {
            try resource_obj.put(response_allocator, "size", .{ .integer = @intCast(s) });
        }
        try resources_array.append(.{ .object = resource_obj });
    }

    var result: std.json.ObjectMap = .empty;
    try result.put(response_allocator, "resources", .{ .array = resources_array });
    try pagination.maybePutNextCursor(response_allocator, &result, page, server.resources.count());
    try putModernCacheHint(server, response_allocator, &result, era.resource_list_hint);

    const response = jsonrpc.createResponse(request.id, .{ .object = result });
    try server.sendResponse(io, allocator, .{ .response = response });
}

/// Handles the resources read request and sends the JSON-RPC response or error.
///
/// Every handler call runs against a per-request arena, mirroring the
/// `tool_arena` in `handleToolsCall`: resource builders assemble transient
/// `std.json` trees (and the dynamic handler parses source files) before
/// serializing them to owned text, and those intermediates have no
/// individual owner. The registered deinit contracts
/// (`resource_content_deinits`, `dynamic_resource_deinit`) still run against
/// the same arena allocator so a handler's documented cleanup stays coherent;
/// the arena then reclaims everything else at the end of the request.
pub fn handleResourcesRead(server: anytype, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request) !void {
    const uri = mcp.tools.getString(request.params, "uri") orelse "";

    var resource_arena = std.heap.ArenaAllocator.init(allocator);
    defer resource_arena.deinit();
    const resource_allocator = resource_arena.allocator();

    if (server.resources.get(uri)) |resource| {
        const content = resource.handler(resource.user_data, io, resource_allocator, uri) catch |err| {
            const error_response = jsonrpc.createInternalError(request.id, try resourceHandlerErrorValue(resource_allocator, uri, err));
            try server.sendResponse(io, allocator, .{ .error_response = error_response });
            return;
        };
        defer if (server.resource_content_deinits.get(uri)) |deinit_content| deinit_content(resource_allocator, content);
        try sendResourceContents(server, io, allocator, resource_allocator, request.id, uri, content);
    } else if (server.dynamic_resource_handler) |handler| {
        const content = handler(server.dynamic_resource_user_data, io, resource_allocator, uri) catch |err| {
            // Any dynamic-handler failure (NotFound, ReadFailed, AccessDenied,
            // …) collapses to one invalid-params response, mirroring the
            // no-handler "Resource not found" branch below: a URI the fallback
            // handler cannot resolve or read is a client-addressing outcome, not
            // an internal fault in an advertised resource (the registered path
            // above does surface a structured internal error). Fine-grained
            // detail is not lost where it matters — production handlers in
            // src/adapters/mcp/resources.zig emit structured resource_error
            // payloads as resource *content* for the failures they can describe,
            // so only a bare miss reaches this catch. The value below is otherwise
            // unused; it is built only so an OOM while preparing diagnostics still
            // propagates via `try` — createInvalidParams does not allocate and
            // sendResponse swallows serialization OOM, making this the sole
            // OOM-propagation point on this path.
            _ = try resourceHandlerErrorValue(resource_allocator, uri, err);
            const error_response = jsonrpc.createInvalidParams(request.id, "Dynamic resource not found or could not be read");
            try server.sendResponse(io, allocator, .{ .error_response = error_response });
            return;
        };
        defer if (server.dynamic_resource_deinit) |deinit_content| deinit_content(resource_allocator, content);
        try sendResourceContents(server, io, allocator, resource_allocator, request.id, uri, content);
    } else {
        const error_response = jsonrpc.createInvalidParams(request.id, "Resource not found");
        try server.sendResponse(io, allocator, .{ .error_response = error_response });
    }
}

/// Projects one resource content block into a `resources/read` result and
/// sends it. The JSON containers live in `response_allocator` (the request
/// arena); `allocator` is only used for serialization in `sendResponse`.
fn sendResourceContents(
    server: anytype,
    io: std.Io,
    allocator: std.mem.Allocator,
    response_allocator: std.mem.Allocator,
    id: types.RequestId,
    uri: []const u8,
    content: mcp.resources.ResourceContent,
) !void {
    var contents_array: std.json.Array = .init(response_allocator);
    var content_obj: std.json.ObjectMap = .empty;
    try content_obj.put(response_allocator, "uri", .{ .string = uri });
    if (content.text) |text| try content_obj.put(response_allocator, "text", .{ .string = text });
    if (content.blob) |blob| try content_obj.put(response_allocator, "blob", .{ .string = blob });
    if (content.mimeType) |mime| try content_obj.put(response_allocator, "mimeType", .{ .string = mime });
    try contents_array.append(.{ .object = content_obj });

    var result: std.json.ObjectMap = .empty;
    try result.put(response_allocator, "contents", .{ .array = contents_array });
    try putModernCacheHint(server, response_allocator, &result, era.resourceReadHint(uri));

    const response = jsonrpc.createResponse(id, .{ .object = result });
    try server.sendResponse(io, allocator, .{ .response = response });
}

/// Returns the structured JSON payload for a failed resource callback.
fn resourceHandlerErrorValue(allocator: std.mem.Allocator, uri: []const u8, err: anyerror) !std.json.Value {
    // Keep resource response shaping centralized so capability contracts remain stable.
    return tool_errors.valueFromErrorKindOnly(allocator, .{
        .tool = "resources/read",
        .operation = "read_resource",
        .phase = "resource_handler",
        .code = "unexpected_resource_handler_error",
        .category = "server_state",
        .resolution = "Inspect zigars stderr logs, fix the resource handler failure, then retry.",
        .details = &.{.{ .key = "resource_uri", .value = .{ .string = uri } }},
    }, err);
}

/// Handles the resource templates list request and sends the JSON-RPC response or error.
pub fn handleResourceTemplatesList(server: anytype, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request) !void {
    // Translate internal outcomes into protocol-facing responses without leaking internal details.
    var response_arena = std.heap.ArenaAllocator.init(allocator);
    defer response_arena.deinit();
    const response_allocator = response_arena.allocator();
    const page = pagination.fromParams(request.params) catch return server.sendInvalidParams(io, allocator, request.id, pagination.invalid_cursor_message);

    var templates_array: std.json.Array = .init(response_allocator);

    var iter = server.resource_templates.iterator();
    var index: usize = 0;
    while (iter.next()) |entry| : (index += 1) {
        if (!pagination.shouldIncludeIndex(page, index)) continue;
        const template = entry.value_ptr.*;
        var template_obj: std.json.ObjectMap = .empty;
        try template_obj.put(response_allocator, "uriTemplate", .{ .string = template.uriTemplate });
        try template_obj.put(response_allocator, "name", .{ .string = template.name });
        if (template.title) |t| {
            try template_obj.put(response_allocator, "title", .{ .string = t });
        }
        if (template.description) |desc| {
            try template_obj.put(response_allocator, "description", .{ .string = desc });
        }
        if (template.mimeType) |mime| {
            try template_obj.put(response_allocator, "mimeType", .{ .string = mime });
        }
        try templates_array.append(.{ .object = template_obj });
    }

    var result: std.json.ObjectMap = .empty;
    try result.put(response_allocator, "resourceTemplates", .{ .array = templates_array });
    try pagination.maybePutNextCursor(response_allocator, &result, page, server.resource_templates.count());
    try putModernCacheHint(server, response_allocator, &result, era.registry_hint);

    const response = jsonrpc.createResponse(request.id, .{ .object = result });
    try server.sendResponse(io, allocator, .{ .response = response });
}

/// Handles the prompts list request and sends the JSON-RPC response or error.
pub fn handlePromptsList(server: anytype, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request) !void {
    // Translate internal outcomes into protocol-facing responses without leaking internal details.
    var response_arena = std.heap.ArenaAllocator.init(allocator);
    defer response_arena.deinit();
    const response_allocator = response_arena.allocator();
    const page = pagination.fromParams(request.params) catch return server.sendInvalidParams(io, allocator, request.id, pagination.invalid_cursor_message);

    var prompts_array: std.json.Array = .init(response_allocator);

    var iter = server.prompts.iterator();
    var index: usize = 0;
    while (iter.next()) |entry| : (index += 1) {
        if (!pagination.shouldIncludeIndex(page, index)) continue;
        const prompt = entry.value_ptr.*;
        var prompt_obj: std.json.ObjectMap = .empty;
        try prompt_obj.put(response_allocator, "name", .{ .string = prompt.name });
        if (prompt.description) |desc| {
            try prompt_obj.put(response_allocator, "description", .{ .string = desc });
        }
        if (prompt.title) |t| {
            try prompt_obj.put(response_allocator, "title", .{ .string = t });
        }

        if (prompt.arguments) |args| {
            var args_array: std.json.Array = .init(response_allocator);
            for (args) |arg| {
                var arg_obj: std.json.ObjectMap = .empty;
                try arg_obj.put(response_allocator, "name", .{ .string = arg.name });
                if (arg.title) |t| {
                    try arg_obj.put(response_allocator, "title", .{ .string = t });
                }
                if (arg.description) |d| {
                    try arg_obj.put(response_allocator, "description", .{ .string = d });
                }
                try arg_obj.put(response_allocator, "required", .{ .bool = arg.required });
                try args_array.append(.{ .object = arg_obj });
            }
            try prompt_obj.put(response_allocator, "arguments", .{ .array = args_array });
        }

        try prompts_array.append(.{ .object = prompt_obj });
    }

    var result: std.json.ObjectMap = .empty;
    try result.put(response_allocator, "prompts", .{ .array = prompts_array });
    try pagination.maybePutNextCursor(response_allocator, &result, page, server.prompts.count());
    try putModernCacheHint(server, response_allocator, &result, era.registry_hint);

    const response = jsonrpc.createResponse(request.id, .{ .object = result });
    try server.sendResponse(io, allocator, .{ .response = response });
}

/// Handles the prompts get request and sends the JSON-RPC response or error.
pub fn handlePromptsGet(server: anytype, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request) !void {
    // Translate internal outcomes into protocol-facing responses without leaking internal details.
    const prompt_name = mcp.tools.getString(request.params, "name") orelse "";
    const arguments: ?std.json.Value = if (mcp.tools.getObject(request.params, "arguments")) |object| .{ .object = object } else null;

    if (server.prompts.get(prompt_name)) |prompt| {
        // Same per-request arena contract as resources/read: the prompt
        // handler and the response projection share one arena, and the
        // registered deinit contract runs against it before it is released.
        var response_arena = std.heap.ArenaAllocator.init(allocator);
        defer response_arena.deinit();
        const response_allocator = response_arena.allocator();

        const messages = prompt.handler(prompt.user_data, io, response_allocator, arguments) catch |err| {
            const error_response = jsonrpc.createInternalError(request.id, try promptHandlerErrorValue(response_allocator, prompt_name, err));
            try server.sendResponse(io, allocator, .{ .error_response = error_response });
            return;
        };
        defer if (server.prompt_message_deinits.get(prompt_name)) |deinit_messages| deinit_messages(response_allocator, messages);

        var messages_array: std.json.Array = .init(response_allocator);
        for (messages) |msg| {
            var msg_obj: std.json.ObjectMap = .empty;
            try msg_obj.put(response_allocator, "role", .{ .string = msg.role.toString() });
            var content_obj: std.json.ObjectMap = .empty;
            switch (msg.content) {
                .text => |text| {
                    try content_obj.put(response_allocator, "type", .{ .string = "text" });
                    try content_obj.put(response_allocator, "text", .{ .string = text.text });
                },
                .image => |img| {
                    try content_obj.put(response_allocator, "type", .{ .string = "image" });
                    try content_obj.put(response_allocator, "data", .{ .string = img.data });
                    try content_obj.put(response_allocator, "mimeType", .{ .string = img.mimeType });
                },
                .audio => |aud| {
                    try content_obj.put(response_allocator, "type", .{ .string = "audio" });
                    try content_obj.put(response_allocator, "data", .{ .string = aud.data });
                    try content_obj.put(response_allocator, "mimeType", .{ .string = aud.mimeType });
                },
                .resource_link => |link| {
                    try content_obj.put(response_allocator, "type", .{ .string = "resource_link" });
                    try content_obj.put(response_allocator, "uri", .{ .string = link.uri });
                    try content_obj.put(response_allocator, "name", .{ .string = link.name });
                },
                .resource => |res| {
                    try content_obj.put(response_allocator, "type", .{ .string = "resource" });
                    var res_inner: std.json.ObjectMap = .empty;
                    try res_inner.put(response_allocator, "uri", .{ .string = res.resource.uri });
                    if (res.resource.text) |text| try res_inner.put(response_allocator, "text", .{ .string = text });
                    try content_obj.put(response_allocator, "resource", .{ .object = res_inner });
                },
            }
            try msg_obj.put(response_allocator, "content", .{ .object = content_obj });
            try messages_array.append(.{ .object = msg_obj });
        }

        var result: std.json.ObjectMap = .empty;
        try result.put(response_allocator, "messages", .{ .array = messages_array });
        if (prompt.description) |desc| {
            try result.put(response_allocator, "description", .{ .string = desc });
        }

        const response = jsonrpc.createResponse(request.id, .{ .object = result });
        try server.sendResponse(io, allocator, .{ .response = response });
    } else {
        const error_response = jsonrpc.createInvalidParams(request.id, "Prompt not found");
        try server.sendResponse(io, allocator, .{ .error_response = error_response });
    }
}

/// Returns the structured JSON payload for a failed prompt callback.
fn promptHandlerErrorValue(allocator: std.mem.Allocator, prompt_name: []const u8, err: anyerror) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return tool_errors.valueFromErrorKindOnly(allocator, .{
        .tool = "prompts/get",
        .operation = "get_prompt",
        .phase = "prompt_handler",
        .code = "unexpected_prompt_handler_error",
        .category = "server_state",
        .resolution = "Inspect zigars stderr logs, fix the prompt handler failure, then retry.",
        .details = &.{.{ .key = "prompt", .value = .{ .string = prompt_name } }},
    }, err);
}
