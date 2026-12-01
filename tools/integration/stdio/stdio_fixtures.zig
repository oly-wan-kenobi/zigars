//! End-to-end stdio smoke fixtures for the MCP server.
//! Spawns the server binary over stdin/stdout JSON-RPC, drives the full
//! protocol lifecycle (initialize, tools/list, resources, prompts, tool calls),
//! then sends shutdown and waits for a clean exit. Delegates large tool
//! families to sibling fixture modules to keep this file focused on protocol
//! lifecycle and overall tool-set registration assertions.

const std = @import("std");
const builtin = @import("builtin");
const cli_io = @import("../../common/cli_io.zig");
const coverage_config = @import("../../coverage/coverage_config.zig");
const smoke = @import("../smoke_support.zig");
const stdio_core_fixtures = @import("stdio_core_fixtures.zig");
const stdio_environment_fixtures = @import("stdio_environment_fixtures.zig");
const stdio_protocol_fixtures = @import("stdio_protocol_fixtures.zig");
const stdio_runtime_ux_fixtures = @import("stdio_runtime_ux_fixtures.zig");
const stdio_validation_workflow_fixtures = @import("stdio_validation_workflow_fixtures.zig");
const Io = std.Io;
const JsonValue = std.json.Value;
const flagValue = cli_io.flagValue;
const jsonStringifyAlloc = cli_io.jsonStringifyAlloc;
const readFileAlloc = cli_io.readFileAlloc;
const stderrPrint = cli_io.stderrPrint;
const stdoutWrite = cli_io.stdoutWrite;
const unexpectedArgument = cli_io.unexpectedArgument;
const valueAt = smoke.valueAt;
const writeFile = cli_io.writeFile;

/// Parsed options for the stdio smoke driver.
/// Fields match the CLI flags accepted by the `zigars_tools` dispatcher.
const StdioOptions = struct {
    binary: []const u8 = "zig-out/bin/zigars",
    zig_path: []const u8 = "zig",
    server_kcov_path: []const u8 = "kcov",
    server_kcov_dir: ?[]const u8 = null,
};

/// Entry point called by the `zigars_tools` dispatcher for the `stdio-fixtures`
/// command. Parses flags, builds an isolated fixture workspace, installs fake
/// backends, and drives the full JSON-RPC lifecycle against a freshly spawned
/// server process. Returns `error.AssertionFailed` if any protocol or tool
/// assertion fails, or propagates the first I/O error encountered.
pub fn run(allocator: std.mem.Allocator, io: Io, self_arg0: []const u8, args: []const []const u8) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var options: StdioOptions = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--binary")) {
            options.binary = try flagValue(args, &i, io, "stdio-fixtures", "--binary", "stdio-fixtures [--binary <path>] [--zig-path <path>]");
        } else if (std.mem.eql(u8, args[i], "--zig-path")) {
            options.zig_path = try flagValue(args, &i, io, "stdio-fixtures", "--zig-path", "stdio-fixtures [--binary <path>] [--zig-path <path>]");
        } else if (std.mem.eql(u8, args[i], "--server-kcov-path")) {
            options.server_kcov_path = try flagValue(args, &i, io, "stdio-fixtures", "--server-kcov-path", "stdio-fixtures [--binary <path>] [--zig-path <path>] [--server-kcov-path <path>] [--server-kcov-dir <path>]");
        } else if (std.mem.eql(u8, args[i], "--server-kcov-dir")) {
            options.server_kcov_dir = try flagValue(args, &i, io, "stdio-fixtures", "--server-kcov-dir", "stdio-fixtures [--binary <path>] [--zig-path <path>] [--server-kcov-path <path>] [--server-kcov-dir <path>]");
        } else {
            return unexpectedArgument(io, "stdio-fixtures", args[i], "stdio-fixtures [--binary <path>] [--zig-path <path>] [--server-kcov-path <path>] [--server-kcov-dir <path>]");
        }
    }

    const workspace = try makeFixtureWorkspace(allocator, io);
    defer {
        cleanupFixtureWorkspace(io, workspace);
        allocator.free(workspace);
    }

    try writeFixtureFiles(io, workspace);
    const tool_path = try smoke.absolutePath(allocator, io, self_arg0);
    defer allocator.free(tool_path);
    const fake_zwanzig = try installFakeBackend(allocator, io, workspace, tool_path, "fake-zwanzig");
    defer allocator.free(fake_zwanzig);
    const fake_zlint = try installFakeBackend(allocator, io, workspace, tool_path, "fake-zlint");
    defer allocator.free(fake_zlint);
    const fake_zflame = try installFakeBackend(allocator, io, workspace, tool_path, "fake-zflame");
    defer allocator.free(fake_zflame);
    const fake_diff = try installFakeBackend(allocator, io, workspace, tool_path, "fake-diff-folded");
    defer allocator.free(fake_diff);

    var server_argv = try stdioServerArgv(allocator, options, workspace, fake_zlint, fake_zwanzig, fake_zflame, fake_diff);
    defer server_argv.deinit(allocator);
    // stderr goes to a capture file (never a pipe that could fill and block the
    // child) so the run can fail on DebugAllocator leak reports after exit.
    var stderr_capture = try smoke.StderrCapture.create(allocator, io, "stdio-fixtures");
    defer stderr_capture.deinit(allocator, io);
    var child = try std.process.spawn(io, .{
        .argv = server_argv.items,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = stderr_capture.stdio(),
    });
    stderr_capture.releaseParentHandle(io);
    var child_done = false;
    defer if (!child_done) child.kill(io);
    errdefer stderr_capture.echo(allocator, io, "stdio-fixtures");

    var client = StdioClient{
        .allocator = allocator,
        .io = io,
        .child = &child,
        .next_id = 1,
        .tool_calls = 0,
    };
    try client.runFixture(workspace);
    const shutdown = try client.request("shutdown", null);
    defer allocator.free(shutdown);
    const term = try child.wait(io);
    child_done = true;
    if (!termOk(term)) return error.AssertionFailed;
    // Leak reports never change a Debug server's exit code; scan for them.
    try stderr_capture.expectNoLeaks(allocator, io, "stdio-fixtures");
    try stdoutWrite(io, "stdio fixtures ok\n");
}

/// Builds the server argv slice, prepending kcov when server-side coverage is
/// requested and wiring fake optional backends for deterministic fixtures.
fn stdioServerArgv(
    allocator: std.mem.Allocator,
    options: StdioOptions,
    workspace: []const u8,
    fake_zlint: []const u8,
    fake_zwanzig: []const u8,
    fake_zflame: []const u8,
    fake_diff: []const u8,
) !std.ArrayList([]const u8) {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var argv: std.ArrayList([]const u8) = .empty;
    errdefer argv.deinit(allocator);
    if (options.server_kcov_dir) |dir| {
        try argv.appendSlice(allocator, &.{
            options.server_kcov_path,
            "--clean",
            "--include-path=" ++ coverage_config.kcov_include_path,
            "--exclude-path=" ++ coverage_config.kcov_exclude_path,
            coverage_config.kcov_exclude_line_arg,
            coverage_config.kcov_exclude_region_arg,
            dir,
        });
    }
    try argv.appendSlice(allocator, &.{
        options.binary,
        "--workspace",
        workspace,
        "--transport",
        "stdio",
        "--zig-path",
        options.zig_path,
        "--zls-path",
        "/definitely/missing/zls",
        "--zlint-path",
        fake_zlint,
        "--zwanzig-path",
        fake_zwanzig,
        "--zflame-path",
        fake_zflame,
        "--diff-folded-path",
        fake_diff,
        // Per-call backends run only from server configuration; the ZVM
        // fixtures assert that a different zvm_path is refused.
        "--backend-path",
        "zvm=/definitely/missing/zvm",
        "--timeout-ms",
        "10000",
    });
    return argv;
}

/// Returns true only when the server exited with status 0.
fn termOk(term: std.process.Child.Term) bool {
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}

/// Creates a timestamped temporary workspace and returns its allocated path.
fn makeFixtureWorkspace(allocator: std.mem.Allocator, io: Io) ![]u8 {
    const ns = smoke.nowNs(io);
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/zigars-fixtures-{d}", .{ns});
    errdefer allocator.free(path);
    try Io.Dir.cwd().createDirPath(io, path);
    return path;
}

/// Removes the fixture workspace and reports cleanup errors without masking
/// the primary fixture result.
fn cleanupFixtureWorkspace(io: Io, rel: []const u8) void {
    Io.Dir.cwd().deleteTree(io, rel) catch |err| stderrPrint(io, "stdio-fixtures: failed to remove temporary workspace {s}: {s}\n", .{ rel, @errorName(err) }) catch return;
}

/// Writes the source, folded-stack, and output directories used by stdio
/// fixture assertions.
fn writeFixtureFiles(io: Io, workspace: []const u8) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var src_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const src_dir = try std.fmt.bufPrint(&src_path_buf, "{s}/src", .{workspace});
    try Io.Dir.cwd().createDirPath(io, src_dir);
    try writeJoinedFile(io, workspace, "src/main.zig", "pub fn main() void {const x=1;_ = x;}\n");
    try writeJoinedFile(io, workspace, "src/bad.zig", "pub fn bad() void { const x = ; _ = x; }\n");
    try writeJoinedFile(io, workspace, "src/tests.zig", "const std = @import(\"std\");\npub const Fixture = struct { pub fn run() void {} };\ntest \"fixture works\" { _ = std.testing; }\n");
    try writeJoinedFile(io, workspace, "src/pain.zig",
        \\const std = @import("std");
        \\const OldWriter = std.io.AnyWriter;
        \\const Packed = packed struct { a: u8, b: u16 };
        \\extern fn c_call(*anyopaque) void;
        \\fn unsafe(raw: *anyopaque) void {
        \\    const p: *u8 = @ptrCast(raw);
        \\    _ = p;
        \\}
        \\fn comptimeCase(value: usize) void {
        \\    inline for (0..value) |_| {}
        \\}
        \\
    );
    try writeJoinedFile(io, workspace, "stacks.folded", "main;work 7\n");
    try writeJoinedFile(io, workspace, "before.folded", "main;old 3\n");
    try writeJoinedFile(io, workspace, "after.folded", "main;new 5\n");
    var bin_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const bin_dir = try std.fmt.bufPrint(&bin_path_buf, "{s}/bin", .{workspace});
    try Io.Dir.cwd().createDirPath(io, bin_dir);
}

/// Writes a workspace-relative file by joining `workspace` and `rel`.
fn writeJoinedFile(io: Io, workspace: []const u8, rel: []const u8, data: []const u8) !void {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ workspace, rel });
    try writeFile(io, path, data);
}
/// Installs a fake backend shim in `workspace/bin` and returns its absolute
/// path, owned by the caller.
fn installFakeBackend(allocator: std.mem.Allocator, io: Io, workspace: []const u8, tool_path: []const u8, name: []const u8) ![]u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const suffix = if (builtin.os.tag == .windows) ".exe" else "";
    const rel = try std.fmt.allocPrint(allocator, "{s}/bin/{s}{s}", .{ workspace, name, suffix });
    defer allocator.free(rel);
    const abs = try smoke.absolutePath(allocator, io, rel);
    errdefer allocator.free(abs);
    if (builtin.os.tag == .windows) {
        try Io.Dir.copyFileAbsolute(tool_path, abs, io, .{ .permissions = .executable_file, .make_path = true, .replace = true });
    } else {
        const script = try std.fmt.allocPrint(allocator, "#!/bin/sh\nexec \"{s}\" {s} \"$@\"\n", .{ tool_path, name });
        defer allocator.free(script);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = abs, .data = script, .flags = .{ .permissions = .executable_file } });
    }
    return abs;
}

/// Minimal JSON-RPC client bound to the spawned stdio server process.
const StdioClient = struct {
    allocator: std.mem.Allocator,
    io: Io,
    child: *std.process.Child,
    next_id: i64,
    tool_calls: usize,

    /// Drives initialization, resource/prompt checks, and the full stdio tool
    /// assertion suite against the child server.
    fn runFixture(self: *StdioClient, workspace: []const u8) !void {
        const init = try self.request("initialize", "{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"zigars-stdio-fixtures\",\"version\":\"0\"}}");
        defer self.allocator.free(init);
        {
            const parsed = try std.json.parseFromSlice(JsonValue, self.allocator, init, .{});
            defer parsed.deinit();
            try smoke.expectStringEq(self.io, valueAt(parsed.value, "serverInfo.name").?.string, "zigars", "stdio initialize serverInfo.name");
            try smoke.expectStringEq(self.io, valueAt(parsed.value, "zigars.trust_manifest.uri").?.string, "zigars://trust/manifest", "stdio initialize trust manifest URI");
            // Task management is advertised; task-augmented tools/call is not.
            if (valueAt(parsed.value, "capabilities.tasks.cancel") == null) return error.AssertionFailed;
            if (valueAt(parsed.value, "capabilities.tasks.requests") != null) return error.AssertionFailed;
        }
        try self.notify("notifications/initialized", null);
        try self.notify("notifications/cancelled", "{\"requestId\":999999,\"reason\":\"stdio smoke unknown request\"}");

        const tools = try self.request("tools/list", null);
        defer self.allocator.free(tools);
        try self.expectTool(tools, "zig_format");
        try self.expectTool(tools, "zig_flamegraph");
        try self.expectTool(tools, "zig_toolchain_resolve");
        try self.expectTool(tools, "zig_patch_preview");
        try self.expectTool(tools, "zigars_context_pack");
        try self.expectTool(tools, "zigars_validate_patch");
        try self.expectTool(tools, "zigars_project_profile_v2");
        try self.expectTool(tools, "zigars_env_pack");
        try self.expectTool(tools, "zigars_backend_conformance");
        try self.expectTool(tools, "zigars_job_start");
        try self.expectTool(tools, "zigars_run_stream");
        try self.expectTool(tools, "zigars_resource_query");
        try self.expectTool(tools, "zigars_workspace_map");
        try self.expectTool(tools, "zigars_prompt_pack");
        try self.expectTool(tools, "zig_test_select");
        try self.expectTool(tools, "zig_ast_decl_summary");
        try self.expectTool(tools, "zig_lang_ref_search");
        try self.expectTool(tools, "zig_import_cycles");
        try self.expectTool(tools, "zig_test_name_resolve");
        try self.expectTool(tools, "zig_test_fixture_inventory");
        try self.expectTool(tools, "zig_safety_site_catalog");
        try self.expectTool(tools, "zig_test_for_symbol");
        try self.expectTool(tools, "zig_module_surface");
        try self.expectTool(tools, "zig_symbol_dossier");
        try self.expectTool(tools, "zig_change_risk_audit");
        try self.expectTool(tools, "zig_insertion_sites");
        try self.expectTool(tools, "zig_io_migration_scan");
        try self.expectTool(tools, "zig_leak_triage");
        try self.expectTool(tools, "zig_comptime_diagnose");
        try self.expectTool(tools, "zig_memory_layout");
        try self.expectTool(tools, "zig_unsafe_operations_audit");
        try self.expectTool(tools, "zig_abi_layout_diff");
        try self.expectTool(tools, "zigars_session_view");
        try self.expectTool(tools, "zig_bench_regression_gate");
        try self.expectTool(tools, "zig_zlint");
        try self.expectTool(tools, "zig_zlint_fix");
        try self.expectTool(tools, "zig_debug_plan");
        try self.expectTool(tools, "zig_fuzz_plan");
        try self.expectTool(tools, "zig_binary_size");
        try self.expectTool(tools, "zig_flash_plan");
        try self.expectTool(tools, "zig_deps_add");
        try self.expectTool(tools, "zig_pkg_search");
        try self.expectTool(tools, "zig_dependency_migrate");
        try self.expectTool(tools, "zigars_adoption_pack");
        try self.expectTool(tools, "zigars_client_config_generate");
        try self.expectTool(tools, "zigars_smoke_plan");
        try self.expectTool(tools, "zigars_conformance_report");
        try stdio_protocol_fixtures.expectToolListContracts(self, tools);
        try stdio_protocol_fixtures.expectPipelinedLiveness(self);
        try stdio_protocol_fixtures.expectEscapedStringIdRoundTrip(self);

        const resources = try self.request("resources/list", null);
        defer self.allocator.free(resources);
        if (std.mem.indexOf(u8, resources, "zigars://trust/manifest") == null) return error.AssertionFailed;
        if (std.mem.indexOf(u8, resources, "zigars://workspace") == null) return error.AssertionFailed;
        if (std.mem.indexOf(u8, resources, "zigars://tools/schema") == null) return error.AssertionFailed;

        const trust_manifest = try self.request("resources/read", "{\"uri\":\"zigars://trust/manifest\"}");
        defer self.allocator.free(trust_manifest);
        if (std.mem.indexOf(u8, trust_manifest, "zigars_trust_manifest") == null) return error.AssertionFailed;
        // Child processes get the allowlisted environment unless --inherit-env is set.
        if (std.mem.indexOf(u8, trust_manifest, "child_environment") == null) return error.AssertionFailed;
        if (std.mem.indexOf(u8, trust_manifest, "long_running_command_ms") == null) return error.AssertionFailed;

        const resource_read = try self.request("resources/read", "{\"uri\":\"zigars://workspace\"}");
        defer self.allocator.free(resource_read);
        // The server reports the canonical absolute workspace path, which on
        // Windows uses `\` separators while this fixture's relative workspace
        // uses `/`. Normalize the needle to the platform separator, then match
        // the JSON-escaped form (JSON escapes `\` inside string values).
        const native_sep_workspace = try self.allocator.dupe(u8, workspace);
        defer self.allocator.free(native_sep_workspace);
        if (comptime std.fs.path.sep == '\\') std.mem.replaceScalar(u8, native_sep_workspace, '/', '\\');
        const json_escaped_workspace = try std.mem.replaceOwned(u8, self.allocator, native_sep_workspace, "\\", "\\\\");
        defer self.allocator.free(json_escaped_workspace);
        if (std.mem.indexOf(u8, resource_read, json_escaped_workspace) == null) return error.AssertionFailed;

        const prompts = try self.request("prompts/list", null);
        defer self.allocator.free(prompts);
        if (std.mem.indexOf(u8, prompts, "zigars_profile_workflow") == null) return error.AssertionFailed;
        const prompt = try self.request("prompts/get", "{\"name\":\"zigars_profile_workflow\",\"arguments\":{}}");
        defer self.allocator.free(prompt);
        if (std.mem.indexOf(u8, prompt, "zig_profile_plan") == null) return error.AssertionFailed;

        const source = try std.fmt.allocPrint(self.allocator, "{s}/src/main.zig", .{workspace});
        defer self.allocator.free(source);
        const before = try readFileAlloc(self.allocator, self.io, source, 1024 * 1024);
        defer self.allocator.free(before);

        const workspace_info = try self.callTool("zigars_workspace_info", "{}");
        defer self.allocator.free(workspace_info);
        if (std.mem.indexOf(u8, workspace_info, "\"diff_folded\"") == null) return error.AssertionFailed;
        try self.expectPathString(workspace_info, "toolchain.supported_window.0", "0.16.x");

        // A per-call timeout above the advertised one-hour maximum is a structured argument error.
        const over_max = try self.callTool("zig_check", "{\"file\":\"src/main.zig\",\"timeout_ms\":3600001}");
        defer self.allocator.free(over_max);
        try self.expectPathString(over_max, "kind", "argument_error");
        try self.expectPathString(over_max, "code", "above_maximum");

        try stdio_environment_fixtures.run(self);
        try stdio_runtime_ux_fixtures.run(self);
        try @import("stdio_adoption_fixtures.zig").run(self);

        const preview = try self.callTool("zig_format", "{\"file\":\"src/main.zig\",\"apply\":false}");
        defer self.allocator.free(preview);
        try self.expectPathJson(preview, "applied", .{ .bool = false });
        const after_preview = try readFileAlloc(self.allocator, self.io, source, 1024 * 1024);
        defer self.allocator.free(after_preview);
        try smoke.expectStringEq(self.io, after_preview, before, "zig_format preview source unchanged");
        if (std.mem.indexOf(u8, preview, "const x = 1;") == null) return error.AssertionFailed;

        const applied = try self.callTool("zig_format", "{\"file\":\"src/main.zig\",\"apply\":true}");
        defer self.allocator.free(applied);
        try self.expectPathJson(applied, "ok", .{ .bool = true });
        const formatted = try readFileAlloc(self.allocator, self.io, source, 1024 * 1024);
        defer self.allocator.free(formatted);
        if (std.mem.indexOf(u8, formatted, "const x = 1;") == null) return error.AssertionFailed;

        const format_check = try self.callTool("zig_format_check", "{\"path\":\"src/main.zig\"}");
        defer self.allocator.free(format_check);
        try self.expectPathJson(format_check, "ok", .{ .bool = true });

        const patch = try self.callTool("zig_patch_preview", "{\"file\":\"src/main.zig\",\"content\":\"pub fn main() void {\\n    const x = 2;\\n    _ = x;\\n}\\n\"}");
        defer self.allocator.free(patch);
        try self.expectPathJson(patch, "applied", .{ .bool = false });
        if (std.mem.indexOf(u8, patch, "-    const x = 1;") == null) return error.AssertionFailed;

        const context = try self.callTool("zigars_context_pack", "{\"mode\":\"tiny\"}");
        defer self.allocator.free(context);
        try self.expectPathString(context, "kind", "zigars_context_pack");
        try self.expectPathJson(context, "workspace.zls_running", .{ .bool = false });

        const validate = try self.callTool("zigars_validate_patch", "{\"mode\":\"quick\",\"changed_files\":\"src/main.zig\"}");
        defer self.allocator.free(validate);
        try self.expectPathString(validate, "kind", "zigars_validate_patch");
        try self.expectPathString(validate, "workflow_contract.verification", "rerun failed phase or run zigars_validate_patch mode=full");
        try stdio_validation_workflow_fixtures.run(self);

        const import_cycles = try self.callTool("zig_import_cycles", "{\"limit\":20}");
        defer self.allocator.free(import_cycles);
        try self.expectPathString(import_cycles, "kind", "zig_import_cycles");
        try self.expectPathString(import_cycles, "capability_tier", "advisory_orientation");
        const test_names = try self.callTool("zig_test_name_resolve", "{\"filters\":\"fixture\",\"limit\":20}");
        defer self.allocator.free(test_names);
        try self.expectPathString(test_names, "kind", "zig_test_name_resolve");
        try self.expectPathJson(test_names, "match_count", .{ .integer = 1 });
        const fixtures = try self.callTool("zig_test_fixture_inventory", "{\"limit\":20}");
        defer self.allocator.free(fixtures);
        try self.expectPathString(fixtures, "kind", "zig_test_fixture_inventory");
        const safety_sites = try self.callTool("zig_safety_site_catalog", "{\"limit\":20}");
        defer self.allocator.free(safety_sites);
        try self.expectPathString(safety_sites, "kind", "zig_safety_site_catalog");
        const test_for_symbol = try self.callTool("zig_test_for_symbol", "{\"symbol\":\"Fixture\",\"limit\":20}");
        defer self.allocator.free(test_for_symbol);
        try self.expectPathString(test_for_symbol, "kind", "zig_test_for_symbol");
        const module_surface = try self.callTool("zig_module_surface", "{\"path\":\"src\",\"limit\":20}");
        defer self.allocator.free(module_surface);
        try self.expectPathString(module_surface, "kind", "zig_module_surface");
        try self.expectPathString(module_surface, "path", "src");
        const symbol_dossier = try self.callTool("zig_symbol_dossier", "{\"symbol\":\"Fixture\",\"limit\":20}");
        defer self.allocator.free(symbol_dossier);
        try self.expectPathString(symbol_dossier, "kind", "zig_symbol_dossier");
        try self.expectPathJson(symbol_dossier, "public_api_member", .{ .bool = true });
        const risk_audit = try self.callTool("zig_change_risk_audit", "{\"files\":\"src/main.zig\",\"symbols\":\"Fixture\",\"limit\":20}");
        defer self.allocator.free(risk_audit);
        try self.expectPathString(risk_audit, "kind", "zig_change_risk_audit");
        const insertion_sites = try self.callTool("zig_insertion_sites", "{\"topic\":\"fixture\",\"limit\":5}");
        defer self.allocator.free(insertion_sites);
        try self.expectPathString(insertion_sites, "kind", "zig_insertion_sites");
        const io_migration = try self.callTool("zig_io_migration_scan", "{\"path\":\"src/pain.zig\",\"limit\":10,\"migration\":\"0.15-0.16\"}");
        defer self.allocator.free(io_migration);
        try self.expectPathString(io_migration, "kind", "zig_io_migration_scan");
        try self.expectPathString(io_migration, "migration", "0.15-0.16");
        try self.expectPathString(io_migration, "migration_selection", "argument");
        try self.expectPathJson(io_migration, "finding_count", .{ .integer = 1 });
        try self.expectPathString(io_migration, "findings.0.rule_id", "io_any_writer");
        const zig017_migration = try self.callTool("zig_io_migration_scan", "{\"path\":\"src/pain.zig\",\"limit\":10,\"migration\":\"0.16-0.17\"}");
        defer self.allocator.free(zig017_migration);
        try self.expectPathString(zig017_migration, "to_version", "0.17");
        try self.expectPathJson(zig017_migration, "finding_count", .{ .integer = 0 });
        try self.expectPathString(zig017_migration, "rules.0.id", "repetition_operator");
        try self.expectPathString(zig017_migration, "analysis_kind", "zig_release_migration_catalog");
        const leak_triage = try self.callTool("zig_leak_triage", "{\"text\":\"error(gpa): memory address 0x1 leaked:\\n    /workspace/src/pain.zig:4:5: 0xabc in unsafe (test)\\n\",\"limit\":10}");
        defer self.allocator.free(leak_triage);
        try self.expectPathString(leak_triage, "kind", "zig_leak_triage");
        try self.expectPathJson(leak_triage, "leak_count", .{ .integer = 1 });
        const comptime_diagnose = try self.callTool("zig_comptime_diagnose", "{\"path\":\"src/pain.zig\",\"diagnostic\":\"error: unable to resolve comptime value\\n\",\"limit\":10}");
        defer self.allocator.free(comptime_diagnose);
        try self.expectPathString(comptime_diagnose, "kind", "zig_comptime_diagnose");
        try self.expectPathString(comptime_diagnose, "analysis_mode", "parser_only");
        const memory_layout = try self.callTool("zig_memory_layout", "{\"path\":\"src/pain.zig\",\"limit\":10}");
        defer self.allocator.free(memory_layout);
        try self.expectPathString(memory_layout, "kind", "zig_memory_layout");
        try self.expectPathJson(memory_layout, "candidate_count", .{ .integer = 3 });
        const unsafe_audit = try self.callTool("zig_unsafe_operations_audit", "{\"path\":\"src/pain.zig\",\"limit\":10}");
        defer self.allocator.free(unsafe_audit);
        try self.expectPathString(unsafe_audit, "kind", "zig_unsafe_operations_audit");
        try self.expectPathJson(unsafe_audit, "operation_count", .{ .integer = 4 });
        const abi_layout = try self.callTool("zig_abi_layout_diff", "{\"path\":\"src/pain.zig\",\"limit\":10}");
        defer self.allocator.free(abi_layout);
        try self.expectPathString(abi_layout, "kind", "zig_abi_layout_diff");
        try self.expectPathString(abi_layout, "backend_status", "compiler_probe_not_executed");
        try @import("stdio_transactional_editing_fixtures.zig").run(self, workspace);

        try stdio_core_fixtures.run(self, workspace);

        const deps_add = try self.callTool("zig_deps_add", "{\"manifest\":\".{\\n    .dependencies = .{},\\n}\\n\",\"dependency\":\"stdio_dep\",\"url\":\"https://example.invalid/stdio.tar.gz\",\"hash\":\"stdiohash\",\"apply\":false}");
        defer self.allocator.free(deps_add);
        try self.expectPathJson(deps_add, "applied", .{ .bool = false });
        try self.expectPathString(deps_add, "dependency", "stdio_dep");
        const pkg_search = try self.callTool("zig_pkg_search", "{\"provider\":\"direct\",\"url\":\"https://example.invalid/stdio.tar.gz\"}");
        defer self.allocator.free(pkg_search);
        try self.expectPathString(pkg_search, "provider.id", "direct");
        try self.expectPathJson(pkg_search, "package_count", .{ .integer = 1 });
        // analysis_result outputSchema declares limitations as an array of strings.
        try self.expectPathString(pkg_search, "limitations.0", "build.zig.zon edits are text-preserving for common Zig 0.16 and 0.17 dependency literals; unsupported computed expressions are reported as diagnostics.");
        const migrate = try self.callTool("zig_dependency_migrate", "{\"manifest\":\".{\\n    .dependencies = .{},\\n}\\n\",\"dependency\":\"stdio_dep\",\"target_url\":\"https://example.invalid/stdio-v2.tar.gz\",\"apply\":false}");
        defer self.allocator.free(migrate);
        try self.expectPathString(migrate, "session_kind", "dependency_migration");
        try self.expectPathJson(migrate, "requires_apply", .{ .bool = true });
        try removeFixtureSession(self.io, "stdio-gate");
        const bench_gate = try self.callTool("zig_bench_regression_gate", "{\"current\":\"parse 120 ns\\n\",\"baseline\":\"parse 100 ns\\n\",\"threshold_pct\":5,\"session_id\":\"stdio-gate\",\"apply\":true}");
        defer self.allocator.free(bench_gate);
        try self.expectPathString(bench_gate, "tool", "zig_bench_regression_gate");
        try self.expectPathString(bench_gate, "status", "failed");
        try self.expectPathJson(bench_gate, "requires_apply", .{ .bool = false });
        const session_view = try self.callTool("zigars_session_view", "{\"kind\":\"bench_regression_gate\",\"id\":\"stdio-gate\"}");
        defer self.allocator.free(session_view);
        try self.expectPathString(session_view, "kind", "zigars_session_view");
        try self.expectPathString(session_view, "session_kind", "bench_regression_gate");
        try self.expectPathString(session_view, "session.envelope.status", "failed");
        try self.expectPathJson(session_view, "record_count", .{ .integer = 1 });
        try smoke.assertMinimumCount(self.io, "stdio-fixtures tool calls", self.tool_calls, coverage_config.min_stdio_fixture_tool_calls);
    }

    /// Sends a JSON-RPC request with the given `method` and optional `params`
    /// JSON, then reads lines from the server's stdout until a matching `id`
    /// is found. Notification lines (no `id`) are skipped; a JSON-RPC `error`
    /// field returns `error.McpError`. The returned slice is allocated by the
    /// client's allocator and must be freed by the caller.
    pub fn request(self: *StdioClient, method: []const u8, params: ?[]const u8) ![]u8 {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const id = self.next_id;
        self.next_id += 1;
        const payload = if (params) |p|
            try std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}\n", .{ id, method, p })
        else
            try std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\"}}\n", .{ id, method });
        defer self.allocator.free(payload);
        try self.write(payload);
        while (true) {
            const line = try self.readLine();
            defer self.allocator.free(line);
            const parsed = try std.json.parseFromSlice(JsonValue, self.allocator, line, .{});
            defer parsed.deinit();
            const response_id = parsed.value.object.get("id") orelse continue;
            if (response_id == .integer and response_id.integer == id) {
                if (parsed.value.object.get("error")) |_| return error.McpError;
                const result = parsed.value.object.get("result").?;
                return jsonStringifyAlloc(self.allocator, result, .{ .whitespace = .minified });
            }
        }
    }

    /// Sends a JSON-RPC notification with optional raw JSON params.
    fn notify(self: *StdioClient, method: []const u8, params: ?[]const u8) !void {
        const payload = if (params) |p|
            try std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"method\":\"{s}\",\"params\":{s}}}\n", .{ method, p })
        else
            try std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"method\":\"{s}\"}}\n", .{method});
        defer self.allocator.free(payload);
        try self.write(payload);
    }

    /// Issues a `tools/call` for `name` with `args_json` and returns the
    /// decoded payload. Prefers `structuredContent` when present; falls back
    /// to the first `content[0].text` string. Increments the internal
    /// `tool_calls` counter used by the coverage threshold check.
    pub fn callTool(self: *StdioClient, name: []const u8, args_json: []const u8) ![]u8 {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const params = try std.fmt.allocPrint(self.allocator, "{{\"name\":\"{s}\",\"arguments\":{s}}}", .{ name, args_json });
        defer self.allocator.free(params);
        self.tool_calls += 1;
        const result_json = try self.request("tools/call", params);
        defer self.allocator.free(result_json);
        const parsed = try std.json.parseFromSlice(JsonValue, self.allocator, result_json, .{});
        defer parsed.deinit();
        const result = parsed.value;
        if (result.object.get("structuredContent")) |structured| {
            return jsonStringifyAlloc(self.allocator, structured, .{ .whitespace = .minified });
        }
        const text = result.object.get("content").?.array.items[0].object.get("text").?.string;
        return self.allocator.dupe(u8, text);
    }

    /// Writes one serialized JSON-RPC frame to the child stdin pipe.
    pub fn write(self: *StdioClient, bytes: []const u8) !void {
        const stdin = self.child.stdin orelse return error.MissingPipe;
        try stdin.writeStreamingAll(self.io, bytes);
    }

    /// Reads one newline-delimited JSON-RPC frame from child stdout.
    pub fn readLine(self: *StdioClient) ![]u8 {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const stdout = self.child.stdout orelse return error.MissingPipe;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);
        var byte: [1]u8 = undefined;
        while (true) {
            const n = stdout.readStreaming(self.io, &.{&byte}) catch |err| switch (err) {
                error.EndOfStream => return error.EndOfStream,
                else => |e| return e,
            };
            if (n == 0) continue;
            if (byte[0] == '\n') break;
            if (byte[0] != '\r') try out.append(self.allocator, byte[0]);
        }
        return out.toOwnedSlice(self.allocator);
    }

    /// Asserts that the `tools/list` entry for `name` has `expected` at the dot-separated `path`.
    pub fn expectToolSchemaPath(self: *StdioClient, tools_json: []const u8, name: []const u8, path: []const u8, expected: JsonValue) !void {
        const parsed = try std.json.parseFromSlice(JsonValue, self.allocator, tools_json, .{});
        defer parsed.deinit();
        const tool = smoke.findTool(parsed.value.object.get("tools").?.array.items, name) orelse return error.AssertionFailed;
        const value = valueAt(tool, path) orelse return error.AssertionFailed;
        try smoke.expectJsonEq(self.io, value, expected, path);
    }

    /// Asserts that `tools/list` output contains a tool with `name`.
    fn expectTool(self: *StdioClient, tools_json: []const u8, name: []const u8) !void {
        const parsed = try std.json.parseFromSlice(JsonValue, self.allocator, tools_json, .{});
        defer parsed.deinit();
        const tools = parsed.value.object.get("tools").?.array.items;
        if (smoke.findTool(tools, name) != null) return;
        return error.AssertionFailed;
    }

    /// Convenience wrapper: asserts the value at dot-separated `path` in `json`
    /// equals the string `expected`. Delegates to `expectPathJson`.
    pub fn expectPathString(self: *StdioClient, json: []const u8, path: []const u8, expected: []const u8) !void {
        try self.expectPathJson(json, path, .{ .string = expected });
    }

    /// Parses `json`, walks the dot-separated `path` (supporting array index
    /// segments like `"items.0"`), and delegates to `smoke.expectJsonEq`.
    pub fn expectPathJson(self: *StdioClient, json: []const u8, path: []const u8, expected: JsonValue) !void {
        const parsed = try std.json.parseFromSlice(JsonValue, self.allocator, json, .{});
        defer parsed.deinit();
        const value = valueAt(parsed.value, path) orelse return error.AssertionFailed;
        try smoke.expectJsonEq(self.io, value, expected, path);
    }

    /// Calls `name` and asserts the tool reports ZLS as unavailable. Accepts
    /// either a `backend:"zls"` field or an `ok:false` field as evidence,
    /// because different ZLS tools surface unavailability through different
    /// result shapes.
    pub fn expectZlsUnavailable(self: *StdioClient, name: []const u8, args_json: []const u8) !void {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const result = try self.callTool(name, args_json);
        defer self.allocator.free(result);
        const parsed = try std.json.parseFromSlice(JsonValue, self.allocator, result, .{});
        defer parsed.deinit();
        if (valueAt(parsed.value, "backend")) |backend| {
            if (backend == .string and std.mem.eql(u8, backend.string, "zls")) return;
        }
        if (valueAt(parsed.value, "ok")) |ok| {
            if (ok == .bool and !ok.bool) return;
        }
        return error.AssertionFailed;
    }
};

/// Removes the persisted bench-gate session file so the fixture starts clean.
fn removeFixtureSession(io: Io, session_id: []const u8) !void {
    var path_buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zigars-cache/sessions/bench_regression_gate/{s}.jsonl", .{session_id});
    Io.Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

test "stdio fixtures command exposes run entrypoint" {
    try std.testing.expect(@hasDecl(@This(), "run"));
}
