//! Stdio smoke fixtures for the MCP 2026-07-28 (modern) era. A separate
//! server process is driven only with requests that carry the per-request
//! `_meta` envelope and never sees `initialize`: `server/discover`, a cached
//! `tools/list`, a `subscriptions/listen` stream that receives a tagged
//! resource update after a command-backed (worker) `tools/call` and is then
//! cancelled, a pure `tools/call`, a `resources/read`, the removed `ping`, an
//! unsupported version, and a legacy request that still meets the handshake
//! gate. A `zigars_patch_session_apply` that needs confirmation returns an
//! `input_required` result (multi round-trip request) and writes only on the
//! retry that answers it, with the request's W3C trace in its correlation.
//! The process then exits on stdin EOF, the stateless shutdown, after
//! answering the stream still open with its graceful-closure result, and its
//! stderr is scanned for leaks.

const std = @import("std");
const zigars = @import("zigars");
const cli_io = @import("../../common/cli_io.zig");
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
    try expectApplyConfirmation(&client, workspace);
    // Left open: the shutdown below must close it gracefully.
    try openListen(&client, "900", "{}", &.{});
    // Modern clients end the session by closing stdin; no shutdown request.
    if (child.stdin) |stdin| stdin.close(io);
    child.stdin = null;
    try expectGracefulClosure(&client, 900);
    const term = try child.wait(io);
    child_done = true;
    switch (term) {
        .exited => |code| if (code != 0) return error.AssertionFailed,
        else => return error.AssertionFailed,
    }
    try stderr_capture.expectNoLeaks(allocator, io, "stdio-modern-era");
}

/// The `_meta` envelope of a modern client that declares form elicitation
/// and sends W3C trace context.
const confirming_meta =
    \\"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{"elicitation":{}},"io.modelcontextprotocol/clientInfo":{"name":"zigars-stdio-modern","version":"0"},"traceparent":"00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01"}
;

/// Sends one modern request and returns its whole response frame.
fn modern(client: anytype, method: []const u8, extra_params: []const u8) ![]u8 {
    return modernWith(client, modern_meta, method, extra_params);
}

/// Sends one modern request with the `_meta` envelope `meta`.
fn modernWith(client: anytype, meta: []const u8, method: []const u8, extra_params: []const u8) ![]u8 {
    const params = try std.fmt.allocPrint(client.allocator, "{{{s}{s}}}", .{ meta, extra_params });
    defer client.allocator.free(params);
    return client.requestFrame(method, params);
}

/// A patch apply that needs confirmation: the first call returns the
/// `confirm_apply` input request and writes nothing, a tampered
/// `requestState` is invalid params, and the retry with an accepting answer
/// and the echoed state writes the file.
fn expectApplyConfirmation(client: anytype, workspace: []const u8) !void {
    const allocator = client.allocator;
    const rel = "src/mrtr_fixture.zig";
    const edits =
        \\[{"file":"src/mrtr_fixture.zig","content":"pub const confirmed = true;\n"}]
    ;
    const preview_frame = try modernWith(client, confirming_meta, "tools/call", ",\"name\":\"zigars_patch_session_preview\",\"arguments\":{\"edits\":" ++ edits ++ "}");
    defer allocator.free(preview_frame);
    client.tool_calls += 1;
    const preview = try parse(client, preview_frame);
    defer preview.deinit();
    try expectPath(client, preview.value, "result.structuredContent.requires_apply", .{ .bool = true });
    const session_id = (valueAt(preview.value, "result.structuredContent.session_id") orelse return error.AssertionFailed).string;
    const expected = try cli_io.jsonStringifyAlloc(allocator, valueAt(preview.value, "result.structuredContent.expected_preimages") orelse return error.AssertionFailed, .{ .whitespace = .minified });
    defer allocator.free(expected);

    var args_obj: std.json.ObjectMap = .empty;
    defer args_obj.deinit(allocator);
    try args_obj.put(allocator, "session_id", .{ .string = session_id });
    try args_obj.put(allocator, "edits", .{ .string = edits });
    try args_obj.put(allocator, "expected_preimages", .{ .string = expected });
    try args_obj.put(allocator, "apply", .{ .bool = true });
    const args = try cli_io.jsonStringifyAlloc(allocator, .{ .object = args_obj }, .{ .whitespace = .minified });
    defer allocator.free(args);
    const call_params = try std.fmt.allocPrint(allocator, ",\"name\":\"zigars_patch_session_apply\",\"arguments\":{s}", .{args});
    defer allocator.free(call_params);

    const asked_frame = try modernWith(client, confirming_meta, "tools/call", call_params);
    defer allocator.free(asked_frame);
    client.tool_calls += 1;
    const asked = try parse(client, asked_frame);
    defer asked.deinit();
    try expectPath(client, asked.value, "result.resultType", .{ .string = "input_required" });
    try expectPath(client, asked.value, "result.inputRequests.confirm_apply.method", .{ .string = "elicitation/create" });
    try expectPath(client, asked.value, "result.inputRequests.confirm_apply.params.mode", .{ .string = "form" });
    try expectAbsent(asked.value, "result.content");
    const state = (valueAt(asked.value, "result.requestState") orelse return error.AssertionFailed).string;
    if (fileExists(client, workspace, rel)) return error.AssertionFailed;

    const answer = "{\"confirm_apply\":{\"action\":\"accept\",\"content\":{\"confirm\":true}}}";
    {
        const tampered = try allocator.dupe(u8, state);
        defer allocator.free(tampered);
        tampered[4] = if (tampered[4] == 'A') 'B' else 'A';
        const retry_params = try std.fmt.allocPrint(allocator, "{s},\"inputResponses\":{s},\"requestState\":\"{s}\"", .{ call_params, answer, tampered });
        defer allocator.free(retry_params);
        const frame = try modernWith(client, confirming_meta, "tools/call", retry_params);
        defer allocator.free(frame);
        client.tool_calls += 1;
        const parsed = try parse(client, frame);
        defer parsed.deinit();
        try expectPath(client, parsed.value, "error.code", .{ .integer = -32602 });
        if (fileExists(client, workspace, rel)) return error.AssertionFailed;
    }

    const retry_params = try std.fmt.allocPrint(allocator, "{s},\"inputResponses\":{s},\"requestState\":\"{s}\"", .{ call_params, answer, state });
    defer allocator.free(retry_params);
    const applied_frame = try modernWith(client, confirming_meta, "tools/call", retry_params);
    defer allocator.free(applied_frame);
    client.tool_calls += 1;
    const applied = try parse(client, applied_frame);
    defer applied.deinit();
    try expectStamped(client, applied.value);
    try expectPath(client, applied.value, "result.structuredContent.applied", .{ .bool = true });
    try expectPath(client, applied.value, "result.structuredContent.elicitation_status", .{ .string = "accepted" });
    const correlation = resultMeta(applied.value, "dev.zigars/correlation") orelse return error.AssertionFailed;
    try expectPath(client, correlation, "trace_id", .{ .string = "0af7651916cd43dd8448eb211c80319c" });
    try expectPath(client, correlation, "parent_span_id", .{ .string = "b7ad6b7169203331" });
    try expectPath(client, correlation, "trace_source", .{ .string = "traceparent" });

    const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ workspace, rel });
    defer allocator.free(path);
    const bytes = try cli_io.readFileAlloc(allocator, client.io, path, 1024 * 1024);
    defer allocator.free(bytes);
    try smoke.expectStringEq(client.io, bytes, "pub const confirmed = true;\n", "confirmed apply content");
}

fn fileExists(client: anytype, workspace: []const u8, rel: []const u8) bool {
    const path = std.fmt.allocPrint(client.allocator, "{s}/{s}", .{ workspace, rel }) catch return true;
    defer client.allocator.free(path);
    const bytes = cli_io.readFileAlloc(client.allocator, client.io, path, 1024 * 1024) catch return false;
    client.allocator.free(bytes);
    return true;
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
        // subscriptions/listen streams carry resource updates on stdio.
        try expectPath(client, root, "result.capabilities.resources.subscribe", .{ .bool = true });
        // Request-scoped log messages (opt-in through _meta logLevel).
        if (valueAt(root, "result.capabilities.logging") == null) return error.AssertionFailed;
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
    // A stream for the runtime counters; list changes are never promised.
    try openListen(client, "\"listen-1\"", "{\"toolsListChanged\":true,\"resourceSubscriptions\":[\"zigars://metrics\",\"zigars://workspace\"]}", &.{"zigars://metrics"});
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
        // The command moved the counters: the update follows the reply,
        // tagged with the stream's id.
        const frame = try nextFrame(client, "notifications/resources/updated");
        defer client.allocator.free(frame);
        const parsed = try parse(client, frame);
        defer parsed.deinit();
        try expectPath(client, parsed.value, "params.uri", .{ .string = "zigars://metrics" });
        const id = paramsMeta(parsed.value, "io.modelcontextprotocol/subscriptionId") orelse return error.AssertionFailed;
        try smoke.expectJsonEq(client.io, id, .{ .string = "listen-1" }, "update subscriptionId");
    }
    // Cancelling ends the stream; it never gets a response.
    try client.notify("notifications/cancelled", "{\"requestId\":\"listen-1\"}");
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

/// `params._meta[key]` of a notification.
fn paramsMeta(root: JsonValue, key: []const u8) ?JsonValue {
    const meta = valueAt(root, "params._meta") orelse return null;
    if (meta != .object) return null;
    return meta.object.get(key);
}

/// Reads frames until one whose `method` is `method` (skipping others) and
/// returns it. The caller frees it.
fn nextFrame(client: anytype, method: []const u8) ![]u8 {
    while (true) {
        const line = try client.readLine();
        const parsed = parse(client, line) catch |err| {
            client.allocator.free(line);
            return err;
        };
        defer parsed.deinit();
        if (valueAt(parsed.value, "method")) |value| {
            if (value == .string and std.mem.eql(u8, value.string, method)) return line;
        }
        client.allocator.free(line);
    }
}

/// Opens a `subscriptions/listen` stream with JSON id `id_json` and filter
/// `filter_json`, and expects its acknowledgment to honor exactly the
/// resources `honored_uris` (and no list-change type).
fn openListen(client: anytype, id_json: []const u8, filter_json: []const u8, honored_uris: []const []const u8) !void {
    const frame = try std.fmt.allocPrint(client.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"method\":\"subscriptions/listen\",\"params\":{{{s},\"notifications\":{s}}}}}\n", .{ id_json, modern_meta, filter_json });
    defer client.allocator.free(frame);
    try client.write(frame);
    const ack = try nextFrame(client, "notifications/subscriptions/acknowledged");
    defer client.allocator.free(ack);
    const parsed = try parse(client, ack);
    defer parsed.deinit();
    const expected_id = try std.json.parseFromSlice(JsonValue, client.allocator, id_json, .{});
    defer expected_id.deinit();
    const id = paramsMeta(parsed.value, "io.modelcontextprotocol/subscriptionId") orelse return error.AssertionFailed;
    try smoke.expectJsonEq(client.io, id, expected_id.value, "acknowledged subscriptionId");
    const honored = valueAt(parsed.value, "params.notifications") orelse return error.AssertionFailed;
    if (honored != .object) return error.AssertionFailed;
    if (honored_uris.len == 0) {
        if (honored.object.count() != 0) return error.AssertionFailed;
        return;
    }
    if (honored.object.count() != 1) return error.AssertionFailed;
    const uris = (honored.object.get("resourceSubscriptions") orelse return error.AssertionFailed).array.items;
    if (uris.len != honored_uris.len) return error.AssertionFailed;
    for (uris, honored_uris) |uri, expected| try smoke.expectStringEq(client.io, uri.string, expected, "honored resourceSubscriptions");
}

/// After stdin closes, reads the remaining output and expects the graceful
/// closure of stream `id`: its `subscriptions/listen` result.
fn expectGracefulClosure(client: anytype, id: i64) !void {
    var closed = false;
    while (true) {
        const line = client.readLine() catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        defer client.allocator.free(line);
        const parsed = try parse(client, line);
        defer parsed.deinit();
        const response_id = valueAt(parsed.value, "id") orelse continue;
        // The cancelled stream must not be answered.
        if (response_id == .string and std.mem.eql(u8, response_id.string, "listen-1")) return error.AssertionFailed;
        if (response_id != .integer or response_id.integer != id) continue;
        try expectStamped(client, parsed.value);
        const subscription = resultMeta(parsed.value, "io.modelcontextprotocol/subscriptionId") orelse return error.AssertionFailed;
        try smoke.expectJsonEq(client.io, subscription, .{ .integer = id }, "closure subscriptionId");
        closed = true;
    }
    if (!closed) return error.AssertionFailed;
}

/// Number of manifest tools the core profile registers.
fn coreToolCount() usize {
    var count: usize = 0;
    for (zigars.manifest.entries) |entry| {
        if (zigars.manifest.idInProfile(entry.id, .core)) count += 1;
    }
    return count;
}
