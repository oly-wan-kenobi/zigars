//! HTTP smoke fixture for runtime UX and MCP lifecycle: workspace map, roots
//! sync, resource reads, prompts, completions, job lifecycle (start/status/
//! result/cancel), and tasks/list (IDs 70-99). Also exercises raw JSON-RPC
//! method paths that sit outside the tools/call surface.

const std = @import("std");
const smoke = @import("../smoke_support.zig");

const Io = std.Io;
const JsonValue = std.json.Value;
const valueAt = smoke.valueAt;

/// Exercises runtime UX tools and raw MCP methods through the HTTP transport.
/// `scenario_count` is incremented once per successful assertion group.
pub fn run(allocator: std.mem.Allocator, io: Io, port: u16, expected: JsonValue, scenario_count: *usize) !void {
    try assertToolPaths(allocator, io, port, 70, "zigars_workspace_map", "{}", expected, "workspace_map_paths", scenario_count);
    try assertToolPaths(allocator, io, port, 71, "zigars_roots_sync", "{\"roots\":\"file:///tmp/zigars%20root/src\\n\",\"apply\":false}", expected, "roots_sync_paths", scenario_count);
    try assertToolPaths(allocator, io, port, 72, "zigars_resource_query", "{\"uri\":\"zigars://jobs\"}", expected, "resource_query_jobs_paths", scenario_count);
    try assertToolPaths(allocator, io, port, 73, "zigars_prompt_pack", "{\"workflow\":\"zigars_test_workflow\"}", expected, "prompt_pack_paths", scenario_count);
    try assertToolPaths(allocator, io, port, 74, "zigars_agent_guide", "{\"topic\":\"runtime\",\"client\":\"codex\",\"task\":\"test\"}", expected, "agent_guide_v2_paths", scenario_count);
    try assertToolPaths(allocator, io, port, 75, "zigars_agent_guide", "{\"topic\":\"mcp\",\"client\":\"codex\"}", expected, "client_guide_paths", scenario_count);
    try assertToolPaths(allocator, io, port, 76, "zigars_job_start", "{\"command\":\"fmt-check\",\"file\":\"src/main.zig\",\"timeout_ms\":10000}", expected, "job_start_paths", scenario_count);
    try assertToolPaths(allocator, io, port, 77, "zigars_job_status", "{\"job_id\":\"job-1\"}", expected, "job_status_paths", scenario_count);
    try assertToolPaths(allocator, io, port, 78, "zigars_job_result", "{\"job_id\":\"job-1\",\"limit\":5}", expected, "job_result_paths", scenario_count);
    try smoke.assertHttpRpcContains(allocator, io, port, "{\"jsonrpc\":\"2.0\",\"id\":95,\"method\":\"tasks/get\",\"params\":{\"taskId\":\"job-1\"}}", "\"taskId\":\"job-1\"", scenario_count);
    try assertTaskTimestamps(allocator, io, port, scenario_count);
    try smoke.assertHttpRpcContains(allocator, io, port, "{\"jsonrpc\":\"2.0\",\"id\":96,\"method\":\"tasks/result\",\"params\":{\"taskId\":\"job-1\"}}", "\"job_id\":\"job-1\"", scenario_count);
    try assertToolPaths(allocator, io, port, 79, "zigars_run_events", "{\"job_id\":\"job-1\",\"limit\":5}", expected, "run_events_paths", scenario_count);
    try assertToolPaths(allocator, io, port, 80, "zigars_job_cancel", "{\"job_id\":\"job-1\",\"reason\":\"fixture\"}", expected, "job_cancel_paths", scenario_count);
    try smoke.assertHttpRpcContains(allocator, io, port, "{\"jsonrpc\":\"2.0\",\"id\":97,\"method\":\"tasks/cancel\",\"params\":{\"taskId\":\"job-1\"}}", "\"taskId\":\"job-1\"", scenario_count);
    try assertToolPaths(allocator, io, port, 81, "zigars_cancel_status", "{\"job_id\":\"job-1\"}", expected, "cancel_status_paths", scenario_count);
    try smoke.assertHttpRpcContains(allocator, io, port, "{\"jsonrpc\":\"2.0\",\"id\":90,\"method\":\"resources/read\",\"params\":{\"uri\":\"zigars://workspace/roots\"}}", "zigars_workspace_roots_resource", scenario_count);
    try smoke.assertHttpRpcContains(allocator, io, port, "{\"jsonrpc\":\"2.0\",\"id\":91,\"method\":\"resources/read\",\"params\":{\"uri\":\"zigars://file/src/main.zig/imports\"}}", "zigars_dynamic_file_resource", scenario_count);
    // RFC 6570: the {path} percent-encoded spelling must read the same file.
    try smoke.assertHttpRpcContains(allocator, io, port, "{\"jsonrpc\":\"2.0\",\"id\":86,\"method\":\"resources/read\",\"params\":{\"uri\":\"zigars://file/src%2Fmain.zig/imports\"}}", "zigars_dynamic_file_resource", scenario_count);
    try smoke.assertHttpRpcContains(allocator, io, port, "{\"jsonrpc\":\"2.0\",\"id\":98,\"method\":\"resources/templates/list\"}", "zigars://artifacts/{sha}", scenario_count);
    try smoke.assertHttpRpcContains(allocator, io, port, "{\"jsonrpc\":\"2.0\",\"id\":87,\"method\":\"resources/templates/list\"}", "zigars://file/{+path}/imports", scenario_count);
    try smoke.assertHttpRpcContains(allocator, io, port, "{\"jsonrpc\":\"2.0\",\"id\":92,\"method\":\"prompts/get\",\"params\":{\"name\":\"zigars_compile_error_workflow\",\"arguments\":{}}}", "zig_compile_error_index", scenario_count);
    try smoke.assertHttpRpcContains(allocator, io, port, "{\"jsonrpc\":\"2.0\",\"id\":93,\"method\":\"completion/complete\",\"params\":{\"argument\":{\"name\":\"command\",\"value\":\"b\"}}}", "build-test", scenario_count);
    try smoke.assertHttpRpcContains(allocator, io, port, "{\"jsonrpc\":\"2.0\",\"id\":99,\"method\":\"completion/complete\",\"params\":{\"argument\":{\"name\":\"uri\",\"value\":\"zigars://art\"}}}", "zigars://artifacts/{sha}", scenario_count);
    try smoke.assertHttpRpcContains(allocator, io, port, "{\"jsonrpc\":\"2.0\",\"id\":94,\"method\":\"tasks/list\",\"params\":{\"limit\":5}}", "job-1", scenario_count);
}

/// Asserts tasks/get reports ISO 8601 (RFC 3339 UTC) `createdAt` and
/// `lastUpdatedAt` for the retained fixture job, as the MCP Task schema requires.
fn assertTaskTimestamps(allocator: std.mem.Allocator, io: Io, port: u16, scenario_count: *usize) !void {
    const response = try smoke.rpc(allocator, io, port, "{\"jsonrpc\":\"2.0\",\"id\":88,\"method\":\"tasks/get\",\"params\":{\"taskId\":\"job-1\"}}");
    defer allocator.free(response);
    const parsed = try std.json.parseFromSlice(JsonValue, allocator, response, .{});
    defer parsed.deinit();
    const created = valueAt(parsed.value, "result.createdAt") orelse return error.AssertionFailed;
    const updated = valueAt(parsed.value, "result.lastUpdatedAt") orelse return error.AssertionFailed;
    try smoke.expectRfc3339Utc(io, created.string, "tasks/get createdAt");
    try smoke.expectRfc3339Utc(io, updated.string, "tasks/get lastUpdatedAt");
    scenario_count.* += 1;
}

/// Invokes `tool_name` via HTTP JSON-RPC and asserts every JSON path in the
/// `expected_key` sub-object of `expected_root`. Returns `error.AssertionFailed`
/// on a missing path. Increments `scenario_count` on success.
fn assertToolPaths(allocator: std.mem.Allocator, io: Io, port: u16, id: i64, tool_name: []const u8, args_json: []const u8, expected_root: JsonValue, expected_key: []const u8, scenario_count: *usize) !void {
    // Normalize and constrain path handling here before any downstream filesystem action.
    const tool_json = try smoke.callHttpToolJson(allocator, io, port, id, tool_name, args_json);
    defer allocator.free(tool_json);
    const parsed = try std.json.parseFromSlice(JsonValue, allocator, tool_json, .{});
    defer parsed.deinit();
    var it = expected_root.object.get(expected_key).?.object.iterator();
    while (it.next()) |entry| {
        const actual = valueAt(parsed.value, entry.key_ptr.*) orelse return error.AssertionFailed;
        try smoke.expectJsonEq(io, actual, entry.value_ptr.*, entry.key_ptr.*);
    }
    scenario_count.* += 1;
}

test "http runtime UX smoke exposes run entrypoint" {
    try std.testing.expect(@hasDecl(@This(), "run"));
}
