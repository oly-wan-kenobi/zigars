//! Tests that the MCP server correctly releases handler-owned allocations on
//! every tools/call, resources/read, and prompts/get invocation, including a
//! read of every production resource, template kind, and prompt.
//! Pins the allocation contract: deinit_result/deinitResourceContent/
//! deinitPromptMessages are called after each response is sent, preventing
//! accumulation across repeated tool-call sequences.

const std = @import("std");
const mcp = @import("mcp");

const artifact_registry = @import("../../app/usecases/artifacts/registry.zig");
const json_result = @import("../../adapters/mcp/result.zig");
const mcp_prompts = @import("../../adapters/mcp/prompts.zig");
const mcp_resources = @import("../../adapters/mcp/resources.zig");
const mcp_server = @import("../../adapters/mcp/server.zig");
const runtime_ports_mod = @import("../../bootstrap/runtime_ports.zig");
const runtime_state = @import("../../bootstrap/runtime_state.zig");
const workspace_mod = @import("../../infra/workspace/workspace.zig");

/// Transport test double that captures all outbound JSON-RPC messages.
const CaptureTransport = struct {
    messages: []const []const u8,
    index: usize = 0,
    responses: std.ArrayList([]u8) = .empty,

    /// Releases owned allocations/resources; callers must not use the value afterward.
    fn deinit(self: *CaptureTransport, allocator: std.mem.Allocator) void {
        for (self.responses.items) |response| allocator.free(response);
        self.responses.deinit(allocator);
    }

    /// Returns the transport vtable used by this test double.
    fn transport(self: *CaptureTransport) mcp.transport.Transport {
        // Keep this logic centralized so callers observe one consistent behavior path.
        return .{
            .ptr = self,
            .vtable = &.{
                .send = sendVtable,
                .receive = receiveVtable,
                .close = closeVtable,
            },
        };
    }

    /// Captures an outbound JSON-RPC message.
    fn send(self: *CaptureTransport, _: std.Io, allocator: std.mem.Allocator, message: []const u8) mcp.transport.Transport.SendError!void {
        const owned = allocator.dupe(u8, message) catch return error.OutOfMemory;
        var response_owned = true;
        defer if (response_owned) allocator.free(owned);
        self.responses.append(allocator, owned) catch return error.OutOfMemory;
        response_owned = false;
    }

    /// Dequeues the next inbound JSON-RPC message.
    fn receive(self: *CaptureTransport, _: std.Io, allocator: std.mem.Allocator) mcp.transport.Transport.ReceiveError!?[]const u8 {
        if (self.index >= self.messages.len) return error.EndOfStream;
        defer self.index += 1;
        return allocator.dupe(u8, self.messages[self.index]) catch return error.OutOfMemory;
    }

    /// Marks the scripted transport closed.
    fn close(_: *CaptureTransport) void {}

    /// Sends a JSON-RPC message through the transport vtable.
    fn sendVtable(ptr: *anyopaque, io: std.Io, allocator: std.mem.Allocator, message: []const u8) mcp.transport.Transport.SendError!void {
        const self: *CaptureTransport = @ptrCast(@alignCast(ptr));
        return self.send(io, allocator, message);
    }

    /// Receives a JSON-RPC message through the transport vtable.
    fn receiveVtable(ptr: *anyopaque, io: std.Io, allocator: std.mem.Allocator) mcp.transport.Transport.ReceiveError!?[]const u8 {
        const self: *CaptureTransport = @ptrCast(@alignCast(ptr));
        return self.receive(io, allocator);
    }

    /// Closes the transport through the transport vtable.
    fn closeVtable(ptr: *anyopaque) void {
        const self: *CaptureTransport = @ptrCast(@alignCast(ptr));
        self.close();
    }
};

test "capture transport close and json number helpers cover adapter variants" {
    const messages = [_][]const u8{};
    var transport = CaptureTransport{ .messages = &messages };
    defer transport.deinit(std.testing.allocator);

    const tx = transport.transport();
    tx.vtable.close(tx.ptr);
    try expectJsonNumber(.{ .integer = 42 }, 42);
    try expectJsonNumber(.{ .number_string = "2.5" }, 2.5);
}

test "mcp tools/call releases repeated successful structured results" {
    const allocator = std.testing.allocator;
    var server = mcp_server.Server.init(allocator, .{ .name = "memory-test", .version = "1.0.0" });
    defer server.deinit();
    server.state = .ready;

    try server.addTool(.{
        .name = "owned_success",
        .handler = successHandler,
        .deinit_result = json_result.deinitToolResult,
    });

    const messages = [_][]const u8{
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"owned_success","arguments":{"seed":"a"}}}
        ,
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"owned_success","arguments":{"seed":"b"}}}
        ,
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"owned_success","arguments":{"seed":"c"}}}
        ,
        \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"owned_success","arguments":{"seed":"d"}}}
        ,
    };
    var transport = CaptureTransport{ .messages = &messages };
    defer transport.deinit(allocator);

    try server.runWithTransport(std.testing.io, allocator, transport.transport());

    try std.testing.expectEqual(messages.len, transport.responses.items.len);
    for (transport.responses.items) |response| {
        try expectToolCallResponse(response, false, "structured_success", "owned_success");
    }
}

test "mcp tools/call releases repeated structured tool errors" {
    const allocator = std.testing.allocator;
    var server = mcp_server.Server.init(allocator, .{ .name = "memory-test", .version = "1.0.0" });
    defer server.deinit();
    server.state = .ready;

    try server.addTool(.{
        .name = "owned_error",
        .handler = structuredErrorHandler,
        .deinit_result = json_result.deinitToolResult,
    });

    const messages = [_][]const u8{
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"owned_error","arguments":{"seed":"a"}}}
        ,
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"owned_error","arguments":{"seed":"b"}}}
        ,
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"owned_error","arguments":{"seed":"c"}}}
        ,
        \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"owned_error","arguments":{"seed":"d"}}}
        ,
    };
    var transport = CaptureTransport{ .messages = &messages };
    defer transport.deinit(allocator);

    try server.runWithTransport(std.testing.io, allocator, transport.transport());

    try std.testing.expectEqual(messages.len, transport.responses.items.len);
    for (transport.responses.items) |response| {
        try expectToolCallResponse(response, true, "structured_error", "owned_error");
    }
}

test "mcp resources/read releases repeated owned resource content" {
    const allocator = std.testing.allocator;
    var server = mcp_server.Server.init(allocator, .{ .name = "memory-test", .version = "1.0.0" });
    defer server.deinit();
    server.state = .ready;

    try server.addResourceWithDeinit(.{
        .uri = "zigars://owned-resource",
        .name = "owned resource",
        .handler = ownedResourceHandler,
    }, json_result.deinitResourceContent);

    const messages = [_][]const u8{
        \\{"jsonrpc":"2.0","id":1,"method":"resources/read","params":{"uri":"zigars://owned-resource"}}
        ,
        \\{"jsonrpc":"2.0","id":2,"method":"resources/read","params":{"uri":"zigars://owned-resource"}}
        ,
        \\{"jsonrpc":"2.0","id":3,"method":"resources/read","params":{"uri":"zigars://owned-resource"}}
        ,
        \\{"jsonrpc":"2.0","id":4,"method":"resources/read","params":{"uri":"zigars://owned-resource"}}
        ,
    };
    var transport = CaptureTransport{ .messages = &messages };
    defer transport.deinit(allocator);

    try server.runWithTransport(std.testing.io, allocator, transport.transport());

    try std.testing.expectEqual(messages.len, transport.responses.items.len);
    for (transport.responses.items) |response| {
        try expectResourceReadResponse(response, "owned resource text");
    }
}

test "mcp prompts/get releases repeated owned prompt messages" {
    const allocator = std.testing.allocator;
    var server = mcp_server.Server.init(allocator, .{ .name = "memory-test", .version = "1.0.0" });
    defer server.deinit();
    server.state = .ready;

    try server.addPromptWithDeinit(.{
        .name = "owned_prompt",
        .handler = ownedPromptHandler,
    }, json_result.deinitPromptMessages);

    const messages = [_][]const u8{
        \\{"jsonrpc":"2.0","id":1,"method":"prompts/get","params":{"name":"owned_prompt","arguments":{}}}
        ,
        \\{"jsonrpc":"2.0","id":2,"method":"prompts/get","params":{"name":"owned_prompt","arguments":{}}}
        ,
        \\{"jsonrpc":"2.0","id":3,"method":"prompts/get","params":{"name":"owned_prompt","arguments":{}}}
        ,
        \\{"jsonrpc":"2.0","id":4,"method":"prompts/get","params":{"name":"owned_prompt","arguments":{}}}
        ,
    };
    var transport = CaptureTransport{ .messages = &messages };
    defer transport.deinit(allocator);

    try server.runWithTransport(std.testing.io, allocator, transport.transport());

    try std.testing.expectEqual(messages.len, transport.responses.items.len);
    for (transport.responses.items) |response| {
        try expectPromptGetResponse(response, "owned prompt text");
    }
}

/// One production resources/read request and the text its content must carry.
const ResourceReadCase = struct {
    /// Request URI, owned by the test allocator.
    uri: []u8,
    /// Substring the returned resource text must contain; null only checks
    /// that a non-error content block came back.
    needle: ?[]const u8 = null,
};

test "mcp resources/read and prompts/get release every production resource, template, and prompt" {
    // Drives the real registered handlers (resources.zig/prompts.zig over
    // bootstrap RuntimePorts and a real temp workspace) through the server with
    // the leak-checking testing allocator. Every static resource, every
    // template kind (file templates in both raw and RFC 6570 percent-encoded
    // spellings, plus artifacts), and every prompt is read; any intermediate
    // std.json tree or parser allocation that escapes the per-request arena
    // fails the test as a leak.
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const artifact_text = "artifact text for the resource leak test";

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root/src");
    try tmp.dir.createDirPath(io, "root/zig-out");
    try tmp.dir.createDirPath(io, "root/.zigars-cache/artifacts");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/src/main.zig", .data = "const std = @import(\"std\");\nconst lib = @import(\"lib.zig\");\npub fn main() void {\n    _ = lib.answer;\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "root/src/lib.zig", .data = "pub const answer = 42;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "root/zig-out/artifact.txt", .data = artifact_text });
    const artifact_sha = try artifact_registry.sha256Hex(allocator, artifact_text);
    defer allocator.free(artifact_sha);
    const registry_line = try std.fmt.allocPrint(allocator,
        \\{{"path":"zig-out/artifact.txt","abs_path":"/repo/zig-out/artifact.txt","bytes":{d},"sha256":"{s}","indexed_at_unix_ms":1,"provenance":{{"producer":"fixture","artifact_kind":"text","toolchain":{{"zig_path":"zig"}}}}}}
        \\
    , .{ artifact_text.len, artifact_sha });
    defer allocator.free(registry_line);
    try tmp.dir.writeFile(io, .{ .sub_path = "root/" ++ artifact_registry.default_registry_path, .data = registry_line });

    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "root" });
    defer allocator.free(base);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
    defer allocator.free(root);

    var app = runtime_state.App{
        .allocator = allocator,
        .io = io,
        .config = .{ .workspace = root, .zls_path = "/definitely/missing/zls" },
        .workspace = try workspace_mod.Workspace.init(allocator, io, root, null),
        .runtime_ux = .{ .wall_clock = .{ .io = io } },
    };
    defer app.workspace.deinit();
    var runtime_ports = runtime_ports_mod.RuntimePorts.init(&app, .{ .workspace_read_resolution = .input });

    var server = mcp_server.Server.init(allocator, .{ .name = "memory-test", .version = "1.0.0" });
    defer server.deinit();
    server.state = .ready;
    try mcp_resources.registerResources(&server, &runtime_ports);
    try mcp_prompts.registerPrompts(&server, &runtime_ports);

    var cases: std.ArrayList(ResourceReadCase) = .empty;
    defer {
        for (cases.items) |case| allocator.free(case.uri);
        cases.deinit(allocator);
    }
    var resource_iter = server.resources.iterator();
    while (resource_iter.next()) |entry| {
        try cases.append(allocator, .{ .uri = try allocator.dupe(u8, entry.key_ptr.*) });
    }
    const static_count = cases.items.len;
    try std.testing.expect(static_count >= 10);
    const template_cases = [_]struct { uri: []const u8, needle: []const u8 }{
        .{ .uri = "zigars://file/src/main.zig/symbols", .needle = "\"resource_kind\": \"symbols\"" },
        .{ .uri = "zigars://file/src%2Fmain.zig/symbols", .needle = "\"path\": \"src/main.zig\"" },
        .{ .uri = "zigars://file/src/main.zig/diagnostics", .needle = "zigars_file_diagnostics_resource" },
        .{ .uri = "zigars://file/src%2Fmain.zig/diagnostics", .needle = "zigars_file_diagnostics_resource" },
        .{ .uri = "zigars://file/src/main.zig/imports", .needle = "lib.zig" },
        .{ .uri = "zigars://file/src%2Fmain.zig/imports", .needle = "lib.zig" },
    };
    for (template_cases) |case| {
        try cases.append(allocator, .{ .uri = try allocator.dupe(u8, case.uri), .needle = case.needle });
    }
    try cases.append(allocator, .{ .uri = try std.fmt.allocPrint(allocator, "zigars://artifacts/{s}", .{artifact_sha}), .needle = artifact_text });

    // Every advertised template kind must be exercised by at least one case.
    var template_iter = server.resource_templates.iterator();
    var template_count: usize = 0;
    while (template_iter.next()) |entry| : (template_count += 1) {
        const template = entry.value_ptr.uriTemplate;
        const open = std.mem.indexOfScalar(u8, template, '{').?;
        const close = std.mem.indexOfScalarPos(u8, template, open, '}').?;
        const covered = for (cases.items[static_count..]) |case| {
            if (std.mem.startsWith(u8, case.uri, template[0..open]) and std.mem.endsWith(u8, case.uri, template[close + 1 ..])) break true;
        } else false;
        if (!covered) {
            std.debug.print("resource template {s} has no leak-test read\n", .{template});
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expectEqual(@as(usize, 4), template_count);

    var messages: std.ArrayList([]const u8) = .empty;
    defer {
        for (messages.items) |message| allocator.free(message);
        messages.deinit(allocator);
    }
    for (cases.items, 0..) |case, index| {
        try messages.append(allocator, try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"resources/read\",\"params\":{{\"uri\":\"{s}\"}}}}", .{ index + 1, case.uri }));
    }
    var prompt_iter = server.prompts.iterator();
    var prompt_count: usize = 0;
    while (prompt_iter.next()) |entry| : (prompt_count += 1) {
        try messages.append(allocator, try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"prompts/get\",\"params\":{{\"name\":\"{s}\",\"arguments\":{{}}}}}}", .{ 1000 + prompt_count, entry.key_ptr.* }));
    }
    try std.testing.expect(prompt_count > 0);

    var transport = CaptureTransport{ .messages = messages.items };
    defer transport.deinit(allocator);
    try server.runWithTransport(io, allocator, transport.transport());

    try std.testing.expectEqual(messages.items.len, transport.responses.items.len);
    for (cases.items, transport.responses.items[0..cases.items.len]) |case, response| {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, response, .{});
        defer parsed.deinit();
        const result = parsed.value.object.get("result") orelse {
            std.debug.print("resources/read {s} returned no result: {s}\n", .{ case.uri, response });
            return error.TestUnexpectedResult;
        };
        const content = result.object.get("contents").?.array.items[0].object;
        try std.testing.expectEqualStrings(case.uri, content.get("uri").?.string);
        const text = content.get("text").?.string;
        if (std.mem.indexOf(u8, text, "\"resource_error\"") != null) {
            std.debug.print("resources/read {s} returned a resource_error: {s}\n", .{ case.uri, text });
            return error.TestUnexpectedResult;
        }
        if (case.needle) |needle| {
            if (std.mem.indexOf(u8, text, needle) == null) {
                std.debug.print("resources/read {s} missing `{s}`: {s}\n", .{ case.uri, needle, text });
                return error.TestUnexpectedResult;
            }
        }
    }
    for (transport.responses.items[cases.items.len..]) |response| {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, response, .{});
        defer parsed.deinit();
        const messages_value = parsed.value.object.get("result").?.object.get("messages").?.array;
        try std.testing.expect(messages_value.items.len > 0);
    }
}

/// Tool-call handler fixture that returns a success payload.
fn successHandler(_: ?*anyopaque, _: *mcp_server.Server, _: std.Io, allocator: std.mem.Allocator, _: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    const value = makeOwnedNestedValue(allocator, "structured_success") catch return error.OutOfMemory;
    return json_result.structuredOwned(allocator, value);
}

/// Tool-call handler fixture that returns a structured error.
fn structuredErrorHandler(_: ?*anyopaque, _: *mcp_server.Server, _: std.Io, allocator: std.mem.Allocator, _: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    const value = makeOwnedNestedValue(allocator, "structured_error") catch return error.OutOfMemory;
    defer json_result.deinitOwnedValue(allocator, value);
    return json_result.structuredError(allocator, value);
}

/// Resource handler fixture that returns allocator-owned content.
fn ownedResourceHandler(_: ?*anyopaque, _: std.Io, allocator: std.mem.Allocator, uri: []const u8) mcp.resources.ResourceError!mcp.resources.ResourceContent {
    const text = allocator.dupe(u8, "owned resource text") catch return error.OutOfMemory;
    return .{
        .uri = uri,
        .mimeType = "text/plain",
        .text = text,
    };
}

/// Prompt handler fixture that returns allocator-owned prompt messages.
fn ownedPromptHandler(_: ?*anyopaque, _: std.Io, allocator: std.mem.Allocator, _: ?std.json.Value) mcp.prompts.PromptError![]const mcp.prompts.PromptMessage {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const messages = allocator.alloc(mcp.prompts.PromptMessage, 1) catch return error.OutOfMemory;
    var messages_owned = true;
    defer if (messages_owned) allocator.free(messages);
    const text = allocator.dupe(u8, "owned prompt text") catch return error.OutOfMemory;
    messages[0] = mcp.prompts.userMessage(text);
    messages_owned = false;
    return messages;
}

/// Parses one captured JSON-RPC response frame and asserts the tool-call result shape.
/// Checks is_error flag, structuredContent kind, correlation metadata, and numeric precision.
fn expectToolCallResponse(response: []const u8, is_error: bool, expected_kind: []const u8, expected_tool: []const u8) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, response, .{});
    defer parsed.deinit();

    const root = parsed.value.object;
    const result = root.get("result").?.object;
    const response_id = root.get("id").?.integer;
    try std.testing.expectEqual(is_error, result.get("isError").?.bool);

    const content = result.get("content").?.array;
    try std.testing.expectEqual(@as(usize, 1), content.items.len);
    try std.testing.expectEqualStrings("text", content.items[0].object.get("type").?.string);

    const structured = result.get("structuredContent").?.object;
    try std.testing.expectEqualStrings(expected_kind, structured.get("kind").?.string);
    try std.testing.expect(structured.get("dev.zigars/correlation") == null);
    try expectJsonNumber(structured.get("ratio").?, 1.25);
    const details = structured.get("details").?.array;
    try std.testing.expectEqualStrings("alpha", details.items[0].string);
    try expectJsonNumber(details.items[1], 99.5);

    const meta = result.get("_meta").?.object;
    const correlation = meta.get("dev.zigars/correlation").?.object;
    try std.testing.expectEqual(@as(i64, 1), correlation.get("schema_version").?.integer);
    try std.testing.expectEqualStrings("tools/call", correlation.get("mcp_method").?.string);
    try std.testing.expectEqualStrings(expected_tool, correlation.get("tool_name").?.string);
    try std.testing.expectEqualStrings("integer", correlation.get("mcp_request_id").?.object.get("type").?.string);
    var id_buffer: [32]u8 = undefined;
    const expected_id = try std.fmt.bufPrint(&id_buffer, "{d}", .{response_id});
    try std.testing.expectEqualStrings(expected_id, correlation.get("mcp_request_id").?.object.get("value").?.string);
    try std.testing.expectEqual(@as(usize, 32), correlation.get("trace_id").?.string.len);
    try std.testing.expectEqual(@as(usize, 16), correlation.get("span_id").?.string.len);
    try std.testing.expect(std.mem.startsWith(u8, correlation.get("tool_call_id").?.string, "zigars-tc-"));
}

/// Parses one captured JSON-RPC response frame and asserts the resource text content.
fn expectResourceReadResponse(response: []const u8, expected_text: []const u8) !void {
    // Keep resource response shaping centralized so capability contracts remain stable.
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, response, .{});
    defer parsed.deinit();

    const root = parsed.value.object;
    const result = root.get("result").?.object;
    const contents = result.get("contents").?.array;
    try std.testing.expectEqual(@as(usize, 1), contents.items.len);
    try std.testing.expectEqualStrings(expected_text, contents.items[0].object.get("text").?.string);
}

/// Parses one captured JSON-RPC response frame and asserts the prompt message text.
fn expectPromptGetResponse(response: []const u8, expected_text: []const u8) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, response, .{});
    defer parsed.deinit();

    const root = parsed.value.object;
    const result = root.get("result").?.object;
    const messages = result.get("messages").?.array;
    try std.testing.expectEqual(@as(usize, 1), messages.items.len);
    const content = messages.items[0].object.get("content").?.object;
    try std.testing.expectEqualStrings("text", content.get("type").?.string);
    try std.testing.expectEqualStrings(expected_text, content.get("text").?.string);
}

/// Asserts that value is approximately equal to expected regardless of JSON number encoding.
/// Accepts .integer, .float, and .number_string variants; tolerates floating-point rounding.
fn expectJsonNumber(value: std.json.Value, expected: f64) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const actual = switch (value) {
        .float => |float| float,
        .integer => |integer| @as(f64, @floatFromInt(integer)),
        .number_string => |number_string| std.fmt.parseFloat(f64, number_string) catch return error.TestUnexpectedResult,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectApproxEqAbs(expected, actual, 0.000001);
}

/// Builds a nested JSON value with allocator-owned strings, arrays, and objects.
/// Boolean flags guard each container so partial-failure paths free only what was
/// successfully allocated (defer-with-flag rollback pattern).
fn makeOwnedNestedValue(allocator: std.mem.Allocator, kind: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    var obj_owned = true;
    defer if (obj_owned) json_result.deinitOwnedValue(allocator, .{ .object = obj });

    try putOwnedString(allocator, &obj, "kind", kind);
    try putOwnedNumberString(allocator, &obj, "ratio", "1.25");

    var details = std.json.Array.init(allocator);
    var details_owned = true;
    defer if (details_owned) json_result.deinitOwnedValue(allocator, .{ .array = details });
    try appendOwnedString(allocator, &details, "alpha");
    try appendOwnedNumberString(allocator, &details, "99.5");
    try putOwnedValue(allocator, &obj, "details", .{ .array = details });
    details_owned = false;

    var nested = std.json.ObjectMap.empty;
    var nested_owned = true;
    defer if (nested_owned) json_result.deinitOwnedValue(allocator, .{ .object = nested });
    try putOwnedString(allocator, &nested, "message", "owned nested string");
    try putOwnedValue(allocator, &obj, "nested", .{ .object = nested });
    nested_owned = false;

    obj_owned = false;
    return .{ .object = obj };
}

/// Inserts an owned JSON value into an object.
fn putOwnedValue(allocator: std.mem.Allocator, obj: *std.json.ObjectMap, key: []const u8, value: std.json.Value) !void {
    const owned_key = try allocator.dupe(u8, key);
    var key_owned = true;
    defer if (key_owned) allocator.free(owned_key);
    try obj.put(allocator, owned_key, value);
    key_owned = false;
}

/// Inserts an allocator-owned string into a JSON object.
fn putOwnedString(allocator: std.mem.Allocator, obj: *std.json.ObjectMap, key: []const u8, value: []const u8) !void {
    const owned_value = try allocator.dupe(u8, value);
    var value_owned = true;
    defer if (value_owned) allocator.free(owned_value);
    try putOwnedValue(allocator, obj, key, .{ .string = owned_value });
    value_owned = false;
}

/// Inserts a number encoded as an owned JSON string.
fn putOwnedNumberString(allocator: std.mem.Allocator, obj: *std.json.ObjectMap, key: []const u8, value: []const u8) !void {
    const owned_value = try allocator.dupe(u8, value);
    var value_owned = true;
    defer if (value_owned) allocator.free(owned_value);
    try putOwnedValue(allocator, obj, key, .{ .number_string = owned_value });
    value_owned = false;
}

/// Appends an allocator-owned string to a JSON array.
fn appendOwnedString(allocator: std.mem.Allocator, array: *std.json.Array, value: []const u8) !void {
    const owned_value = try allocator.dupe(u8, value);
    var value_owned = true;
    defer if (value_owned) allocator.free(owned_value);
    try array.append(.{ .string = owned_value });
    value_owned = false;
}

/// Appends a number encoded as an owned JSON string.
fn appendOwnedNumberString(allocator: std.mem.Allocator, array: *std.json.Array, value: []const u8) !void {
    const owned_value = try allocator.dupe(u8, value);
    var value_owned = true;
    defer if (value_owned) allocator.free(owned_value);
    try array.append(.{ .number_string = owned_value });
    value_owned = false;
}
