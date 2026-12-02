//! MCP lifecycle requests of the first-party server: the `initialize`
//! handshake (capability projection, `serverInfo`, trust-manifest link),
//! `shutdown`, `ping`, and `logging/setLevel`.
//!
//! Functions take the server as `anytype` (always `*Server`) so this module
//! never imports server.zig; server.zig routes requests here.
const std = @import("std");
const mcp = @import("mcp");

const era = @import("era.zig");

const jsonrpc = mcp.jsonrpc;
const protocol = mcp.protocol;
const types = mcp.types;

/// `_meta` key on the `initialize` result that links the connection-time trust
/// manifest resource. Vendor data lives under `_meta` with a reverse-DNS
/// prefix, next to `dev.zigars/correlation` on tool results.
pub const trust_manifest_meta_key = "dev.zigars/trustManifest";

/// Handles the initialize request and sends the JSON-RPC response or error.
pub fn handleInitialize(server: anytype, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request) !void {
    server.state = .initializing;
    var response_arena = std.heap.ArenaAllocator.init(allocator);
    defer response_arena.deinit();
    const response_allocator = response_arena.allocator();

    if (request.params) |params| {
        if (params == .object) {
            const obj = params.object;

            if (obj.get("clientInfo")) |client_info_val| {
                if (client_info_val == .object) {
                    const ci = client_info_val.object;
                    // `request.params` is freed when `handleMessage` returns,
                    // so the borrowed name/version strings must be copied into
                    // the server-owned allocator before being stored; otherwise
                    // `server.client_info` would dangle for the server's lifetime.
                    const name_src = if (ci.get("name")) |n| if (n == .string) n.string else "unknown" else "unknown";
                    const version_src = if (ci.get("version")) |v| if (v == .string) v.string else "0.0.0" else "0.0.0";
                    const name_owned = try server.allocator.dupe(u8, name_src);
                    const version_owned = server.allocator.dupe(u8, version_src) catch {
                        server.allocator.free(name_owned);
                        return error.OutOfMemory;
                    };
                    if (server.client_info) |prev| {
                        server.allocator.free(prev.name);
                        server.allocator.free(prev.version);
                    }
                    server.client_info = .{ .name = name_owned, .version = version_owned };
                }
            }
            if (obj.get("capabilities")) |capabilities_val| {
                server.client_capabilities = era.parseClientCapabilities(capabilities_val);
            }
        }
    }

    // use client's requested version if supported
    var negotiated_version: []const u8 = protocol.VERSION;
    if (request.params) |params| {
        if (params == .object) {
            if (params.object.get("protocolVersion")) |pv| {
                if (pv == .string) {
                    for (protocol.SUPPORTED_VERSIONS) |sv| {
                        if (std.mem.eql(u8, pv.string, sv)) {
                            negotiated_version = sv;
                            break;
                        }
                    }
                }
            }
        }
    }

    var result: std.json.ObjectMap = .empty;

    try result.put(response_allocator, "protocolVersion", .{ .string = negotiated_version });

    // Every advertised capability is one the server honors on this
    // transport: no `*/list_changed` notification exists, and logging and
    // resource updates need a notification channel (absent over HTTP).
    var caps: std.json.ObjectMap = .empty;
    if (server.capabilities.tools) |t| {
        var tools_cap: std.json.ObjectMap = .empty;
        try tools_cap.put(response_allocator, "listChanged", .{ .bool = t.listChanged });
        try caps.put(response_allocator, "tools", .{ .object = tools_cap });
    }
    if (server.capabilities.resources) |r| {
        var res_cap: std.json.ObjectMap = .empty;
        try res_cap.put(response_allocator, "listChanged", .{ .bool = r.listChanged });
        try res_cap.put(response_allocator, "subscribe", .{ .bool = server.resourceSubscriptionsAdvertised() });
        try caps.put(response_allocator, "resources", .{ .object = res_cap });
    }
    if (server.capabilities.prompts) |p| {
        var prompts_cap: std.json.ObjectMap = .empty;
        try prompts_cap.put(response_allocator, "listChanged", .{ .bool = p.listChanged });
        try caps.put(response_allocator, "prompts", .{ .object = prompts_cap });
    }
    if (server.loggingAdvertised()) {
        try caps.put(response_allocator, "logging", .{ .object = .empty });
    }
    if (server.capabilities.completions != null) {
        try caps.put(response_allocator, "completions", .{ .object = .empty });
    }
    if (server.capabilities.tasks) |tasks| {
        // Only the task-management methods are projected. `tasks.requests`
        // (task-augmented requests such as tools/call) is never emitted:
        // zigars tools/call ignores `params.task`, so advertising it would
        // be a false capability claim (see `enableTasks`).
        var tasks_cap: std.json.ObjectMap = .empty;
        if (tasks.list != null) try tasks_cap.put(response_allocator, "list", .{ .object = .empty });
        if (tasks.cancel != null) try tasks_cap.put(response_allocator, "cancel", .{ .object = .empty });
        try caps.put(response_allocator, "tasks", .{ .object = tasks_cap });
    }
    try result.put(response_allocator, "capabilities", .{ .object = caps });

    try result.put(response_allocator, "serverInfo", try serverInfoValue(server, response_allocator));

    if (server.config.instructions) |inst| {
        try result.put(response_allocator, "instructions", .{ .string = inst });
    }
    try putTrustManifestMeta(server, response_allocator, &result);

    const response = jsonrpc.createResponse(request.id, .{ .object = result });
    try server.sendResponse(io, allocator, .{ .response = response });
}

/// The server's `Implementation` (name, version, and the optional title,
/// description, website, and icons): `serverInfo` in the `initialize`
/// result and `_meta["io.modelcontextprotocol/serverInfo"]` in every
/// modern result. Containers live in `allocator` (a response arena).
pub fn serverInfoValue(server: anytype, allocator: std.mem.Allocator) !std.json.Value {
    var server_info: std.json.ObjectMap = .empty;
    try server_info.put(allocator, "name", .{ .string = server.config.name });
    try server_info.put(allocator, "version", .{ .string = server.config.version });
    if (server.config.title) |t| try server_info.put(allocator, "title", .{ .string = t });
    if (server.config.description) |d| try server_info.put(allocator, "description", .{ .string = d });
    if (server.config.websiteUrl) |u| try server_info.put(allocator, "websiteUrl", .{ .string = u });
    if (server.config.icons) |icons| try server_info.put(allocator, "icons", try iconsValue(allocator, icons));
    return .{ .object = server_info };
}

/// Links the connection-time trust manifest from `result._meta`. Vendor
/// data stays out of the result's top level: the link is
/// `_meta["dev.zigars/trustManifest"]`. No-op without a configured URI.
pub fn putTrustManifestMeta(server: anytype, allocator: std.mem.Allocator, result: *std.json.ObjectMap) !void {
    const uri = server.config.trustManifestUri orelse return;
    var trust_manifest: std.json.ObjectMap = .empty;
    try trust_manifest.put(allocator, "uri", .{ .string = uri });
    try trust_manifest.put(allocator, "mimeType", .{ .string = "application/json" });

    var meta: std.json.ObjectMap = .empty;
    try meta.put(allocator, trust_manifest_meta_key, .{ .object = trust_manifest });
    try result.put(allocator, "_meta", .{ .object = meta });
}

/// Handles the shutdown request and sends the JSON-RPC response or error.
pub fn handleShutdown(server: anytype, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request) !void {
    server.state = .shutting_down;
    const result: std.json.ObjectMap = .empty;
    const response = jsonrpc.createResponse(request.id, .{ .object = result });
    try server.sendResponse(io, allocator, .{ .response = response });
}

/// Handles the ping request and sends the JSON-RPC response or error.
pub fn handlePing(server: anytype, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request) !void {
    var result: std.json.ObjectMap = .empty;
    defer result.deinit(allocator);

    const response = jsonrpc.createResponse(request.id, .{ .object = result });
    try server.sendResponse(io, allocator, .{ .response = response });
}

/// Handles the set log level request and sends the JSON-RPC response or error.
pub fn handleSetLogLevel(server: anytype, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request) !void {
    // Translate internal outcomes into protocol-facing responses without leaking internal details.
    const shape_error = "logging/setLevel requires params.level to be a string";
    const level_value = request.params orelse return server.sendInvalidParams(io, allocator, request.id, shape_error);
    if (level_value != .object) return server.sendInvalidParams(io, allocator, request.id, shape_error);
    const level_json = level_value.object.get("level") orelse return server.sendInvalidParams(io, allocator, request.id, shape_error);
    if (level_json != .string) {
        return server.sendInvalidParams(io, allocator, request.id, shape_error);
    }
    const level = era.parseLogLevel(level_json.string) orelse {
        return server.sendInvalidParams(io, allocator, request.id, "Unsupported logging level");
    };
    @atomicStore(protocol.LogLevel, &server.log_level, level, .monotonic);

    const result: std.json.ObjectMap = .empty;
    const response = jsonrpc.createResponse(request.id, .{ .object = result });
    try server.sendResponse(io, allocator, .{ .response = response });
}

/// Projects `Icon` values into the MCP JSON shape (`src`, optional `mimeType`,
/// `sizes`, and `theme`). The containers live in `allocator` (a response arena).
fn iconsValue(allocator: std.mem.Allocator, icons: []const types.Icon) !std.json.Value {
    var array: std.json.Array = .init(allocator);
    for (icons) |icon| {
        var obj: std.json.ObjectMap = .empty;
        try obj.put(allocator, "src", .{ .string = icon.src });
        if (icon.mimeType) |mime| try obj.put(allocator, "mimeType", .{ .string = mime });
        if (icon.sizes) |sizes| {
            var sizes_array: std.json.Array = .init(allocator);
            for (sizes) |size| try sizes_array.append(.{ .string = size });
            try obj.put(allocator, "sizes", .{ .array = sizes_array });
        }
        if (icon.theme) |theme| try obj.put(allocator, "theme", .{ .string = @tagName(theme) });
        try array.append(.{ .object = obj });
    }
    return .{ .array = array };
}
