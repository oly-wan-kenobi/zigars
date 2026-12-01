//! MCP 2026-07-28 (modern era) handlers that have no legacy counterpart:
//! `server/discover` and the modern error responses. Era detection, result
//! stamping, and cache hints live in era.zig; routing stays in server.zig.
//! Functions take the server as `anytype` (always `*Server`) so this module
//! never imports server.zig.
const std = @import("std");
const mcp = @import("mcp");

const era = @import("era.zig");

const jsonrpc = mcp.jsonrpc;
const types = mcp.types;

/// Handles `server/discover` (reached only by a valid modern request).
/// Advertises every supported version, modern first, and the capabilities a
/// modern request gets: tools, resources (with `subscribe` when
/// `subscriptions/listen` can deliver resource updates on this transport),
/// prompts, completions, `logging` where request-scoped log messages can be
/// delivered (a request opts in with `io.modelcontextprotocol/logLevel`), and
/// an empty `extensions` map: the `io.modelcontextprotocol/tasks` extension is
/// not offered because long-running work stays the `zigars_job_*` tools.
/// `sendResponse` adds `resultType` and serverInfo.
pub fn handleDiscover(server: anytype, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request) !void {
    var response_arena = std.heap.ArenaAllocator.init(allocator);
    defer response_arena.deinit();
    const response_allocator = response_arena.allocator();

    var result: std.json.ObjectMap = .empty;
    var versions: std.json.Array = .init(response_allocator);
    for (era.supported_versions) |version| try versions.append(.{ .string = version });
    try result.put(response_allocator, "supportedVersions", .{ .array = versions });
    try result.put(response_allocator, "capabilities", try capabilitiesValue(response_allocator, server.capabilities, .{
        .resource_subscriptions = server.resourceSubscriptionsAdvertised(),
        .logging = server.loggingAdvertised(),
    }));
    if (server.config.instructions) |inst| {
        try result.put(response_allocator, "instructions", .{ .string = inst });
    }
    try server.putTrustManifestMeta(response_allocator, &result);
    try era.putCacheHint(response_allocator, &result, era.discover_hint);

    const response = jsonrpc.createResponse(request.id, .{ .object = result });
    try server.sendResponse(io, allocator, .{ .response = response });
}

/// What this process delivers to a modern client on the active transport.
pub const Delivery = struct {
    /// `subscriptions/listen` honors `resourceSubscriptions`.
    resource_subscriptions: bool = false,
    /// Request-scoped `notifications/message` can reach the client.
    logging: bool = false,
};

/// The `ServerCapabilities` a modern request is served with (see
/// `handleDiscover`). Containers live in `allocator` (a response arena).
pub fn capabilitiesValue(allocator: std.mem.Allocator, capabilities: types.ServerCapabilities, delivery: Delivery) !std.json.Value {
    var caps: std.json.ObjectMap = .empty;
    if (capabilities.tools) |tools| {
        var tools_cap: std.json.ObjectMap = .empty;
        try tools_cap.put(allocator, "listChanged", .{ .bool = tools.listChanged });
        try caps.put(allocator, "tools", .{ .object = tools_cap });
    }
    if (capabilities.resources) |resources| {
        var resources_cap: std.json.ObjectMap = .empty;
        try resources_cap.put(allocator, "listChanged", .{ .bool = resources.listChanged });
        try resources_cap.put(allocator, "subscribe", .{ .bool = delivery.resource_subscriptions });
        try caps.put(allocator, "resources", .{ .object = resources_cap });
    }
    if (capabilities.prompts) |prompts| {
        var prompts_cap: std.json.ObjectMap = .empty;
        try prompts_cap.put(allocator, "listChanged", .{ .bool = prompts.listChanged });
        try caps.put(allocator, "prompts", .{ .object = prompts_cap });
    }
    if (capabilities.completions != null) {
        try caps.put(allocator, "completions", .{ .object = .empty });
    }
    if (delivery.logging) {
        try caps.put(allocator, "logging", .{ .object = .empty });
    }
    try caps.put(allocator, "extensions", .{ .object = .empty });
    return .{ .object = caps };
}

/// Sends `UnsupportedProtocolVersionError` (-32022) naming every supported
/// version and the requested one.
pub fn sendUnsupportedProtocolVersion(server: anytype, io: std.Io, allocator: std.mem.Allocator, id: types.RequestId, requested: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const data = try era.unsupportedVersionData(arena.allocator(), requested);
    const error_response = jsonrpc.createErrorResponse(id, era.unsupported_protocol_version_code, era.unsupported_version_message, data);
    try server.sendResponse(io, allocator, .{ .error_response = error_response });
}

/// Sends `MissingRequiredClientCapabilityError` (-32021) with
/// `data.requiredCapabilities` (a `ClientCapabilities` object).
pub fn sendMissingClientCapability(server: anytype, io: std.Io, allocator: std.mem.Allocator, id: types.RequestId, required_capabilities: std.json.Value) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const data = try era.missingCapabilityData(arena.allocator(), required_capabilities);
    const error_response = jsonrpc.createErrorResponse(id, era.missing_required_client_capability_code, era.missing_capability_message, data);
    try server.sendResponse(io, allocator, .{ .error_response = error_response });
}
