//! Shared ownership and serialization helpers for MCP tool, resource, and
//! prompt results returned by adapter handlers.
const std = @import("std");
const mcp = @import("mcp");

/// Ownership contract for zigars tool results:
/// - `structured`, `structuredError`, `structuredOwned`, and `jsonTextOnly`
///   return content slices owned by the callback allocator.
/// - Text content payloads in those slices are owned by the same allocator.
/// - `structuredContent`, when present, is a deep clone owned by the same
///   allocator, including object keys, arrays, strings, and number strings.
/// Call this after the MCP response has been serialized and no response value
/// still borrows from the result.
pub fn deinitToolResult(allocator: std.mem.Allocator, result: mcp.tools.ToolResult) void {
    if (result.structuredContent) |structured_content| deinitOwnedValue(allocator, structured_content);
    for (result.content) |content_item| deinitOwnedContentBlock(allocator, content_item);
    // An empty content slice is the `&.{}` sentinel, never a heap allocation, so
    // only free when something was actually allocated.
    if (result.content.len > 0) allocator.free(result.content);
}

/// Ownership contract for zigars resource results:
/// - `uri` and `mimeType` borrow the registered resource/request data.
/// - `text`, `blob`, and `_meta`, when present, are owned by the callback
///   allocator and must stay alive through response serialization.
pub fn deinitResourceContent(allocator: std.mem.Allocator, content: mcp.resources.ResourceContent) void {
    if (content.text) |text| allocator.free(text);
    if (content.blob) |blob| allocator.free(blob);
    if (content._meta) |meta| deinitOwnedValue(allocator, meta);
}

/// Ownership contract for zigars prompt results:
/// - The message slice is owned by the callback allocator.
/// - Each content block payload is owned according to `deinitOwnedContentBlock`.
/// Call this only for prompts that explicitly opt into the zigars-owned contract.
pub fn deinitPromptMessages(allocator: std.mem.Allocator, messages: []const mcp.prompts.PromptMessage) void {
    for (messages) |message| deinitOwnedContentBlock(allocator, message.content);
    if (messages.len > 0) allocator.free(messages);
}

/// Serializes `value` into text content and clones it into structuredContent.
pub fn structured(allocator: std.mem.Allocator, value: std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    return structuredWithErrorFlag(allocator, value, false);
}

/// Resource link metadata for tool results that expose large artifacts by URI.
pub const ResourceLinkSpec = struct {
    name: []const u8,
    uri: []const u8,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    mimeType: ?[]const u8 = null,
};

/// Serializes structured content and appends a resource_link content block.
pub fn structuredWithResourceLink(
    allocator: std.mem.Allocator,
    value: std.json.Value,
    link: ResourceLinkSpec,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep resource response shaping centralized so capability contracts remain stable.
    const bytes = serializeAlloc(allocator, value) catch return error.OutOfMemory;
    errdefer allocator.free(bytes);

    const structured_value = cloneValue(allocator, value) catch return error.OutOfMemory;
    errdefer deinitClonedValue(allocator, structured_value);

    const owned_name = allocator.dupe(u8, link.name) catch return error.OutOfMemory;
    errdefer allocator.free(owned_name);
    const owned_uri = allocator.dupe(u8, link.uri) catch return error.OutOfMemory;
    errdefer allocator.free(owned_uri);
    const owned_title = if (link.title) |title| allocator.dupe(u8, title) catch return error.OutOfMemory else null;
    errdefer if (owned_title) |title| allocator.free(title);
    const owned_description = if (link.description) |description| allocator.dupe(u8, description) catch return error.OutOfMemory else null;
    errdefer if (owned_description) |description| allocator.free(description);
    const owned_mime = if (link.mimeType) |mime| allocator.dupe(u8, mime) catch return error.OutOfMemory else null;
    errdefer if (owned_mime) |mime| allocator.free(mime);

    const content = allocator.alloc(mcp.types.ContentBlock, 2) catch return error.OutOfMemory;
    errdefer allocator.free(content);
    content[0] = .{ .text = .{ .text = bytes } };
    content[1] = .{ .resource_link = .{
        .name = owned_name,
        .uri = owned_uri,
        .title = owned_title,
        .description = owned_description,
        .mimeType = owned_mime,
    } };
    return .{
        .content = content,
        .structuredContent = structured_value,
        .is_error = false,
    };
}

/// Same shape as `structured`, but marks the ToolResult as an MCP tool error.
pub fn structuredError(allocator: std.mem.Allocator, value: std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    return structuredWithErrorFlag(allocator, value, true);
}

/// Builds a ToolResult carrying `value` both as serialized text content and as a
/// cloned `structuredContent`, so clients can consume either; `is_error` sets the
/// MCP error flag. The two are independent allocations owned by `allocator`. The
/// errdefer chain unwinds every prior allocation if a later step fails.
fn structuredWithErrorFlag(allocator: std.mem.Allocator, value: std.json.Value, is_error: bool) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const bytes = serializeAlloc(allocator, value) catch return error.OutOfMemory;
    errdefer allocator.free(bytes);

    const structured_value = cloneValue(allocator, value) catch return error.OutOfMemory;
    errdefer deinitClonedValue(allocator, structured_value);

    const content = allocator.alloc(mcp.types.ContentBlock, 1) catch return error.OutOfMemory;
    errdefer allocator.free(content);
    content[0] = .{ .text = .{ .text = bytes } };
    return .{
        .content = content,
        .structuredContent = structured_value,
        .is_error = is_error,
    };
}

/// Consumes an allocator-owned JSON tree after cloning/serializing it.
pub fn structuredOwned(allocator: std.mem.Allocator, value: std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Use only with JSON trees whose object keys and owned string payloads were
    // allocated by this allocator, or with values produced by cloneValue.
    defer deinitOwnedValue(allocator, value);
    return structured(allocator, value);
}

/// The result of a tool call that stopped because the client cancelled its
/// request while `backend` was running `operation`. It is a tool error
/// (`isError: true`) of its own kind: nothing is wrong with the backend, so it
/// carries none of the configuration advice a backend failure does.
pub fn cancelled(allocator: std.mem.Allocator, backend: []const u8, operation: []const u8) mcp.tools.ToolError!mcp.tools.ToolResult {
    return cancelledCall(allocator, .{ .backend = backend, .operation = operation });
}

/// What a cancelled call was doing when it stopped.
pub const CancelledCall = struct {
    /// The tool, when the renderer knows it.
    tool: ?[]const u8 = null,
    /// The backend that was running, when there was one.
    backend: ?[]const u8 = null,
    operation: []const u8,
};

/// The one rendering of a call that `error.Cancelled` ended, whichever
/// adapter or error mapper saw the error: `kind` and `error_kind`
/// `cancelled`, `isError: true`, and no advice to fix anything.
pub fn cancelledCall(allocator: std.mem.Allocator, call: CancelledCall) mcp.tools.ToolError!mcp.tools.ToolResult {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var obj = std.json.ObjectMap.empty;
    try obj.put(scratch, "kind", .{ .string = "cancelled" });
    try obj.put(scratch, "ok", .{ .bool = false });
    try obj.put(scratch, "cancelled", .{ .bool = true });
    if (call.tool) |tool| try obj.put(scratch, "tool", .{ .string = tool });
    if (call.backend) |backend| try obj.put(scratch, "backend", .{ .string = backend });
    try obj.put(scratch, "operation", .{ .string = call.operation });
    try obj.put(scratch, "error", .{ .string = "Cancelled" });
    try obj.put(scratch, "error_kind", .{ .string = "cancelled" });
    try obj.put(scratch, "resolution", .{ .string = "The client cancelled this request before it finished; nothing needs fixing. Call the tool again to run it." });
    return structuredError(allocator, .{ .object = obj });
}

/// Deepest nesting of arrays and objects a tool result carries; the result
/// value itself is level 1. A container nested deeper is replaced by the
/// string `depth_placeholder`, in the text content and in `structuredContent`
/// alike. A result can hold JSON a backend chose (a language server's
/// response, a build's output), and the walks below recurse once per level, so
/// without a bound a backend could run the server out of stack.
pub const max_depth: usize = 128;

/// What stands in for a container nested past `max_depth`.
pub const depth_placeholder = std.fmt.comptimePrint("[zigars: value nested deeper than {d} levels was omitted]", .{max_depth});

fn pastMaxDepth(value: std.json.Value, depth: usize) bool {
    return depth > max_depth and (value == .array or value == .object);
}

/// Deep-clones a JSON value, including object keys and string payloads.
/// Containers nested past `max_depth` are cloned as `depth_placeholder`.
pub fn cloneValue(allocator: std.mem.Allocator, value: std.json.Value) !std.json.Value {
    return cloneValueAt(allocator, value, 1);
}

fn cloneValueAt(allocator: std.mem.Allocator, value: std.json.Value, depth: usize) std.mem.Allocator.Error!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (pastMaxDepth(value, depth)) return .{ .string = try allocator.dupe(u8, depth_placeholder) };
    return switch (value) {
        .null => .null,
        .bool => |b| .{ .bool = b },
        .integer => |i| .{ .integer = i },
        .float => |f| .{ .float = f },
        .number_string => |s| .{ .number_string = try allocator.dupe(u8, s) },
        .string => |s| .{ .string = try allocator.dupe(u8, s) },
        .array => |array| blk: {
            var cloned = std.json.Array.init(allocator);
            errdefer deinitClonedArray(allocator, &cloned);
            for (array.items) |item| {
                const cloned_item = try cloneValueAt(allocator, item, depth + 1);
                errdefer deinitClonedValue(allocator, cloned_item);
                try cloned.append(cloned_item);
            }
            break :blk .{ .array = cloned };
        },
        .object => |object| blk: {
            var cloned = std.json.ObjectMap.empty;
            errdefer deinitClonedObject(allocator, &cloned);
            var it = object.iterator();
            while (it.next()) |entry| {
                const key = try allocator.dupe(u8, entry.key_ptr.*);
                errdefer allocator.free(key);
                const cloned_value = try cloneValueAt(allocator, entry.value_ptr.*, depth + 1);
                errdefer deinitClonedValue(allocator, cloned_value);
                try cloned.put(allocator, key, cloned_value);
            }
            break :blk .{ .object = cloned };
        },
    };
}

/// Frees a JSON tree previously cloned or built with allocator-owned keys/strings.
pub fn deinitOwnedValue(allocator: std.mem.Allocator, value: std.json.Value) void {
    deinitClonedValue(allocator, value);
}

/// Frees payloads inside a content block that follows zigars-owned allocation rules.
pub fn deinitOwnedContentBlock(allocator: std.mem.Allocator, content_item: mcp.types.ContentBlock) void {
    // Only release owned state here to avoid invalidating borrowed data.
    switch (content_item) {
        .text => |text| {
            allocator.free(text.text);
            if (text._meta) |meta| deinitOwnedValue(allocator, meta);
        },
        .image => |image| {
            allocator.free(image.data);
            allocator.free(image.mimeType);
            if (image._meta) |meta| deinitOwnedValue(allocator, meta);
        },
        .audio => |audio| {
            allocator.free(audio.data);
            allocator.free(audio.mimeType);
            if (audio._meta) |meta| deinitOwnedValue(allocator, meta);
        },
        .resource => |resource| {
            deinitProtocolResourceContent(allocator, resource.resource);
            if (resource._meta) |meta| deinitOwnedValue(allocator, meta);
        },
        .resource_link => |link| {
            allocator.free(link.name);
            if (link.title) |title| allocator.free(title);
            allocator.free(link.uri);
            if (link.description) |description| allocator.free(description);
            if (link.mimeType) |mime| allocator.free(mime);
            if (link._meta) |meta| deinitOwnedValue(allocator, meta);
        },
    }
}

/// Frees cloned protocol resource content and any cloned JSON payload it owns.
fn deinitProtocolResourceContent(allocator: std.mem.Allocator, content: mcp.types.ResourceContent) void {
    if (content.text) |text| allocator.free(text);
    if (content.blob) |blob| allocator.free(blob);
    if (content._meta) |meta| deinitOwnedValue(allocator, meta);
}

/// Frees recursively cloned JSON values created for MCP result payloads.
fn deinitClonedValue(allocator: std.mem.Allocator, value: std.json.Value) void {
    // Only release owned state here to avoid invalidating borrowed data.
    switch (value) {
        .string => |s| allocator.free(s),
        .number_string => |s| allocator.free(s),
        .array => |array| {
            var mutable = array;
            deinitClonedArray(allocator, &mutable);
        },
        .object => |object| {
            var mutable = object;
            deinitClonedObject(allocator, &mutable);
        },
        else => {},
    }
}

/// Frees a cloned JSON array and each recursively cloned element.
fn deinitClonedArray(allocator: std.mem.Allocator, array: *std.json.Array) void {
    for (array.items) |item| deinitClonedValue(allocator, item);
    array.deinit();
}

/// Frees a cloned JSON object and each recursively cloned field value.
fn deinitClonedObject(allocator: std.mem.Allocator, object: *std.json.ObjectMap) void {
    var it = object.iterator();
    while (it.next()) |entry| {
        allocator.free(entry.key_ptr.*);
        deinitClonedValue(allocator, entry.value_ptr.*);
    }
    object.deinit(allocator);
}

/// Allocates compact JSON text for an in-memory Value.
pub fn serializeAlloc(allocator: std.mem.Allocator, value: std.json.Value) ![]u8 {
    var bytes_list: std.ArrayList(u8) = .empty;
    errdefer bytes_list.deinit(allocator);
    try serializeValue(allocator, &bytes_list, value);
    return bytes_list.toOwnedSlice(allocator);
}

/// Appends compact JSON text without taking ownership of `value`. Containers
/// nested past `max_depth` are written as `depth_placeholder`.
pub fn serializeValue(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: std.json.Value) !void {
    return serializeValueAt(allocator, out, value, 1);
}

fn serializeValueAt(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: std.json.Value, depth: usize) std.mem.Allocator.Error!void {
    // Keep serialization centralized so output formatting stays consistent across call sites.
    if (pastMaxDepth(value, depth)) return serializeString(allocator, out, depth_placeholder);
    switch (value) {
        .null => try out.appendSlice(allocator, "null"),
        .bool => |b| try out.appendSlice(allocator, if (b) "true" else "false"),
        .integer => |i| try out.print(allocator, "{d}", .{i}),
        .float => |f| try out.print(allocator, "{d}", .{f}),
        .number_string => |s| try out.appendSlice(allocator, s),
        .string => |s| try serializeString(allocator, out, s),
        .array => |array| {
            try out.append(allocator, '[');
            for (array.items, 0..) |item, index| {
                if (index > 0) try out.append(allocator, ',');
                try serializeValueAt(allocator, out, item, depth + 1);
            }
            try out.append(allocator, ']');
        },
        .object => |object| {
            try out.append(allocator, '{');
            var it = object.iterator();
            var first = true;
            while (it.next()) |entry| {
                if (!first) try out.append(allocator, ',');
                first = false;
                try serializeString(allocator, out, entry.key_ptr.*);
                try out.append(allocator, ':');
                try serializeValueAt(allocator, out, entry.value_ptr.*, depth + 1);
            }
            try out.append(allocator, '}');
        },
    }
}

/// Appends a JSON string literal with required control-character escaping.
pub fn serializeString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: []const u8) !void {
    // Keep serialization centralized so output formatting stays consistent across call sites.
    const hex = "0123456789abcdef";
    try out.append(allocator, '"');
    for (value) |c| {
        switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            0x08 => try out.appendSlice(allocator, "\\b"),
            0x0c => try out.appendSlice(allocator, "\\f"),
            0x00...0x07, 0x0b, 0x0e...0x1f => {
                try out.appendSlice(allocator, "\\u00");
                try out.append(allocator, hex[c >> 4]);
                try out.append(allocator, hex[c & 0x0f]);
            },
            else => try out.append(allocator, c),
        }
    }
    try out.append(allocator, '"');
}
