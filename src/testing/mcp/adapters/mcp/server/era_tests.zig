//! Unit tests for MCP protocol-era detection and the modern (2026-07-28)
//! projection helpers in server/era.zig. Pins: the protocol-version `_meta`
//! key alone selects the modern era; an unknown version is reported with the
//! requested string; missing or mistyped required `_meta` fields are
//! invalid-params messages; the modern method surface excludes everything the
//! revision removed; stamping adds `resultType` and serverInfo without
//! touching the input; and the cache hints are public only for static,
//! caller-independent lists.

const std = @import("std");
const mcp = @import("mcp");
const era = @import("../../../../../adapters/mcp/server/era.zig");

fn parse(allocator: std.mem.Allocator, json: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, allocator, json, .{});
}

fn detectJson(allocator: std.mem.Allocator, params_json: []const u8) !struct { parsed: std.json.Parsed(std.json.Value), detection: era.Detection } {
    const parsed = try parse(allocator, params_json);
    return .{ .parsed = parsed, .detection = era.detect(parsed.value) };
}

test "requests without the protocol-version _meta key are legacy" {
    const allocator = std.testing.allocator;
    try std.testing.expect(era.detect(null) == .handshake);
    const cases = [_][]const u8{
        "{}",
        "[]",
        "{\"_meta\":[]}",
        "{\"_meta\":{\"progressToken\":1}}",
        // Capabilities without a version do not make a request modern.
        "{\"_meta\":{\"io.modelcontextprotocol/clientCapabilities\":{}}}",
    };
    for (cases) |case| {
        const result = try detectJson(allocator, case);
        defer result.parsed.deinit();
        try std.testing.expect(result.detection == .handshake);
        try std.testing.expect(!era.declaresModern(result.parsed.value));
    }
}

test "a valid modern request yields a per-request context" {
    const allocator = std.testing.allocator;
    const result = try detectJson(allocator,
        \\{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28",
        \\"io.modelcontextprotocol/clientCapabilities":{"elicitation":{"form":{}},"roots":{"listChanged":true}},
        \\"io.modelcontextprotocol/clientInfo":{"name":"probe","version":"9.1"},
        \\"io.modelcontextprotocol/logLevel":"warning"}}
    );
    defer result.parsed.deinit();
    try std.testing.expect(era.declaresModern(result.parsed.value));
    const context = result.detection.modern;
    try std.testing.expectEqual(era.Era.modern, context.era);
    // The version points at the static table, so it outlives the request.
    try std.testing.expectEqual(@as([*]const u8, era.modern_versions[0].ptr), context.protocol_version.ptr);
    try std.testing.expect(context.client_capabilities.elicitation.?.form != null);
    try std.testing.expect(context.client_capabilities.elicitation.?.url == null);
    // Deprecated roots (and sampling) declarations are not recorded.
    try std.testing.expect(context.client_capabilities.roots == null);
    try std.testing.expect(context.client_capabilities.sampling == null);
    try std.testing.expectEqualStrings("probe", context.client_info.?.name);
    try std.testing.expectEqualStrings("9.1", context.client_info.?.version);
    try std.testing.expectEqual(mcp.types.LoggingLevel.warning, context.log_level.?);
    try std.testing.expectEqual(era.Era.modern, result.detection.context().era);
}

test "client info and log level are optional for a modern request" {
    const allocator = std.testing.allocator;
    const result = try detectJson(allocator, "{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{}}}");
    defer result.parsed.deinit();
    const context = result.detection.modern;
    try std.testing.expect(context.client_info == null);
    try std.testing.expect(context.log_level == null);
}

test "an unknown or legacy version in _meta is an unsupported version" {
    const allocator = std.testing.allocator;
    const versions = [_][]const u8{ "1900-01-01", "2025-11-25", "" };
    for (versions) |version| {
        const json = try std.fmt.allocPrint(allocator, "{{\"_meta\":{{\"io.modelcontextprotocol/protocolVersion\":\"{s}\",\"io.modelcontextprotocol/clientCapabilities\":{{}}}}}}", .{version});
        defer allocator.free(json);
        const result = try detectJson(allocator, json);
        defer result.parsed.deinit();
        try std.testing.expectEqualStrings(version, result.detection.unsupported_version);
        // A rejected request records the legacy default (its error is never stamped).
        try std.testing.expectEqual(era.Era.handshake, result.detection.context().era);
    }
    // The version is checked before the other fields: a future revision may
    // define different required fields.
    const no_caps = try detectJson(allocator, "{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2099-01-01\"}}");
    defer no_caps.parsed.deinit();
    try std.testing.expectEqualStrings("2099-01-01", no_caps.detection.unsupported_version);
}

test "missing or mistyped modern _meta fields are invalid params" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { json: []const u8, needle: []const u8 }{
        .{ .json = "{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":20260728}}", .needle = "protocolVersion\"] must be a string" },
        .{ .json = "{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\"}}", .needle = "Missing required" },
        .{ .json = "{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":[]}}", .needle = "clientCapabilities\"] must be an object" },
        .{ .json = "{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{},\"io.modelcontextprotocol/clientInfo\":{\"name\":\"x\"}}}", .needle = "clientInfo" },
        .{ .json = "{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{},\"io.modelcontextprotocol/clientInfo\":\"x\"}}", .needle = "clientInfo" },
        .{ .json = "{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{},\"io.modelcontextprotocol/logLevel\":\"loud\"}}", .needle = "logLevel" },
        .{ .json = "{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{},\"io.modelcontextprotocol/logLevel\":3}}", .needle = "logLevel" },
    };
    for (cases) |case| {
        const result = try detectJson(allocator, case.json);
        defer result.parsed.deinit();
        const message = switch (result.detection) {
            .invalid => |value| value,
            else => return error.TestExpectedEqual,
        };
        try std.testing.expect(std.mem.indexOf(u8, message, case.needle) != null);
    }
}

test "supported versions list the modern revision first, then every legacy one" {
    try std.testing.expectEqualStrings("2026-07-28", era.supported_versions[0]);
    try std.testing.expectEqual(era.modern_versions.len + era.handshake_versions.len, era.supported_versions.len);
    try std.testing.expectEqualStrings("2025-11-25", era.supported_versions[era.modern_versions.len]);
    try std.testing.expectEqualStrings("2026-07-28", era.modernVersion("2026-07-28").?);
    try std.testing.expect(era.modernVersion("2025-11-25") == null);
}

test "the modern method surface excludes methods the revision removed" {
    const served = [_][]const u8{ "server/discover", "subscriptions/listen", "tools/list", "tools/call", "resources/list", "resources/read", "resources/templates/list", "prompts/list", "prompts/get", "completion/complete" };
    for (served) |method| try std.testing.expect(era.servesModern(method));
    const removed = [_][]const u8{ "initialize", "ping", "logging/setLevel", "resources/subscribe", "resources/unsubscribe", "tasks/get", "tasks/result", "tasks/list", "tasks/cancel", "tasks/update", "shutdown", "bogus" };
    for (removed) |method| try std.testing.expect(!era.servesModern(method));
    try std.testing.expect(era.requiresModernMeta("server/discover"));
    try std.testing.expect(era.requiresModernMeta("subscriptions/listen"));
    try std.testing.expect(!era.requiresModernMeta("tools/list"));
    try std.testing.expect(std.mem.startsWith(u8, era.modernMetaRequiredMessage("subscriptions/listen"), "subscriptions/listen "));
    try std.testing.expect(std.mem.startsWith(u8, era.modernMetaRequiredMessage("server/discover"), "server/discover "));
}

test "unsupported-version and missing-capability error data have the schema shape" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const data = try era.unsupportedVersionData(allocator, "1900-01-01");
    const supported = data.object.get("supported").?.array.items;
    try std.testing.expectEqual(era.supported_versions.len, supported.len);
    for (era.supported_versions, supported) |expected, actual| try std.testing.expectEqualStrings(expected, actual.string);
    try std.testing.expectEqualStrings("1900-01-01", data.object.get("requested").?.string);

    var required: std.json.ObjectMap = .empty;
    try required.put(allocator, "elicitation", .{ .object = .empty });
    const missing = try era.missingCapabilityData(allocator, .{ .object = required });
    try std.testing.expect(missing.object.get("requiredCapabilities").?.object.get("elicitation") != null);

    try std.testing.expectEqual(@as(i32, -32020), era.header_mismatch_code);
    try std.testing.expectEqual(@as(i32, -32021), era.missing_required_client_capability_code);
    try std.testing.expectEqual(@as(i32, -32022), era.unsupported_protocol_version_code);
}

test "stamping adds resultType and serverInfo and merges existing _meta" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const input = try parse(allocator,
        \\{"content":[],"isError":false,"_meta":{"dev.zigars/correlation":{"trace_id":"t"}}}
    );
    const server_info = try parse(allocator, "{\"name\":\"zigars\",\"version\":\"1\"}");
    const stamped = try era.stampResult(allocator, input.value, server_info.value);
    const obj = stamped.object;
    try std.testing.expectEqualStrings("complete", obj.get("resultType").?.string);
    try std.testing.expect(obj.get("content") != null);
    try std.testing.expect(!obj.get("isError").?.bool);
    const meta = obj.get("_meta").?.object;
    try std.testing.expectEqualStrings("t", meta.get("dev.zigars/correlation").?.object.get("trace_id").?.string);
    try std.testing.expectEqualStrings("zigars", meta.get(era.meta_server_info).?.object.get("name").?.string);
    // The input is untouched: the stamp builds new containers.
    try std.testing.expect(input.value.object.get("resultType") == null);
    try std.testing.expect(input.value.object.get("_meta").?.object.get(era.meta_server_info) == null);

    // An existing resultType wins; a missing result becomes a bare stamped object.
    const interim = try parse(allocator, "{\"resultType\":\"input_required\"}");
    const kept = try era.stampResult(allocator, interim.value, server_info.value);
    try std.testing.expectEqualStrings("input_required", kept.object.get("resultType").?.string);
    const empty = try era.stampResult(allocator, null, server_info.value);
    try std.testing.expectEqual(@as(usize, 2), empty.object.count());
}

test "cache hints are public only for caller-independent static lists" {
    try std.testing.expectEqual(era.CacheScope.public, era.discover_hint.scope);
    try std.testing.expectEqual(era.CacheScope.public, era.registry_hint.scope);
    try std.testing.expectEqual(era.CacheScope.private, era.resource_list_hint.scope);
    try std.testing.expectEqual(era.static_ttl_ms, era.registry_hint.ttl_ms);
    try std.testing.expectEqual(@as(u64, 3_600_000), era.static_ttl_ms);

    const catalog = era.resourceReadHint("zigars://tools/schema");
    try std.testing.expectEqual(era.CacheScope.private, catalog.scope);
    try std.testing.expectEqual(era.static_ttl_ms, catalog.ttl_ms);
    for ([_][]const u8{ "zigars://jobs", "zigars://workspace", "zigars://file/src/main.zig/symbols", "zigars://trust/manifest" }) |uri| {
        const hint = era.resourceReadHint(uri);
        try std.testing.expectEqual(era.CacheScope.private, hint.scope);
        try std.testing.expectEqual(@as(u64, 0), hint.ttl_ms);
    }

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var result: std.json.ObjectMap = .empty;
    try era.putCacheHint(arena.allocator(), &result, era.resource_list_hint);
    try std.testing.expectEqual(@as(i64, 3_600_000), result.get("ttlMs").?.integer);
    try std.testing.expectEqualStrings("private", result.get("cacheScope").?.string);
}

test "log levels parse by wire name" {
    try std.testing.expectEqual(mcp.types.LoggingLevel.warning, era.parseLogLevel("warning").?);
    try std.testing.expect(era.parseLogLevel("Warning") == null);
    try std.testing.expect(era.parseLogLevel("") == null);
}
