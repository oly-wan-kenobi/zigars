//! MCP protocol eras for the dual-era server (MCP 2026-07-28, "Versioning
//! and Compatibility").
//!
//! A legacy client (2025-11-25 and earlier) opens with `initialize` and the
//! server keeps its handshake state. A modern client (2026-07-28) sends no
//! handshake: every request carries its protocol version and client
//! capabilities in `params._meta`, and the server answers it on its own. zigars
//! serves both on one stdio process (and one HTTP endpoint), deciding the era
//! per request:
//!
//! - `params._meta["io.modelcontextprotocol/protocolVersion"]` present: modern.
//!   The version must be a modern one zigars implements, else
//!   `UnsupportedProtocolVersionError` (-32022) lists every supported version.
//!   `io.modelcontextprotocol/clientCapabilities` is required, and the optional
//!   `clientInfo` and `logLevel` must have their schema types, else -32602.
//!   These values describe that one request; nothing is stored.
//! - Otherwise, and always for `initialize`: legacy, served exactly as before.
//!
//! The specification calls the two eras "legacy" and "modern"; in code the
//! older one is `handshake`, after the `initialize` handshake that defines it.
//!
//! This module owns the pure parts: detection, the modern method surface, the
//! error payloads, result stamping (`resultType` and `_meta` serverInfo), and
//! the cache hints. `server.zig` routes with them.
const std = @import("std");
const mcp = @import("mcp");

const types = mcp.types;

/// Modern protocol versions zigars implements, newest first.
pub const modern_versions = [_][]const u8{"2026-07-28"};

/// Handshake-era (`initialize`-negotiated, the specification's "legacy")
/// versions, newest first.
pub const handshake_versions = mcp.protocol.SUPPORTED_VERSIONS;

/// Every version zigars serves, modern first: `server/discover`
/// `supportedVersions` and the -32022 `data.supported` list.
pub const supported_versions = modern_versions ++ handshake_versions;

/// Request `_meta` key carrying the request's protocol version.
pub const meta_protocol_version = "io.modelcontextprotocol/protocolVersion";
/// Request `_meta` key carrying the client's name and version.
pub const meta_client_info = "io.modelcontextprotocol/clientInfo";
/// Request `_meta` key carrying the client's capabilities for this request.
pub const meta_client_capabilities = "io.modelcontextprotocol/clientCapabilities";
/// Request `_meta` key carrying the minimum log level for this request.
pub const meta_log_level = "io.modelcontextprotocol/logLevel";
/// Result `_meta` key carrying the server's name and version.
pub const meta_server_info = "io.modelcontextprotocol/serverInfo";

/// HTTP headers disagree with the request body (Streamable HTTP only).
pub const header_mismatch_code: i32 = -32020;
/// The request needs a client capability the client did not declare.
pub const missing_required_client_capability_code: i32 = -32021;
/// The request names a protocol version the server does not implement.
pub const unsupported_protocol_version_code: i32 = -32022;

/// Message of every `UnsupportedProtocolVersionError`.
pub const unsupported_version_message = "Unsupported protocol version";
/// Message of every `MissingRequiredClientCapabilityError`.
pub const missing_capability_message = "Missing required client capability";
/// Invalid-params message for a modern-only method sent without the modern `_meta`.
pub const modern_meta_required_message = "server/discover requires the MCP 2026-07-28 request _meta: io.modelcontextprotocol/protocolVersion and io.modelcontextprotocol/clientCapabilities";

/// Which protocol era a request belongs to: `handshake` (2025-11-25 and
/// earlier, the specification's "legacy" era) or `modern` (2026-07-28).
pub const Era = enum { handshake, modern };

/// Client name and version from `io.modelcontextprotocol/clientInfo`,
/// borrowed from the request params.
pub const ClientInfo = struct {
    name: []const u8,
    version: []const u8,
};

/// What one request declared about itself. For a modern request these
/// values hold for that request only; a legacy request leaves the defaults
/// and the server's `initialize` state applies.
pub const RequestContext = struct {
    era: Era = .handshake,
    /// The request's modern version; points into `modern_versions`.
    protocol_version: []const u8 = "",
    client_capabilities: types.ClientCapabilities = .{},
    /// Borrowed from the request params; valid while the request is handled.
    client_info: ?ClientInfo = null,
    /// Validated and recorded only: zigars emits no request-scoped
    /// `notifications/message`, so no modern request receives log messages.
    log_level: ?types.LoggingLevel = null,
};

/// Era decision for one request.
pub const Detection = union(enum) {
    /// No modern `_meta`: legacy semantics.
    handshake,
    /// A valid modern request.
    modern: RequestContext,
    /// A modern request naming a version zigars does not implement; carries
    /// the requested version, borrowed from the request params.
    unsupported_version: []const u8,
    /// A modern request with a missing or malformed required `_meta` field;
    /// carries a static invalid-params message.
    invalid: []const u8,

    /// Context to record for the request: modern values for a valid modern
    /// request, the legacy default otherwise (a rejected request gets an
    /// error, which is never stamped).
    pub fn context(self: Detection) RequestContext {
        return switch (self) {
            .modern => |value| value,
            else => .{},
        };
    }
};

/// Decides the era of a request from its params (see the module comment).
/// The caller treats `initialize` as legacy before calling this.
pub fn detect(params: ?std.json.Value) Detection {
    const meta = requestMeta(params) orelse return .handshake;
    const version_value = meta.get(meta_protocol_version) orelse return .handshake;
    if (version_value != .string) return .{ .invalid = "_meta[\"io.modelcontextprotocol/protocolVersion\"] must be a string" };
    const version = modernVersion(version_value.string) orelse return .{ .unsupported_version = version_value.string };
    const capabilities = meta.get(meta_client_capabilities) orelse return .{ .invalid = "Missing required _meta[\"io.modelcontextprotocol/clientCapabilities\"]" };
    if (capabilities != .object) return .{ .invalid = "_meta[\"io.modelcontextprotocol/clientCapabilities\"] must be an object" };
    var context: RequestContext = .{
        .era = .modern,
        .protocol_version = version,
        .client_capabilities = parseClientCapabilities(capabilities),
    };
    if (meta.get(meta_client_info)) |info| {
        context.client_info = parseClientInfo(info) orelse return .{ .invalid = "_meta[\"io.modelcontextprotocol/clientInfo\"] must be an object with string name and version" };
    }
    if (meta.get(meta_log_level)) |level| {
        context.log_level = if (level == .string) parseLogLevel(level.string) else null;
        if (context.log_level == null) return .{ .invalid = "_meta[\"io.modelcontextprotocol/logLevel\"] must be a logging level" };
    }
    return .{ .modern = context };
}

/// Whether `params` carries the modern protocol-version key, valid or not.
/// The stdio dispatcher uses it to schedule a request that needs no handshake.
pub fn declaresModern(params: ?std.json.Value) bool {
    const meta = requestMeta(params) orelse return false;
    return meta.get(meta_protocol_version) != null;
}

/// The modern version entry equal to `requested`, or null.
pub fn modernVersion(requested: []const u8) ?[]const u8 {
    for (modern_versions) |version| {
        if (std.mem.eql(u8, version, requested)) return version;
    }
    return null;
}

/// Methods zigars answers for a modern request. Everything else is
/// method-not-found for a modern request: the 2026-07-28 revision removed
/// `ping`, `logging/setLevel`, `resources/subscribe`, and
/// `resources/unsubscribe`, moved tasks to an extension zigars does not
/// implement, and `initialize` always selects legacy semantics. zigars does
/// not implement `subscriptions/listen` either.
pub const modern_methods = [_][]const u8{
    "server/discover",
    "tools/list",
    "tools/call",
    "resources/list",
    "resources/read",
    "resources/templates/list",
    "prompts/list",
    "prompts/get",
    "completion/complete",
};

/// Whether a modern request for `method` is served.
pub fn servesModern(method: []const u8) bool {
    for (modern_methods) |name| {
        if (std.mem.eql(u8, name, method)) return true;
    }
    return false;
}

/// Methods that exist only in the modern era: sent without the modern
/// `_meta` they are malformed modern requests (-32602), not legacy ones.
pub fn requiresModernMeta(method: []const u8) bool {
    return std.mem.eql(u8, method, "server/discover");
}

/// `data` of an `UnsupportedProtocolVersionError`: every supported version
/// and the requested one. Containers live in `allocator` (an arena).
pub fn unsupportedVersionData(allocator: std.mem.Allocator, requested: []const u8) !std.json.Value {
    var supported: std.json.Array = .init(allocator);
    for (supported_versions) |version| try supported.append(.{ .string = version });
    var data: std.json.ObjectMap = .empty;
    try data.put(allocator, "supported", .{ .array = supported });
    try data.put(allocator, "requested", .{ .string = requested });
    return .{ .object = data };
}

/// `data` of a `MissingRequiredClientCapabilityError`: the client
/// capabilities the request needs, as a `ClientCapabilities` object.
/// No zigars request needs one today: elicitation and sampling are optional
/// enhancements with a deterministic fallback.
pub fn missingCapabilityData(allocator: std.mem.Allocator, required_capabilities: std.json.Value) !std.json.Value {
    var data: std.json.ObjectMap = .empty;
    try data.put(allocator, "requiredCapabilities", required_capabilities);
    return .{ .object = data };
}

/// Returns `result` as a modern result: its members, `resultType`
/// `"complete"` unless already set, and `_meta` with `server_info` under
/// `io.modelcontextprotocol/serverInfo` next to any existing `_meta` keys.
/// The input is not modified: the new containers live in `allocator` (an
/// arena) and share the member values.
pub fn stampResult(allocator: std.mem.Allocator, result: ?std.json.Value, server_info: std.json.Value) !std.json.Value {
    var stamped: std.json.ObjectMap = .empty;
    var meta: std.json.ObjectMap = .empty;
    if (result) |value| {
        if (value == .object) {
            var it = value.object.iterator();
            while (it.next()) |entry| {
                if (std.mem.eql(u8, entry.key_ptr.*, "_meta")) {
                    if (entry.value_ptr.* == .object) {
                        var meta_it = entry.value_ptr.object.iterator();
                        while (meta_it.next()) |meta_entry| try meta.put(allocator, meta_entry.key_ptr.*, meta_entry.value_ptr.*);
                    }
                    continue;
                }
                try stamped.put(allocator, entry.key_ptr.*, entry.value_ptr.*);
            }
        }
    }
    if (stamped.get("resultType") == null) try stamped.put(allocator, "resultType", .{ .string = "complete" });
    try meta.put(allocator, meta_server_info, server_info);
    try stamped.put(allocator, "_meta", .{ .object = meta });
    return .{ .object = stamped };
}

/// `cacheScope` of a cacheable modern result.
pub const CacheScope = enum { public, private };

/// Freshness hint (`ttlMs`, `cacheScope`) for a cacheable modern result.
pub const CacheHint = struct {
    ttl_ms: u64,
    scope: CacheScope,
};

/// One hour. Tools, prompts, resources, and templates are registered once at
/// startup (`--profile` is fixed per process, every `listChanged` is false),
/// so these lists cannot change while the process runs; the hour bounds how
/// long a client keeps a list after the server is restarted with other flags.
pub const static_ttl_ms: u64 = 60 * 60 * 1000;

/// `server/discover`: versions, capabilities, and instructions are fixed per
/// process and hold nothing user-specific.
pub const discover_hint: CacheHint = .{ .ttl_ms = static_ttl_ms, .scope = .public };
/// `tools/list`, `prompts/list`, `resources/templates/list`: the static
/// registries, identical for every caller of this process.
pub const registry_hint: CacheHint = .{ .ttl_ms = static_ttl_ms, .scope = .public };
/// `resources/list`: the registered set is static, but its entries describe
/// this workspace, so shared caches must not reuse it.
pub const resource_list_hint: CacheHint = .{ .ttl_ms = static_ttl_ms, .scope = .private };

/// Resources whose content is fixed for the process lifetime: renderings of
/// the static tool catalog.
const process_static_resources = [_][]const u8{ "zigars://tools/capabilities", "zigars://tools/schema" };

/// `resources/read` hint for `uri`. Everything is private (it describes this
/// workspace). Catalog renderings are fixed per process; every other
/// resource reflects runtime state or workspace files that change with any
/// tool call or edit, and a modern client gets no change notification, so
/// it is immediately stale (`ttlMs` 0).
pub fn resourceReadHint(uri: []const u8) CacheHint {
    for (process_static_resources) |static_uri| {
        if (std.mem.eql(u8, uri, static_uri)) return .{ .ttl_ms = static_ttl_ms, .scope = .private };
    }
    return .{ .ttl_ms = 0, .scope = .private };
}

/// Adds `ttlMs` and `cacheScope` to `result` (containers in `allocator`).
pub fn putCacheHint(allocator: std.mem.Allocator, result: *std.json.ObjectMap, hint: CacheHint) !void {
    try result.put(allocator, "ttlMs", .{ .integer = @intCast(hint.ttl_ms) });
    try result.put(allocator, "cacheScope", .{ .string = @tagName(hint.scope) });
}

/// Parses the client capability subset zigars reads (roots, sampling,
/// elicitation) without retaining borrowed JSON.
pub fn parseClientCapabilities(value: std.json.Value) types.ClientCapabilities {
    if (value != .object) return .{};
    const obj = value.object;
    return .{
        .roots = if (obj.get("roots")) |roots| parseRootsCapability(roots) else null,
        .sampling = if (obj.get("sampling")) |sampling| parseSamplingCapability(sampling) else null,
        .elicitation = if (obj.get("elicitation")) |elicitation| parseElicitationCapability(elicitation) else null,
    };
}

/// Parses a log level name; null for anything else.
pub fn parseLogLevel(level: []const u8) ?types.LoggingLevel {
    return std.meta.stringToEnum(types.LoggingLevel, level);
}

/// Whether a notification declares the modern era. The 2026-07-28 revision
/// has no `notifications/initialized` or `notifications/roots/list_changed`;
/// one tagged modern must not drive legacy session state.
pub fn notificationIsModern(params: ?std.json.Value) bool {
    return declaresModern(params);
}

/// The `_meta` object of request params, or null.
fn requestMeta(params: ?std.json.Value) ?std.json.ObjectMap {
    const value = params orelse return null;
    if (value != .object) return null;
    const meta = value.object.get("_meta") orelse return null;
    if (meta != .object) return null;
    return meta.object;
}

/// Name and version of an `Implementation` object; null when malformed.
fn parseClientInfo(value: std.json.Value) ?ClientInfo {
    if (value != .object) return null;
    const name = value.object.get("name") orelse return null;
    const version = value.object.get("version") orelse return null;
    if (name != .string or version != .string) return null;
    return .{ .name = name.string, .version = version.string };
}

/// Parses roots/listChanged support without retaining borrowed JSON.
fn parseRootsCapability(value: std.json.Value) ?types.RootsCapability {
    if (value != .object) return .{};
    return .{ .listChanged = if (value.object.get("listChanged")) |list_changed| list_changed == .bool and list_changed.bool else false };
}

/// Parses sampling support without retaining borrowed JSON.
fn parseSamplingCapability(value: std.json.Value) ?types.SamplingCapability {
    if (value != .object) return .{};
    const obj = value.object;
    return .{
        .context = if (obj.get("context")) |_| .{} else null,
        .tools = if (obj.get("tools")) |_| .{} else null,
    };
}

/// Parses elicitation support without retaining borrowed JSON.
fn parseElicitationCapability(value: std.json.Value) ?types.ElicitationCapability {
    if (value != .object) return .{};
    const obj = value.object;
    return .{
        .form = if (obj.get("form")) |_| .{} else null,
        .url = if (obj.get("url")) |_| .{} else null,
    };
}
