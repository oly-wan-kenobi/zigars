//! Dual-era serving tests (MCP 2026-07-28 next to 2025-11-25). Pins: a
//! request carrying the modern `_meta` is served without `initialize` and
//! leaves the legacy session untouched; `server/discover` advertises every
//! supported version and only implemented capabilities; modern results carry
//! `resultType`, serverInfo, and deliberate cache hints while legacy results
//! keep their exact shape; methods the revision removed are method-not-found
//! for modern requests only; version and envelope errors use the modern
//! codes; per-request client capabilities never reach the session or enable
//! server-to-client requests; and `tools/list` order is deterministic.

const std = @import("std");
const mcp = @import("mcp");
const server_mod = @import("../../adapters/mcp/server.zig");

const Server = server_mod.Server;

const modern_meta =
    \\"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{},"io.modelcontextprotocol/clientInfo":{"name":"era-test","version":"1"}}
;

/// Send-only transport capturing every frame the server writes.
const CaptureTransport = struct {
    sent: std.ArrayList([]const u8) = .empty,

    fn deinit(self: *CaptureTransport) void {
        for (self.sent.items) |message| std.testing.allocator.free(message);
        self.sent.deinit(std.testing.allocator);
    }

    fn transport(self: *CaptureTransport) mcp.transport.Transport {
        return .{ .ptr = self, .vtable = &.{ .send = send, .receive = receive, .close = close } };
    }

    fn send(ptr: *anyopaque, _: std.Io, _: std.mem.Allocator, message: []const u8) mcp.transport.Transport.SendError!void {
        const self: *CaptureTransport = @ptrCast(@alignCast(ptr));
        const owned = std.testing.allocator.dupe(u8, message) catch return error.OutOfMemory;
        self.sent.append(std.testing.allocator, owned) catch {
            std.testing.allocator.free(owned);
            return error.OutOfMemory;
        };
    }

    fn receive(_: *anyopaque, _: std.Io, _: std.mem.Allocator) mcp.transport.Transport.ReceiveError!?[]const u8 {
        return error.EndOfStream;
    }

    fn close(_: *anyopaque) void {}

    /// The last frame written, parsed.
    fn last(self: *CaptureTransport) !std.json.Parsed(std.json.Value) {
        const frame = self.sent.getLastOrNull() orelse return error.TestExpectedEqual;
        return std.json.parseFromSlice(std.json.Value, std.testing.allocator, frame, .{});
    }
};

/// A server wired to a capture transport, with one tool, resource, template,
/// and prompt registered.
const Harness = struct {
    server: Server,
    capture: CaptureTransport = .{},

    fn init(self: *Harness) !void {
        self.* = .{ .server = Server.init(std.testing.allocator, .{
            .name = "era-server",
            .version = "3.2.1",
            .title = "Era Server",
            .instructions = "Use the era tools.",
            .trustManifestUri = "zigars://trust/manifest",
        }) };
        errdefer self.server.deinit();
        try self.server.addTool(.{ .name = "alpha", .description = "first", .handler = okTool, .execution = .{ .taskSupport = "optional" } });
        try self.server.addTool(.{ .name = "beta", .description = "second", .handler = protocolHelperTool });
        try self.server.addTool(.{ .name = "gamma", .description = "third", .handler = okTool });
        try self.server.addResource(.{ .uri = "zigars://jobs", .name = "jobs", .handler = textResource });
        try self.server.addResource(.{ .uri = "zigars://tools/schema", .name = "tool-schema", .handler = textResource });
        try self.server.addResourceTemplate(.{ .uriTemplate = "zigars://file/{+path}/symbols", .name = "file-symbols" });
        try self.server.addPrompt(.{ .name = "workflow", .description = "A workflow", .handler = promptHandler });
        self.server.enableCompletions();
        self.server.enableLogging();
        self.server.enableResourceSubscriptions();
        try self.server.allowResourceSubscription("zigars://jobs");
        self.server.transport = self.capture.transport();
    }

    fn deinit(self: *Harness) void {
        self.server.deinit();
        self.capture.deinit();
    }

    /// Handles one inbound frame and returns the server's last reply, parsed.
    fn exchange(self: *Harness, frame: []const u8) !std.json.Parsed(std.json.Value) {
        const before = self.capture.sent.items.len;
        try self.server.handleMessage(std.testing.io, std.testing.allocator, frame);
        if (self.capture.sent.items.len == before) return error.TestExpectedEqual;
        return self.capture.last();
    }

    /// Runs the legacy handshake, declaring `capabilities_json` for the session.
    fn initializeLegacy(self: *Harness, capabilities_json: []const u8) !void {
        const frame = try std.fmt.allocPrint(std.testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":\"init\",\"method\":\"initialize\",\"params\":{{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{s},\"clientInfo\":{{\"name\":\"legacy-client\",\"version\":\"7\"}}}}}}", .{capabilities_json});
        defer std.testing.allocator.free(frame);
        const reply = try self.exchange(frame);
        reply.deinit();
        try self.server.handleMessage(std.testing.io, std.testing.allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");
        try std.testing.expectEqual(server_mod.ServerState.ready, self.server.state);
    }
};

fn okTool(_: ?*anyopaque, _: *Server, _: std.Io, _: std.mem.Allocator, _: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    const content = comptime [_]mcp.types.ContentBlock{.{ .text = .{ .text = "ok" } }};
    return .{ .content = &content, .structuredContent = .{ .bool = true } };
}

/// Reports whether a server-to-client helper is available to this request:
/// it asks for elicitation, which a modern request must never get.
fn protocolHelperTool(_: ?*anyopaque, server: *Server, io: std.Io, allocator: std.mem.Allocator, _: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    const response = server.requestClientProtocol(io, allocator, .{
        .feature = .elicitation,
        .method = "elicitation/create",
        .params = .{ .object = .empty },
        .timeout_ms = 50,
    }) catch return error.OutOfMemory;
    if (response.status == .unsupported and std.mem.indexOf(u8, response.unavailable_reason, "2026-07-28") != null) {
        const content = comptime [_]mcp.types.ContentBlock{.{ .text = .{ .text = "helper-unsupported-for-modern" } }};
        return .{ .content = &content };
    }
    const content = comptime [_]mcp.types.ContentBlock{.{ .text = .{ .text = "helper-attempted" } }};
    return .{ .content = &content };
}

fn textResource(_: ?*anyopaque, _: std.Io, _: std.mem.Allocator, uri: []const u8) mcp.resources.ResourceError!mcp.resources.ResourceContent {
    return .{ .uri = uri, .mimeType = "text/plain", .text = "body" };
}

fn promptHandler(_: ?*anyopaque, _: std.Io, _: std.mem.Allocator, _: ?std.json.Value) mcp.prompts.PromptError![]const mcp.prompts.PromptMessage {
    const messages = comptime [_]mcp.prompts.PromptMessage{.{ .role = .user, .content = .{ .text = .{ .text = "hello" } } }};
    return &messages;
}

fn modernRequest(comptime id: []const u8, comptime method: []const u8, comptime extra_params: []const u8) []const u8 {
    return "{\"jsonrpc\":\"2.0\",\"id\":" ++ id ++ ",\"method\":\"" ++ method ++ "\",\"params\":{" ++ modern_meta ++ extra_params ++ "}}";
}

fn result(parsed: std.json.Parsed(std.json.Value)) std.json.ObjectMap {
    return parsed.value.object.get("result").?.object;
}

fn errorCode(parsed: std.json.Parsed(std.json.Value)) i64 {
    return parsed.value.object.get("error").?.object.get("code").?.integer;
}

fn expectStamped(obj: std.json.ObjectMap) !void {
    try std.testing.expectEqualStrings("complete", obj.get("resultType").?.string);
    const info = obj.get("_meta").?.object.get("io.modelcontextprotocol/serverInfo").?.object;
    try std.testing.expectEqualStrings("era-server", info.get("name").?.string);
    try std.testing.expectEqualStrings("3.2.1", info.get("version").?.string);
    try std.testing.expectEqualStrings("Era Server", info.get("title").?.string);
}

fn expectCacheHint(obj: std.json.ObjectMap, ttl_ms: i64, scope: []const u8) !void {
    try std.testing.expectEqual(ttl_ms, obj.get("ttlMs").?.integer);
    try std.testing.expectEqualStrings(scope, obj.get("cacheScope").?.string);
}

fn expectLegacyShape(obj: std.json.ObjectMap) !void {
    try std.testing.expect(obj.get("resultType") == null);
    try std.testing.expect(obj.get("ttlMs") == null);
    try std.testing.expect(obj.get("cacheScope") == null);
    if (obj.get("_meta")) |meta| try std.testing.expect(meta.object.get("io.modelcontextprotocol/serverInfo") == null);
}

test "server/discover answers a modern request without initialize" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const reply = try h.exchange(modernRequest("1", "server/discover", ""));
    defer reply.deinit();
    const obj = result(reply);
    try expectStamped(obj);
    try expectCacheHint(obj, 3_600_000, "public");

    const versions = obj.get("supportedVersions").?.array.items;
    try std.testing.expectEqualStrings("2026-07-28", versions[0].string);
    try std.testing.expectEqualStrings("2025-11-25", versions[1].string);
    try std.testing.expectEqual(@as(usize, 5), versions.len);

    const caps = obj.get("capabilities").?.object;
    try std.testing.expect(!caps.get("tools").?.object.get("listChanged").?.bool);
    // subscriptions/listen delivers updates of the subscribable resources.
    try std.testing.expect(caps.get("resources").?.object.get("subscribe").?.bool);
    try std.testing.expect(caps.get("prompts") != null);
    try std.testing.expect(caps.get("completions") != null);
    try std.testing.expectEqual(@as(usize, 0), caps.get("extensions").?.object.count());
    // Request-scoped log messages reach this transport; no tasks extension.
    try std.testing.expect(caps.get("logging") != null);
    try std.testing.expect(caps.get("tasks") == null);

    try std.testing.expectEqualStrings("Use the era tools.", obj.get("instructions").?.string);
    const trust = obj.get("_meta").?.object.get("dev.zigars/trustManifest").?.object;
    try std.testing.expectEqualStrings("zigars://trust/manifest", trust.get("uri").?.string);
    // Serving a modern request leaves the legacy lifecycle alone.
    try std.testing.expectEqual(server_mod.ServerState.uninitialized, h.server.state);
    try std.testing.expect(h.server.client_info == null);
    try std.testing.expect(h.server.client_capabilities == null);
}

test "modern list results carry cache hints and drop legacy-only members" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const tools = try h.exchange(modernRequest("2", "tools/list", ""));
    defer tools.deinit();
    const tools_obj = result(tools);
    try expectStamped(tools_obj);
    try expectCacheHint(tools_obj, 3_600_000, "public");
    for (tools_obj.get("tools").?.array.items) |tool| try std.testing.expect(tool.object.get("execution") == null);

    const prompts = try h.exchange(modernRequest("3", "prompts/list", ""));
    defer prompts.deinit();
    try expectStamped(result(prompts));
    try expectCacheHint(result(prompts), 3_600_000, "public");

    const templates = try h.exchange(modernRequest("4", "resources/templates/list", ""));
    defer templates.deinit();
    try expectCacheHint(result(templates), 3_600_000, "public");

    const resources = try h.exchange(modernRequest("5", "resources/list", ""));
    defer resources.deinit();
    try expectStamped(result(resources));
    try expectCacheHint(result(resources), 3_600_000, "private");

    // Runtime state is immediately stale; the static catalog lasts the hour.
    const jobs = try h.exchange(modernRequest("6", "resources/read", ",\"uri\":\"zigars://jobs\""));
    defer jobs.deinit();
    try expectStamped(result(jobs));
    try expectCacheHint(result(jobs), 0, "private");
    const schema = try h.exchange(modernRequest("7", "resources/read", ",\"uri\":\"zigars://tools/schema\""));
    defer schema.deinit();
    try expectCacheHint(result(schema), 3_600_000, "private");

    // Non-cacheable results are stamped but carry no hints.
    const prompt = try h.exchange(modernRequest("8", "prompts/get", ",\"name\":\"workflow\""));
    defer prompt.deinit();
    try expectStamped(result(prompt));
    try std.testing.expect(result(prompt).get("ttlMs") == null);
}

test "tools/list order is deterministic registration order" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const first = try h.exchange(modernRequest("1", "tools/list", ""));
    defer first.deinit();
    const items = result(first).get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), items.len);
    try std.testing.expectEqualStrings("alpha", items[0].object.get("name").?.string);
    try std.testing.expectEqualStrings("beta", items[1].object.get("name").?.string);
    try std.testing.expectEqualStrings("gamma", items[2].object.get("name").?.string);
    const first_bytes = try std.testing.allocator.dupe(u8, h.capture.sent.getLast());
    defer std.testing.allocator.free(first_bytes);

    const second = try h.exchange(modernRequest("1", "tools/list", ""));
    defer second.deinit();
    try std.testing.expectEqualStrings(first_bytes, h.capture.sent.getLast());
}

test "modern tool results merge serverInfo with the correlation _meta" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const reply = try h.exchange(modernRequest("\"call-1\"", "tools/call", ",\"name\":\"alpha\",\"arguments\":{}"));
    defer reply.deinit();
    const obj = result(reply);
    try expectStamped(obj);
    try std.testing.expect(obj.get("structuredContent").?.bool);
    try std.testing.expect(!obj.get("isError").?.bool);
    const correlation = obj.get("_meta").?.object.get("dev.zigars/correlation").?.object;
    try std.testing.expectEqualStrings("alpha", correlation.get("tool_name").?.string);
    try std.testing.expect(obj.get("ttlMs") == null);
}

test "methods removed in 2026-07-28 are method-not-found for modern requests only" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const removed = [_][]const u8{
        modernRequest("1", "ping", ""),
        modernRequest("2", "logging/setLevel", ",\"level\":\"debug\""),
        modernRequest("3", "resources/subscribe", ",\"uri\":\"zigars://jobs\""),
        modernRequest("4", "resources/unsubscribe", ",\"uri\":\"zigars://jobs\""),
        modernRequest("5", "tasks/list", ""),
        modernRequest("6", "shutdown", ""),
        modernRequest("7", "tasks/update", ",\"taskId\":\"1\""),
    };
    for (removed) |frame| {
        const reply = try h.exchange(frame);
        defer reply.deinit();
        try std.testing.expectEqual(@as(i64, -32601), errorCode(reply));
    }
    try std.testing.expectEqual(server_mod.ServerState.uninitialized, h.server.state);

    // The same methods keep working for the legacy session.
    try h.initializeLegacy("{}");
    const ping = try h.exchange("{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"ping\"}");
    defer ping.deinit();
    try std.testing.expectEqual(@as(usize, 0), result(ping).count());
    const level = try h.exchange("{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"logging/setLevel\",\"params\":{\"level\":\"error\"}}");
    defer level.deinit();
    try std.testing.expect(level.value.object.get("result") != null);
    try std.testing.expect(!h.server.logLevelEnabled(.warning));
}

test "an unsupported version gets UnsupportedProtocolVersionError with every supported version" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    for ([_][]const u8{ "1900-01-01", "2025-11-25" }) |version| {
        const frame = try std.fmt.allocPrint(std.testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\",\"params\":{{\"_meta\":{{\"io.modelcontextprotocol/protocolVersion\":\"{s}\",\"io.modelcontextprotocol/clientCapabilities\":{{}}}}}}}}", .{version});
        defer std.testing.allocator.free(frame);
        const reply = try h.exchange(frame);
        defer reply.deinit();
        const err = reply.value.object.get("error").?.object;
        try std.testing.expectEqual(@as(i64, -32022), err.get("code").?.integer);
        try std.testing.expectEqualStrings("Unsupported protocol version", err.get("message").?.string);
        const data = err.get("data").?.object;
        try std.testing.expectEqualStrings(version, data.get("requested").?.string);
        const supported = data.get("supported").?.array.items;
        try std.testing.expectEqualStrings("2026-07-28", supported[0].string);
        try std.testing.expectEqualStrings("2024-11-05", supported[supported.len - 1].string);
    }
}

test "malformed modern _meta and envelope-less discover are invalid params" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const frames = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\"}}}",
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{},\"io.modelcontextprotocol/clientInfo\":7}}}",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"server/discover\"}",
    };
    for (frames) |frame| {
        const reply = try h.exchange(frame);
        defer reply.deinit();
        try std.testing.expectEqual(@as(i64, -32602), errorCode(reply));
    }
    // A legacy session does not make discover legal without the envelope.
    try h.initializeLegacy("{}");
    const discover = try h.exchange("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"server/discover\",\"params\":{}}");
    defer discover.deinit();
    try std.testing.expectEqual(@as(i64, -32602), errorCode(discover));
}

test "a modern resource miss is invalid params (-32602)" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const reply = try h.exchange(modernRequest("1", "resources/read", ",\"uri\":\"zigars://missing\""));
    defer reply.deinit();
    try std.testing.expectEqual(@as(i64, -32602), errorCode(reply));
}

test "legacy requests keep the handshake gate and their exact result shape" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const early = try h.exchange("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}");
    defer early.deinit();
    try std.testing.expectEqual(@as(i64, -32002), errorCode(early));

    // `initialize` selects legacy semantics even when it carries modern _meta.
    const init_reply = try h.exchange("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"c\",\"version\":\"1\"}," ++ modern_meta ++ "}}");
    defer init_reply.deinit();
    const init_obj = result(init_reply);
    try std.testing.expectEqualStrings("2025-11-25", init_obj.get("protocolVersion").?.string);
    try std.testing.expectEqualStrings("era-server", init_obj.get("serverInfo").?.object.get("name").?.string);
    try std.testing.expect(init_obj.get("capabilities").?.object.get("logging") != null);
    try expectLegacyShape(init_obj);
    try h.server.handleMessage(std.testing.io, std.testing.allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");

    const frames = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/list\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"resources/list\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"resources/read\",\"params\":{\"uri\":\"zigars://jobs\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"prompts/list\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"alpha\",\"arguments\":{}}}",
    };
    for (frames) |frame| {
        const reply = try h.exchange(frame);
        defer reply.deinit();
        try expectLegacyShape(result(reply));
    }
    // Legacy tools/list still projects `execution`.
    const tools = try h.exchange("{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/list\"}");
    defer tools.deinit();
    try std.testing.expect(result(tools).get("tools").?.array.items[0].object.get("execution") != null);
}

test "per-request client capabilities stay per request and never enable server requests" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    // The legacy session declares elicitation; a modern request must still
    // never receive a server-to-client request.
    try h.initializeLegacy("{\"elicitation\":{\"form\":{}}}");
    const sent_before = h.capture.sent.items.len;

    const modern_call = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"beta\",\"arguments\":{},\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{\"elicitation\":{\"form\":{}},\"sampling\":{}},\"io.modelcontextprotocol/clientInfo\":{\"name\":\"modern-client\",\"version\":\"2\"}}}}";
    const reply = try h.exchange(modern_call);
    defer reply.deinit();
    try expectStamped(result(reply));
    const text = result(reply).get("content").?.array.items[0].object.get("text").?.string;
    try std.testing.expectEqualStrings("helper-unsupported-for-modern", text);
    // Exactly one frame: the response. No elicitation/create went out.
    try std.testing.expectEqual(sent_before + 1, h.capture.sent.items.len);
    try std.testing.expectEqual(@as(usize, 0), h.server.pending_requests.count());

    // The session keeps what `initialize` declared; nothing from the modern request.
    try std.testing.expectEqualStrings("legacy-client", h.server.client_info.?.name);
    try std.testing.expect(h.server.client_capabilities.?.sampling == null);
    try std.testing.expect(h.server.supportsElicitation());
    try std.testing.expectEqual(server_mod.ProtocolEra.handshake, h.server.requestEra());
}

test "modern-tagged legacy notifications do not drive the handshake" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const init_reply = try h.exchange("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"c\",\"version\":\"1\"}}}");
    init_reply.deinit();
    try h.server.handleMessage(std.testing.io, std.testing.allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\",\"params\":{" ++ modern_meta ++ "}}");
    try std.testing.expectEqual(server_mod.ServerState.initializing, h.server.state);
    try h.server.handleMessage(std.testing.io, std.testing.allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");
    try std.testing.expectEqual(server_mod.ServerState.ready, h.server.state);
}

test "MissingRequiredClientCapabilityError carries the required capabilities" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var required: std.json.ObjectMap = .empty;
    try required.put(arena.allocator(), "elicitation", .{ .object = .empty });
    try h.server.sendMissingClientCapability(std.testing.io, std.testing.allocator, .{ .integer = 9 }, .{ .object = required });
    const reply = try h.capture.last();
    defer reply.deinit();
    const err = reply.value.object.get("error").?.object;
    try std.testing.expectEqual(@as(i64, -32021), err.get("code").?.integer);
    try std.testing.expect(err.get("data").?.object.get("requiredCapabilities").?.object.get("elicitation") != null);
}
