//! Pins the profile-independent meta-tools. zigars_tool_search reaches every
//! manifest tool with tools/list-shaped metadata plus profile facts, and
//! zigars_tool_call dispatches exactly the read-only-hint tools (validating
//! their arguments first) while refusing every other tool with a structured
//! error naming the profile that registers it.
//!
//! The call tests use a stub resolver that echoes the dispatched tool id
//! instead of the real handlers: resolving the production handlers here would
//! instantiate them a second time for a test runtime type (see the note in
//! adapter_tests.zig). The live smoke fixtures run the real dispatch.
const std = @import("std");
const mcp = @import("mcp");

const manifest = @import("../../manifest/mod.zig");
const meta_tools = @import("../../adapters/mcp/meta_tools.zig");
const registry = @import("../../adapters/mcp/registry.zig");
const mcp_result = @import("../../adapters/mcp/result.zig");

/// Fake runtime exposing the registered profile the way the bootstrap runtime does.
const Runtime = struct {
    config: struct { profile: manifest.ToolProfile },
    dispatched: ?[]const u8 = null,
};

/// Resolver whose handlers record the dispatched tool and echo its arguments.
const EchoResolver = struct {
    pub fn resolve(comptime id: manifest.ToolId) registry.ToolHandler(*Runtime) {
        return struct {
            fn call(runtime: *Runtime, allocator: std.mem.Allocator, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
                runtime.dispatched = @tagName(id);
                var obj: std.json.ObjectMap = .empty;
                defer obj.deinit(allocator);
                obj.put(allocator, "kind", .{ .string = @tagName(id) }) catch return error.OutOfMemory;
                obj.put(allocator, "arguments", args orelse .null) catch return error.OutOfMemory;
                return mcp_result.structured(allocator, .{ .object = obj });
            }
        }.call;
    }
};

const call_tool = meta_tools.callHandler(*Runtime, EchoResolver);
const search_tool = meta_tools.searchHandler(*Runtime);

/// Parses a JSON literal into an arena-owned value.
fn jsonArgs(arena: std.mem.Allocator, text: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
}

/// Returns the structuredContent object of a result.
fn structuredObject(result: mcp.tools.ToolResult) std.json.ObjectMap {
    return result.structuredContent.?.object;
}

/// Finds a search hit by tool name.
fn findHit(tools: std.json.Array, name: []const u8) ?std.json.ObjectMap {
    for (tools.items) |item| {
        if (std.mem.eql(u8, item.object.get("name").?.string, name)) return item.object;
    }
    return null;
}

test "active profile comes from the runtime config" {
    var core = Runtime{ .config = .{ .profile = .core } };
    var full = Runtime{ .config = .{ .profile = .full } };
    try std.testing.expectEqual(manifest.ToolProfile.core, meta_tools.activeProfile(&core));
    try std.testing.expectEqual(manifest.ToolProfile.full, meta_tools.activeProfile(&full));
    const Bare = struct { unused: u8 = 0 };
    var bare = Bare{};
    try std.testing.expectEqual(manifest.profiles.default_profile, meta_tools.activeProfile(&bare));
}

test "search finds tools the active profile does not register" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runtime = Runtime{ .config = .{ .profile = .core } };
    const result = try search_tool(&runtime, std.testing.allocator, try jsonArgs(arena.allocator(), "{\"query\":\"flamegraph\"}"));
    defer mcp_result.deinitToolResult(std.testing.allocator, result);
    try std.testing.expect(!result.is_error);
    const obj = structuredObject(result);
    try std.testing.expectEqualStrings("zigars_tool_search", obj.get("kind").?.string);
    try std.testing.expectEqualStrings("core", obj.get("active_profile").?.string);
    try std.testing.expectEqual(@as(i64, @intCast(manifest.entries.len)), obj.get("catalog_tool_count").?.integer);

    const hit = findHit(obj.get("tools").?.array, "zig_flamegraph").?;
    // The same human-readable title tools/list advertises, not the id.
    try std.testing.expectEqualStrings(manifest.entryFor(.zig_flamegraph).meta.title, hit.get("title").?.string);
    try std.testing.expect(!std.mem.eql(u8, "zig_flamegraph", hit.get("title").?.string));
    try std.testing.expectEqualStrings("profiling", hit.get("group").?.string);
    try std.testing.expectEqualStrings("full", hit.get("profile").?.string);
    try std.testing.expect(!hit.get("registered").?.bool);
    try std.testing.expect(!hit.get("callable_via_tool_call").?.bool);
    try std.testing.expect(hit.get("description").?.string.len > 0);
    // tools/list shape: inputSchema with type/properties, annotations with all four hints.
    const input_schema = hit.get("inputSchema").?.object;
    try std.testing.expectEqualStrings("object", input_schema.get("type").?.string);
    try std.testing.expect(input_schema.get("properties").?.object.count() > 0);
    const annotations = hit.get("annotations").?.object;
    try std.testing.expect(!annotations.get("readOnlyHint").?.bool);
    try std.testing.expect(annotations.get("destructiveHint").?.bool);
    try std.testing.expect(!annotations.get("openWorldHint").?.bool);
    try std.testing.expect(annotations.get("idempotentHint") != null);
}

test "search reports registration and meta-call eligibility per profile" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runtime = Runtime{ .config = .{ .profile = .standard } };
    const result = try search_tool(&runtime, std.testing.allocator, try jsonArgs(arena.allocator(), "{\"query\":\"zig_import_cycles\",\"limit\":1}"));
    defer mcp_result.deinitToolResult(std.testing.allocator, result);
    const obj = structuredObject(result);
    const tools = obj.get("tools").?.array;
    try std.testing.expectEqual(@as(usize, 1), tools.items.len);
    // The exact-name query ranks the named tool first.
    const hit = tools.items[0].object;
    try std.testing.expectEqualStrings("zig_import_cycles", hit.get("name").?.string);
    try std.testing.expect(hit.get("registered").?.bool);
    try std.testing.expectEqualStrings("standard", hit.get("profile").?.string);
    try std.testing.expect(hit.get("callable_via_tool_call").?.bool);
    try std.testing.expect(hit.get("annotations").?.object.get("readOnlyHint").?.bool);
}

test "search filters by group, limits, and lists in manifest order without a query" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runtime = Runtime{ .config = .{ .profile = .core } };
    const result = try search_tool(&runtime, std.testing.allocator, try jsonArgs(arena.allocator(), "{\"group\":\"profiling\",\"limit\":2}"));
    defer mcp_result.deinitToolResult(std.testing.allocator, result);
    const obj = structuredObject(result);
    try std.testing.expectEqualStrings("profiling", obj.get("group").?.string);
    try std.testing.expectEqual(@as(i64, 2), obj.get("returned").?.integer);
    try std.testing.expect(obj.get("total_matches").?.integer > 2);
    try std.testing.expect(obj.get("truncated").?.bool);
    const tools = obj.get("tools").?.array;
    var previous: ?usize = null;
    for (tools.items) |item| {
        try std.testing.expectEqualStrings("profiling", item.object.get("group").?.string);
        const id = std.meta.stringToEnum(manifest.ToolId, item.object.get("name").?.string).?;
        const index: usize = @backingInt(id);
        if (previous) |prior| try std.testing.expect(prior < index);
        previous = index;
    }
}

test "search defaults the limit and rejects an unknown group" {
    var runtime = Runtime{ .config = .{ .profile = .core } };
    const all = try search_tool(&runtime, std.testing.allocator, null);
    defer mcp_result.deinitToolResult(std.testing.allocator, all);
    const obj = structuredObject(all);
    try std.testing.expectEqual(@as(i64, @intCast(manifest.entries.len)), obj.get("total_matches").?.integer);
    try std.testing.expectEqual(@as(i64, 10), obj.get("returned").?.integer);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bad = try search_tool(&runtime, std.testing.allocator, try jsonArgs(arena.allocator(), "{\"group\":\"bogus\"}"));
    defer mcp_result.deinitToolResult(std.testing.allocator, bad);
    try std.testing.expect(bad.is_error);
    try std.testing.expectEqualStrings("invalid_argument", structuredObject(bad).get("code").?.string);
}

test "tool call dispatches a read-only tool outside the active profile" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runtime = Runtime{ .config = .{ .profile = .core } };
    try std.testing.expect(!manifest.idInProfile(.zig_import_cycles, .core));
    const result = try call_tool(&runtime, std.testing.allocator, try jsonArgs(arena.allocator(), "{\"name\":\"zig_import_cycles\",\"arguments\":{\"limit\":5}}"));
    defer mcp_result.deinitToolResult(std.testing.allocator, result);
    try std.testing.expect(!result.is_error);
    try std.testing.expectEqualStrings("zig_import_cycles", runtime.dispatched.?);
    const obj = structuredObject(result);
    try std.testing.expectEqualStrings("zig_import_cycles", obj.get("kind").?.string);
    try std.testing.expectEqual(@as(i64, 5), obj.get("arguments").?.object.get("limit").?.integer);
}

test "tool call passes absent arguments as null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runtime = Runtime{ .config = .{ .profile = .core } };
    const result = try call_tool(&runtime, std.testing.allocator, try jsonArgs(arena.allocator(), "{\"name\":\"zig_builtin_list\"}"));
    defer mcp_result.deinitToolResult(std.testing.allocator, result);
    try std.testing.expect(!result.is_error);
    try std.testing.expect(structuredObject(result).get("arguments").? == .null);
}

test "tool call hands array arguments to the handler in their legacy string form" {
    // The registry wrapper rewrites array fields that declare a list encoding
    // into the string their handlers read; the meta-call must hand the
    // dispatched handler the same shape, or the handler sees no files at all.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var runtime = Runtime{ .config = .{ .profile = .core } };
    try std.testing.expect(manifest.callableViaToolCall(.zigars_patch_guard));
    const guard = try call_tool(&runtime, scratch, try jsonArgs(scratch, "{\"name\":\"zigars_patch_guard\",\"arguments\":{\"files\":[\"../../etc/passwd\",\"zig-out/bin/x\"],\"patch\":\"\"}}"));
    try std.testing.expect(!guard.is_error);
    try std.testing.expectEqualStrings("zigars_patch_guard", runtime.dispatched.?);
    const guard_args = structuredObject(guard).get("arguments").?.object;
    try std.testing.expectEqualStrings("../../etc/passwd\nzig-out/bin/x", guard_args.get("files").?.string);
    // Fields without a list encoding pass through untouched.
    try std.testing.expectEqualStrings("", guard_args.get("patch").?.string);

    // A json_text list field reaches the handler as JSON text.
    runtime.dispatched = null;
    try std.testing.expect(manifest.callableViaToolCall(.zigars_patch_session_preview));
    const preview = try call_tool(&runtime, scratch, try jsonArgs(scratch, "{\"name\":\"zigars_patch_session_preview\",\"arguments\":{\"edits\":[{\"file\":\"src/main.zig\",\"content\":\"x\"}]}}"));
    try std.testing.expect(!preview.is_error);
    try std.testing.expectEqualStrings("zigars_patch_session_preview", runtime.dispatched.?);
    const edits_text = structuredObject(preview).get("arguments").?.object.get("edits").?.string;
    const edits = try jsonArgs(scratch, edits_text);
    try std.testing.expectEqualStrings("src/main.zig", edits.array.items[0].object.get("file").?.string);

    // The legacy string form is still accepted and passed through as sent.
    runtime.dispatched = null;
    const legacy = try call_tool(&runtime, scratch, try jsonArgs(scratch, "{\"name\":\"zigars_patch_guard\",\"arguments\":{\"files\":\"src/main.zig\"}}"));
    try std.testing.expect(!legacy.is_error);
    try std.testing.expectEqualStrings("src/main.zig", structuredObject(legacy).get("arguments").?.object.get("files").?.string);

    // An array element of the wrong type is rejected before dispatch, with
    // the dispatched tool named in the envelope.
    runtime.dispatched = null;
    const bad = try call_tool(&runtime, scratch, try jsonArgs(scratch, "{\"name\":\"zigars_patch_guard\",\"arguments\":{\"files\":[1]}}"));
    try std.testing.expect(bad.is_error);
    try std.testing.expect(runtime.dispatched == null);
    try std.testing.expectEqualStrings("zigars_patch_guard", structuredObject(bad).get("tool").?.string);
}

test "tool call validates the dispatched tool's arguments before running it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runtime = Runtime{ .config = .{ .profile = .core } };
    const unknown = try call_tool(&runtime, std.testing.allocator, try jsonArgs(arena.allocator(), "{\"name\":\"zig_builtin_doc\",\"arguments\":{\"bogus\":1}}"));
    defer mcp_result.deinitToolResult(std.testing.allocator, unknown);
    try std.testing.expect(unknown.is_error);
    try std.testing.expect(runtime.dispatched == null);
    try std.testing.expectEqualStrings("unknown_argument", structuredObject(unknown).get("code").?.string);
    try std.testing.expectEqualStrings("zig_builtin_doc", structuredObject(unknown).get("tool").?.string);

    const missing = try call_tool(&runtime, std.testing.allocator, try jsonArgs(arena.allocator(), "{\"name\":\"zig_builtin_doc\"}"));
    defer mcp_result.deinitToolResult(std.testing.allocator, missing);
    try std.testing.expect(missing.is_error);
    try std.testing.expect(runtime.dispatched == null);
    try std.testing.expectEqualStrings("missing_required_argument", structuredObject(missing).get("code").?.string);
}

test "tool call answers a retired tool id with its replacement call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runtime = Runtime{ .config = .{ .profile = .core } };
    const result = try call_tool(&runtime, std.testing.allocator, try jsonArgs(arena.allocator(), "{\"name\":\"zig_import_graph\",\"arguments\":{\"limit\":5}}"));
    defer mcp_result.deinitToolResult(std.testing.allocator, result);
    try std.testing.expect(result.is_error);
    try std.testing.expect(runtime.dispatched == null);
    const obj = structuredObject(result);
    try std.testing.expectEqualStrings("retired_tool", obj.get("code").?.string);
    try std.testing.expectEqualStrings("zigars_tool_call", obj.get("tool").?.string);
    try std.testing.expectEqualStrings("zig_import_graph", obj.get("retired_tool").?.string);
    try std.testing.expectEqualStrings("zig_imports", obj.get("replacement").?.string);
    try std.testing.expectEqualStrings("graph", obj.get("replacement_arguments").?.object.get("mode").?.string);
    try std.testing.expect(std.mem.indexOf(u8, obj.get("resolution").?.string, "zig_imports") != null);

    // A removed tool has no replacement.
    const removed = try call_tool(&runtime, std.testing.allocator, try jsonArgs(arena.allocator(), "{\"name\":\"zig_pkg_search\"}"));
    defer mcp_result.deinitToolResult(std.testing.allocator, removed);
    try std.testing.expectEqualStrings("retired_tool", structuredObject(removed).get("code").?.string);
    try std.testing.expect(structuredObject(removed).get("replacement").? == .null);
}

test "tool call refuses an unregistered mutating tool and names its profile" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runtime = Runtime{ .config = .{ .profile = .core } };
    const result = try call_tool(&runtime, std.testing.allocator, try jsonArgs(arena.allocator(), "{\"name\":\"zig_flamegraph\",\"arguments\":{}}"));
    defer mcp_result.deinitToolResult(std.testing.allocator, result);
    try std.testing.expect(result.is_error);
    try std.testing.expect(runtime.dispatched == null);
    const obj = structuredObject(result);
    try std.testing.expectEqualStrings("tool_requires_profile", obj.get("code").?.string);
    try std.testing.expectEqualStrings("permission", obj.get("category").?.string);
    try std.testing.expectEqualStrings("zigars_tool_call", obj.get("tool").?.string);
    try std.testing.expectEqualStrings("zig_flamegraph", obj.get("requested_tool").?.string);
    try std.testing.expectEqualStrings("full", obj.get("required_profile").?.string);
    try std.testing.expectEqualStrings("core", obj.get("active_profile").?.string);
    try std.testing.expectEqualStrings("--profile full", obj.get("restart_argument").?.string);
    try std.testing.expect(!obj.get("registered").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, obj.get("resolution").?.string, "--profile full") != null);
    var saw_backend = false;
    for (obj.get("blocking_capabilities").?.array.items) |item| {
        if (std.mem.eql(u8, item.string, "executes_backend")) saw_backend = true;
    }
    try std.testing.expect(saw_backend);
}

test "tool call names the standard profile for a backend-backed analysis tool" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runtime = Runtime{ .config = .{ .profile = .core } };
    const result = try call_tool(&runtime, std.testing.allocator, try jsonArgs(arena.allocator(), "{\"name\":\"zig_imports\",\"arguments\":{\"file\":\"src/main.zig\"}}"));
    defer mcp_result.deinitToolResult(std.testing.allocator, result);
    try std.testing.expect(result.is_error);
    const obj = structuredObject(result);
    try std.testing.expectEqualStrings("tool_requires_profile", obj.get("code").?.string);
    try std.testing.expectEqualStrings("standard", obj.get("required_profile").?.string);
}

test "tool call sends registered mutating tools back to a direct call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runtime = Runtime{ .config = .{ .profile = .core } };
    const result = try call_tool(&runtime, std.testing.allocator, try jsonArgs(arena.allocator(), "{\"name\":\"zig_build\"}"));
    defer mcp_result.deinitToolResult(std.testing.allocator, result);
    try std.testing.expect(result.is_error);
    try std.testing.expect(runtime.dispatched == null);
    const obj = structuredObject(result);
    try std.testing.expectEqualStrings("tool_requires_direct_call", obj.get("code").?.string);
    try std.testing.expect(obj.get("registered").?.bool);
    try std.testing.expectEqualStrings("core", obj.get("required_profile").?.string);
}

test "tool call rejects unknown names and itself" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runtime = Runtime{ .config = .{ .profile = .full } };
    const unknown = try call_tool(&runtime, std.testing.allocator, try jsonArgs(arena.allocator(), "{\"name\":\"zig_no_such_tool\"}"));
    defer mcp_result.deinitToolResult(std.testing.allocator, unknown);
    try std.testing.expect(unknown.is_error);
    try std.testing.expectEqualStrings("unknown_tool", structuredObject(unknown).get("code").?.string);

    const recursive = try call_tool(&runtime, std.testing.allocator, try jsonArgs(arena.allocator(), "{\"name\":\"zigars_tool_call\",\"arguments\":{\"name\":\"zig_builtin_list\"}}"));
    defer mcp_result.deinitToolResult(std.testing.allocator, recursive);
    try std.testing.expect(recursive.is_error);
    try std.testing.expect(runtime.dispatched == null);
    try std.testing.expectEqualStrings("recursive_tool_call", structuredObject(recursive).get("code").?.string);

    const missing = try call_tool(&runtime, std.testing.allocator, null);
    defer mcp_result.deinitToolResult(std.testing.allocator, missing);
    try std.testing.expect(missing.is_error);
    try std.testing.expectEqualStrings("missing_required_argument", structuredObject(missing).get("code").?.string);
}

test "every refused tool is one the meta-call must not run" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var runtime = Runtime{ .config = .{ .profile = .core } };
    for (manifest.entries) |entry| {
        runtime.dispatched = null;
        var args: std.json.ObjectMap = .empty;
        try args.put(arena.allocator(), "name", .{ .string = entry.name });
        const result = try call_tool(&runtime, std.testing.allocator, .{ .object = args });
        defer mcp_result.deinitToolResult(std.testing.allocator, result);
        const code = structuredObject(result).get("code");
        const refused = result.is_error and code != null and
            (std.mem.eql(u8, code.?.string, "tool_requires_profile") or
                std.mem.eql(u8, code.?.string, "tool_requires_direct_call") or
                std.mem.eql(u8, code.?.string, "recursive_tool_call"));
        try std.testing.expectEqual(!manifest.callableViaToolCall(entry.id), refused);
        if (refused) try std.testing.expect(runtime.dispatched == null);
    }
}
