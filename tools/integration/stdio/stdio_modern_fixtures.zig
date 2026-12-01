//! Stdio smoke fixtures for the MCP 2026-07-28 (modern) era. A separate
//! server process is driven only with requests that carry the per-request
//! `_meta` envelope and never sees `initialize`: `server/discover`, a cached
//! `tools/list`, a pure and a command-backed (worker) `tools/call`, a
//! `resources/read`, the removed `ping`, an unsupported version, and a legacy
//! request that still meets the handshake gate. The process then exits on
//! stdin EOF, the stateless shutdown, and its stderr is scanned for leaks.

const std = @import("std");
const zigars = @import("zigars");
const smoke = @import("../smoke_support.zig");

const Io = std.Io;
const JsonValue = std.json.Value;
const valueAt = smoke.valueAt;

/// The per-request `_meta` envelope of every modern fixture request.
const modern_meta =
    \\"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{},"io.modelcontextprotocol/clientInfo":{"name":"zigars-stdio-modern","version":"0"}}
;

/// Spawns zigars (default profile) against `workspace`, runs the modern-era
/// assertions, closes stdin, and expects a clean exit with no leak reports.
/// `Client` is the stdio fixture client type.
pub fn runModernEra(comptime Client: type, allocator: std.mem.Allocator, io: Io, binary: []const u8, zig_path: []const u8, workspace: []const u8) !void {
    var stderr_capture = try smoke.StderrCapture.create(allocator, io, "stdio-modern-era");
    defer stderr_capture.deinit(allocator, io);
    var child = try std.process.spawn(io, .{
        .argv = &.{ binary, "--workspace", workspace, "--transport", "stdio", "--zig-path", zig_path, "--zls-path", "/definitely/missing/zls", "--timeout-ms", "10000" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = stderr_capture.stdio(),
    });
    stderr_capture.releaseParentHandle(io);
    var child_done = false;
    defer if (!child_done) child.kill(io);
    errdefer stderr_capture.echo(allocator, io, "stdio-modern-era");

    var client = Client{ .allocator = allocator, .io = io, .child = &child, .next_id = 1, .tool_calls = 0 };
    try expectModernEra(&client);
    // Modern clients end the session by closing stdin; no shutdown request.
    if (child.stdin) |stdin| stdin.close(io);
    child.stdin = null;
    const term = try child.wait(io);
    child_done = true;
    switch (term) {
        .exited => |code| if (code != 0) return error.AssertionFailed,
        else => return error.AssertionFailed,
    }
    try stderr_capture.expectNoLeaks(allocator, io, "stdio-modern-era");
}

/// Sends one modern request and returns its whole response frame.
fn modern(client: anytype, method: []const u8, extra_params: []const u8) ![]u8 {
    const params = try std.fmt.allocPrint(client.allocator, "{{{s}{s}}}", .{ modern_meta, extra_params });
    defer client.allocator.free(params);
    return client.requestFrame(method, params);
}

fn parse(client: anytype, frame: []const u8) !std.json.Parsed(JsonValue) {
    return std.json.parseFromSlice(JsonValue, client.allocator, frame, .{});
}

fn expectPath(client: anytype, root: JsonValue, path: []const u8, expected: JsonValue) !void {
    const value = valueAt(root, path) orelse {
        try smoke.stderrPrint(client.io, "stdio-modern-era: missing {s}\n", .{path});
        return error.AssertionFailed;
    };
    try smoke.expectJsonEq(client.io, value, expected, path);
}

/// `result._meta[key]`. `valueAt` splits paths on dots, and reserved
/// `_meta` keys contain dots, so these are looked up directly.
fn resultMeta(root: JsonValue, key: []const u8) ?JsonValue {
    const meta = valueAt(root, "result._meta") orelse return null;
    if (meta != .object) return null;
    return meta.object.get(key);
}

/// Asserts the modern result stamp: `resultType` and `_meta` serverInfo.
fn expectStamped(client: anytype, root: JsonValue) !void {
    try expectPath(client, root, "result.resultType", .{ .string = "complete" });
    const info = resultMeta(root, "io.modelcontextprotocol/serverInfo") orelse return error.AssertionFailed;
    try expectPath(client, info, "name", .{ .string = "zigars" });
}

fn expectAbsent(root: JsonValue, path: []const u8) !void {
    if (valueAt(root, path) != null) return error.AssertionFailed;
}

/// Modern-era assertions over a fresh, never-initialized server.
fn expectModernEra(client: anytype) !void {
    {
        const frame = try modern(client, "server/discover", "");
        defer client.allocator.free(frame);
        const parsed = try parse(client, frame);
        defer parsed.deinit();
        const root = parsed.value;
        try expectStamped(client, root);
        try expectPath(client, root, "result.supportedVersions.0", .{ .string = "2026-07-28" });
        try expectPath(client, root, "result.supportedVersions.1", .{ .string = "2025-11-25" });
        try expectPath(client, root, "result.ttlMs", .{ .integer = 3_600_000 });
        try expectPath(client, root, "result.cacheScope", .{ .string = "public" });
        try expectPath(client, root, "result.capabilities.tools.listChanged", .{ .bool = false });
        try expectPath(client, root, "result.capabilities.resources.subscribe", .{ .bool = false });
        try expectAbsent(root, "result.capabilities.logging");
        try expectAbsent(root, "result.capabilities.tasks");
        if (valueAt(root, "result.capabilities.extensions") == null) return error.AssertionFailed;
        const trust = resultMeta(root, "dev.zigars/trustManifest") orelse return error.AssertionFailed;
        try expectPath(client, trust, "uri", .{ .string = "zigars://trust/manifest" });
        const instructions = valueAt(root, "result.instructions") orelse return error.AssertionFailed;
        if (std.mem.indexOf(u8, instructions.string, "core tool profile") == null) return error.AssertionFailed;
    }
    {
        const frame = try modern(client, "tools/list", "");
        defer client.allocator.free(frame);
        const parsed = try parse(client, frame);
        defer parsed.deinit();
        const root = parsed.value;
        try expectStamped(client, root);
        try expectPath(client, root, "result.ttlMs", .{ .integer = 3_600_000 });
        try expectPath(client, root, "result.cacheScope", .{ .string = "public" });
        const tools = (valueAt(root, "result.tools") orelse return error.AssertionFailed).array.items;
        if (tools.len != coreToolCount()) return error.AssertionFailed;
        for (tools) |tool| if (tool.object.get("execution") != null) return error.AssertionFailed;
    }
    {
        const frame = try modern(client, "tools/call", ",\"name\":\"zigars_tool_search\",\"arguments\":{\"query\":\"zig_build\",\"limit\":1}");
        defer client.allocator.free(frame);
        client.tool_calls += 1;
        const parsed = try parse(client, frame);
        defer parsed.deinit();
        const root = parsed.value;
        try expectStamped(client, root);
        try expectPath(client, root, "result.structuredContent.kind", .{ .string = "zigars_tool_search" });
        if (resultMeta(root, "dev.zigars/correlation") == null) return error.AssertionFailed;
    }
    {
        // Command-backed and cancellable: runs on the dispatcher's worker
        // although no handshake ever happened.
        const frame = try modern(client, "tools/call", ",\"name\":\"zig_check\",\"arguments\":{\"file\":\"src/main.zig\"}");
        defer client.allocator.free(frame);
        client.tool_calls += 1;
        const parsed = try parse(client, frame);
        defer parsed.deinit();
        try expectStamped(client, parsed.value);
        if (valueAt(parsed.value, "result.content.0.text") == null) return error.AssertionFailed;
    }
    {
        const frame = try modern(client, "resources/read", ",\"uri\":\"zigars://jobs\"");
        defer client.allocator.free(frame);
        const parsed = try parse(client, frame);
        defer parsed.deinit();
        try expectStamped(client, parsed.value);
        try expectPath(client, parsed.value, "result.ttlMs", .{ .integer = 0 });
        try expectPath(client, parsed.value, "result.cacheScope", .{ .string = "private" });
    }
    {
        // ping was removed in 2026-07-28.
        const frame = try modern(client, "ping", "");
        defer client.allocator.free(frame);
        const parsed = try parse(client, frame);
        defer parsed.deinit();
        try expectPath(client, parsed.value, "error.code", .{ .integer = -32601 });
    }
    {
        const frame = try client.requestFrame("tools/list", "{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"1900-01-01\",\"io.modelcontextprotocol/clientCapabilities\":{}}}");
        defer client.allocator.free(frame);
        const parsed = try parse(client, frame);
        defer parsed.deinit();
        try expectPath(client, parsed.value, "error.code", .{ .integer = -32022 });
        try expectPath(client, parsed.value, "error.data.supported.0", .{ .string = "2026-07-28" });
        try expectPath(client, parsed.value, "error.data.requested", .{ .string = "1900-01-01" });
    }
    {
        // A legacy request on the same process still needs the handshake.
        const frame = try client.requestFrame("tools/list", null);
        defer client.allocator.free(frame);
        const parsed = try parse(client, frame);
        defer parsed.deinit();
        try expectPath(client, parsed.value, "error.code", .{ .integer = -32002 });
    }
}

/// Number of manifest tools the core profile registers.
fn coreToolCount() usize {
    var count: usize = 0;
    for (zigars.manifest.entries) |entry| {
        if (zigars.manifest.idInProfile(entry.id, .core)) count += 1;
    }
    return count;
}
