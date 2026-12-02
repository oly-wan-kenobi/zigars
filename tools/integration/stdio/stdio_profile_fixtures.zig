//! Stdio smoke fixtures for tool-surface profiles and the profile-independent
//! meta-tools. The main stdio fixture run starts zigars with `--profile full`
//! (it exercises every tool family); `runDefaultProfile` starts a second
//! server with no `--profile` and checks that it registers exactly the core
//! profile, advertises a static tool list, and reaches the rest of the catalog
//! only through zigars_tool_search and read-only zigars_tool_call dispatch.

const std = @import("std");
const zigars = @import("zigars");
const smoke = @import("../smoke_support.zig");

const Io = std.Io;
const JsonValue = std.json.Value;
const valueAt = smoke.valueAt;

/// Asserts that a `--profile full` tools/list carries representative tools
/// from every tool family, including both meta-tools.
pub fn expectFullProfileTools(client: anytype, tools: []const u8) !void {
    try client.expectTool(tools, "zig_format");
    try client.expectTool(tools, "zig_flamegraph");
    try client.expectTool(tools, "zig_toolchain_resolve");
    try client.expectTool(tools, "zig_patch_preview");
    try client.expectTool(tools, "zigars_context_pack");
    try client.expectTool(tools, "zigars_validate_patch");
    try client.expectTool(tools, "zigars_project_profile");
    try client.expectTool(tools, "zigars_env_pack");
    try client.expectTool(tools, "zigars_backend_conformance");
    try client.expectTool(tools, "zigars_job_start");
    try client.expectTool(tools, "zigars_resource_query");
    try client.expectTool(tools, "zigars_workspace_map");
    try client.expectTool(tools, "zigars_prompt_pack");
    try client.expectTool(tools, "zig_test_select");
    try client.expectTool(tools, "zig_decl_summary");
    try client.expectTool(tools, "zig_lang_ref_search");
    try client.expectTool(tools, "zig_import_cycles");
    try client.expectTool(tools, "zig_test_name_resolve");
    try client.expectTool(tools, "zig_test_fixture_inventory");
    try client.expectTool(tools, "zig_safety_site_catalog");
    try client.expectTool(tools, "zig_module_surface");
    try client.expectTool(tools, "zig_symbol_dossier");
    try client.expectTool(tools, "zig_insertion_sites");
    try client.expectTool(tools, "zig_io_migration_scan");
    try client.expectTool(tools, "zig_leak_triage");
    try client.expectTool(tools, "zig_comptime_diagnose");
    try client.expectTool(tools, "zig_memory_layout");
    try client.expectTool(tools, "zig_unsafe_operations_audit");
    try client.expectTool(tools, "zig_abi_layout_diff");
    try client.expectTool(tools, "zigars_session_view");
    try client.expectTool(tools, "zig_bench_regression_gate");
    try client.expectTool(tools, "zig_zlint");
    try client.expectTool(tools, "zig_zlint_fix");
    try client.expectTool(tools, "zig_debug_plan");
    try client.expectTool(tools, "zig_fuzz_plan");
    try client.expectTool(tools, "zig_binary_size");
    try client.expectTool(tools, "zig_flash_plan");
    try client.expectTool(tools, "zig_deps_add");
    try client.expectTool(tools, "zig_dependency_migrate");
    try client.expectTool(tools, "zigars_adoption_pack");
    try client.expectTool(tools, "zigars_client_config_generate");
    try client.expectTool(tools, "zigars_smoke_plan");
    try client.expectTool(tools, "zigars_conformance_report");
    try client.expectTool(tools, "zigars_tool_search");
    try client.expectTool(tools, "zigars_tool_call");
}

/// Meta-tool assertions for a server registered with `--profile full`: search
/// reports every hit as registered, a read-only tool dispatches, and a
/// registered mutating tool is sent back to a direct call.
pub fn expectFullProfileMetaTools(client: anytype) !void {
    const search = try client.callTool("zigars_tool_search", "{\"query\":\"flamegraph\",\"limit\":3}");
    defer client.allocator.free(search);
    try client.expectPathString(search, "active_profile", "full");
    try client.expectPathString(search, "tools.0.name", "zig_flamegraph");
    try client.expectPathJson(search, "tools.0.registered", .{ .bool = true });

    const dispatched = try client.callTool("zigars_tool_call", "{\"name\":\"zig_builtin_list\",\"arguments\":{}}");
    defer client.allocator.free(dispatched);
    if (std.mem.indexOf(u8, dispatched, "\"tool_error\"") != null) return error.AssertionFailed;

    const refused = try client.callTool("zigars_tool_call", "{\"name\":\"zig_format\",\"arguments\":{\"file\":\"src/main.zig\"}}");
    defer client.allocator.free(refused);
    try client.expectPathString(refused, "code", "tool_requires_direct_call");
    try client.expectPathJson(refused, "registered", .{ .bool = true });
}

/// Spawns zigars with no `--profile` against `workspace`, checks the default
/// (core) surface and the meta-tools over it, then shuts the server down and
/// scans its stderr for leak reports. `Client` is the stdio fixture client type.
pub fn runDefaultProfile(comptime Client: type, allocator: std.mem.Allocator, io: Io, binary: []const u8, zig_path: []const u8, workspace: []const u8) !void {
    var stderr_capture = try smoke.StderrCapture.create(allocator, io, "stdio-default-profile");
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
    errdefer stderr_capture.echo(allocator, io, "stdio-default-profile");

    var client = Client{ .allocator = allocator, .io = io, .child = &child, .next_id = 1, .tool_calls = 0 };
    try expectDefaultProfile(&client);
    const shutdown = try client.request("shutdown", null);
    defer allocator.free(shutdown);
    const term = try child.wait(io);
    child_done = true;
    switch (term) {
        .exited => |code| if (code != 0) return error.AssertionFailed,
        else => return error.AssertionFailed,
    }
    try stderr_capture.expectNoLeaks(allocator, io, "stdio-default-profile");
}

/// Default-profile assertions over an initialized-on-demand client.
fn expectDefaultProfile(client: anytype) !void {
    const init = try client.request("initialize", "{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"zigars-stdio-default-profile\",\"version\":\"0\"}}");
    defer client.allocator.free(init);
    // tools/list is fixed for the life of the process.
    try client.expectPathJson(init, "capabilities.tools.listChanged", .{ .bool = false });
    {
        const parsed = try std.json.parseFromSlice(JsonValue, client.allocator, init, .{});
        defer parsed.deinit();
        const instructions = valueAt(parsed.value, "instructions") orelse return error.AssertionFailed;
        if (std.mem.indexOf(u8, instructions.string, "core tool profile") == null) return error.AssertionFailed;
    }
    try client.notify("notifications/initialized", null);

    const tools = try client.request("tools/list", null);
    defer client.allocator.free(tools);
    {
        const parsed = try std.json.parseFromSlice(JsonValue, client.allocator, tools, .{});
        defer parsed.deinit();
        const listed = parsed.value.object.get("tools").?.array.items;
        if (listed.len != zigars.manifest.registeredToolCount(.core)) {
            try smoke.stderrPrint(client.io, "default profile registered {d} tools, expected the core profile's {d}\n", .{ listed.len, zigars.manifest.registeredToolCount(.core) });
            return error.AssertionFailed;
        }
        if (smoke.findTool(listed, "zig_flamegraph") != null) return error.AssertionFailed;
        if (smoke.findTool(listed, "zig_import_cycles") != null) return error.AssertionFailed;
        if (smoke.findTool(listed, "zig_build") == null) return error.AssertionFailed;
    }
    try client.expectToolSchemaPath(tools, "zigars_tool_search", "annotations.readOnlyHint", .{ .bool = true });
    try client.expectToolSchemaPath(tools, "zigars_tool_call", "annotations.readOnlyHint", .{ .bool = true });
    try client.expectToolSchemaPath(tools, "zigars_tool_call", "annotations.destructiveHint", .{ .bool = false });
    try client.expectToolSchemaPath(tools, "zigars_tool_call", "inputSchema.properties.arguments.type", .{ .string = "object" });

    // Search reaches a tool the core profile does not register.
    const search = try client.callTool("zigars_tool_search", "{\"query\":\"zig_import_cycles\",\"limit\":1}");
    defer client.allocator.free(search);
    try client.expectPathString(search, "active_profile", "core");
    try client.expectPathString(search, "tools.0.name", "zig_import_cycles");
    try client.expectPathJson(search, "tools.0.registered", .{ .bool = false });
    try client.expectPathString(search, "tools.0.profile", "standard");
    try client.expectPathJson(search, "tools.0.callable_via_tool_call", .{ .bool = true });
    try client.expectPathString(search, "tools.0.inputSchema.type", "object");

    // zigars_capabilities counts the tools this profile registered and
    // reports the whole manifest separately.
    const capabilities = try client.callTool("zigars_capabilities", "{}");
    defer client.allocator.free(capabilities);
    try client.expectPathString(capabilities, "active_profile", "core");
    try client.expectPathJson(capabilities, "registered_tool_count", .{ .integer = @intCast(zigars.manifest.registeredToolCount(.core)) });
    try client.expectPathJson(capabilities, "manifest_tool_count", .{ .integer = @intCast(zigars.manifest.entries.len) });

    // The meta-call runs that read-only tool through its real handler.
    const cycles = try client.callTool("zigars_tool_call", "{\"name\":\"zig_import_cycles\",\"arguments\":{\"limit\":5}}");
    defer client.allocator.free(cycles);
    try client.expectPathString(cycles, "kind", "zig_import_cycles");

    // Array arguments reach the real handler as a direct call delivers them:
    // both unsafe paths are checked and flagged, not silently dropped.
    const guard = try client.callTool("zigars_tool_call", "{\"name\":\"zigars_patch_guard\",\"arguments\":{\"files\":[\"../../etc/passwd\",\"zig-out/bin/x\"]}}");
    defer client.allocator.free(guard);
    try client.expectPathJson(guard, "safe", .{ .bool = false });
    try client.expectPathString(guard, "violations.0", "../../etc/passwd");
    try client.expectPathString(guard, "violations.1", "zig-out/bin/x");
    try client.expectPathString(guard, "checked.1.reason", "generated_or_vendored_path");

    // Its arguments get the dispatched tool's own validation.
    const invalid = try client.callTool("zigars_tool_call", "{\"name\":\"zig_import_cycles\",\"arguments\":{\"bogus\":true}}");
    defer client.allocator.free(invalid);
    try client.expectPathString(invalid, "code", "unknown_argument");
    try client.expectPathString(invalid, "tool", "zig_import_cycles");

    // A mutating, backend-running tool is refused and names its profile.
    const refused = try client.callTool("zigars_tool_call", "{\"name\":\"zig_flamegraph\",\"arguments\":{\"input\":\"profile.folded\"}}");
    defer client.allocator.free(refused);
    try client.expectPathString(refused, "code", "tool_requires_profile");
    try client.expectPathString(refused, "required_profile", "full");
    try client.expectPathString(refused, "restart_argument", "--profile full");
    try client.expectPathJson(refused, "registered", .{ .bool = false });
}
