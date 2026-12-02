//! HTTP smoke entrypoint: spins up a short-lived zigars server, runs the full
//! HTTP transport assertion suite, and shuts it down cleanly. The initialize
//! handshake (which opens the smoke's MCP session) and trust manifest URI are
//! checked here; the Streamable HTTP status/session/framing matrix lives in
//! http_transport_smoke.zig, a streamed `tools/call` with progress in
//! http_stream_smoke.zig, and per-tool-family result path checks are
//! delegated to focused sibling modules to keep this file readable.
//!
//! The main server runs with its default per-launch bearer token: the smoke
//! reads it from `<workspace>/.zigars-cache/http-<port>.token` and sends it on
//! every request, checks the file is owner-only and removed at shutdown, and
//! that stderr names the file but never the token. A second, short server run
//! with `--http-no-auth` checks that the opt-out serves without a token.

const std = @import("std");
const cli_io = @import("../../common/cli_io.zig");
const coverage_config = @import("../../coverage/coverage_config.zig");
const http_smoke_tools_list = @import("http_smoke_tools_list.zig");
const http_stream_smoke = @import("http_stream_smoke.zig");
const http_tool_contract_smoke = @import("http_tool_contract_smoke.zig");
const http_transport_smoke = @import("http_transport_smoke.zig");
const runtime_ux_smoke = @import("http_runtime_ux_smoke.zig");
const smoke = @import("../smoke_support.zig");
const Io = std.Io;
const JsonValue = std.json.Value;
const flagValue = cli_io.flagValue;
const parseJsonFile = cli_io.parseJsonFile;
const stderrPrint = cli_io.stderrPrint;
const stdoutWrite = cli_io.stdoutWrite;
const unexpectedArgument = cli_io.unexpectedArgument;
const valueAt = smoke.valueAt;

/// Parsed options for the HTTP smoke driver.
/// Transport-level assertions live here; tool-result contract checks are
/// delegated to focused sibling modules so this entrypoint stays readable.
const HttpSmokeOptions = struct {
    binary: []const u8 = "zig-out/bin/zigars",
    workspace: []const u8 = ".",
    expect: []const u8 = "tests/fixtures/http-smoke.expect.json",
    server_kcov_path: []const u8 = "kcov",
    server_kcov_dir: ?[]const u8 = null,
};

/// Runs the HTTP smoke suite against a short-lived local zigars server.
pub fn run(allocator: std.mem.Allocator, io: Io, args: []const []const u8) !void {
    var options: HttpSmokeOptions = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--binary")) {
            options.binary = try flagValue(args, &i, io, "http-smoke", "--binary", "http-smoke [--binary <path>] [--workspace <path>] [--expect <path>]");
        } else if (std.mem.eql(u8, args[i], "--workspace")) {
            options.workspace = try flagValue(args, &i, io, "http-smoke", "--workspace", "http-smoke [--binary <path>] [--workspace <path>] [--expect <path>]");
        } else if (std.mem.eql(u8, args[i], "--expect")) {
            options.expect = try flagValue(args, &i, io, "http-smoke", "--expect", "http-smoke [--binary <path>] [--workspace <path>] [--expect <path>]");
        } else if (std.mem.eql(u8, args[i], "--server-kcov-path")) {
            options.server_kcov_path = try flagValue(args, &i, io, "http-smoke", "--server-kcov-path", "http-smoke [--binary <path>] [--workspace <path>] [--expect <path>] [--server-kcov-path <path>] [--server-kcov-dir <path>]");
        } else if (std.mem.eql(u8, args[i], "--server-kcov-dir")) {
            options.server_kcov_dir = try flagValue(args, &i, io, "http-smoke", "--server-kcov-dir", "http-smoke [--binary <path>] [--workspace <path>] [--expect <path>] [--server-kcov-path <path>] [--server-kcov-dir <path>]");
        } else {
            return unexpectedArgument(io, "http-smoke", args[i], "http-smoke [--binary <path>] [--workspace <path>] [--expect <path>] [--server-kcov-path <path>] [--server-kcov-dir <path>]");
        }
    }

    const expected = try parseJsonFile(allocator, io, options.expect);
    defer expected.deinit();

    const abs_workspace = try smoke.absolutePath(allocator, io, options.workspace);
    defer allocator.free(abs_workspace);

    var scenarios: usize = 0;
    // Reserve a verified-free loopback port (LOW-9): the port is derived
    // deterministically from the process id rather than the wall clock, and is
    // bind-checked at selection time so a lingering socket from a previous run is
    // skipped instead of flaking. A bounded spawn retry absorbs the residual
    // bind/rebind race between releasing the probe socket and the child binding.
    const started = try startHttpServer(allocator, io, options, .bearer);
    const port = started.port;
    var child = started.child;
    var child_done = false;
    defer if (!child_done) child.kill(io);
    var stderr_capture = started.stderr;
    defer stderr_capture.deinit(allocator, io);
    // Any failed assertion still surfaces what the server wrote to stderr.
    errdefer stderr_capture.echo(allocator, io, "http-smoke");
    try http_smoke_tools_list.assertRequiredTools(allocator, io, port, expected.value);
    scenarios += 1;
    try smoke.assertHttpRpcContains(allocator, io, port, "{\"jsonrpc\":\"2.0\",\"id\":42,\"method\":\"resources/read\",\"params\":{\"uri\":\"zigars://trust/manifest\"}}", "zigars_trust_manifest", &scenarios);
    try smoke.assertHttpRpcContains(allocator, io, port, "{\"jsonrpc\":\"2.0\",\"id\":43,\"method\":\"resources/read\",\"params\":{\"uri\":\"zigars://trust/manifest\"}}", "child_environment", &scenarios);
    // timeout_ms above the advertised one-hour maximum is rejected before the command runs.
    try smoke.assertHttpRpcContains(allocator, io, port, "{\"jsonrpc\":\"2.0\",\"id\":44,\"method\":\"tools/call\",\"params\":{\"name\":\"zig_check\",\"arguments\":{\"file\":\"src/main.zig\",\"timeout_ms\":3600001}}}", "above_maximum", &scenarios);
    // Per-call backend paths must equal the server-configured executable.
    try smoke.assertHttpRpcContains(allocator, io, port, "{\"jsonrpc\":\"2.0\",\"id\":45,\"method\":\"tools/call\",\"params\":{\"name\":\"zig_debug_plan\",\"arguments\":{\"probe_backend\":true,\"lldb_path\":\"/tmp/zigars-unconfigured-lldb\"}}}", "--backend-path lldb=<path>", &scenarios);
    // Forwarded zig args cannot redirect install output outside the workspace.
    try smoke.assertHttpRpcContains(allocator, io, port, "{\"jsonrpc\":\"2.0\",\"id\":46,\"method\":\"tools/call\",\"params\":{\"name\":\"zig_build\",\"arguments\":{\"args\":\"--prefix /tmp/zigars-prefix-escape\"}}}", "install_output", &scenarios);
    // ...nor start the build web interface, which --webui=<ip> binds to any address.
    try smoke.assertHttpRpcContains(allocator, io, port, "{\"jsonrpc\":\"2.0\",\"id\":47,\"method\":\"tools/call\",\"params\":{\"name\":\"zig_build\",\"arguments\":{\"args\":\"--webui=0.0.0.0\"}}}", "network_listener", &scenarios);
    // A retired tool id still fails as an unknown tool, but names its replacement.
    try smoke.assertHttpRpcContains(allocator, io, port, "{\"jsonrpc\":\"2.0\",\"id\":48,\"method\":\"tools/call\",\"params\":{\"name\":\"zig_code_action_batch\",\"arguments\":{}}}", "\"retired_tool\":\"zig_code_action_batch\"", &scenarios);
    // A merged id also carries the selector arguments of its replacement call.
    try smoke.assertHttpRpcContains(allocator, io, port, "{\"jsonrpc\":\"2.0\",\"id\":49,\"method\":\"tools/call\",\"params\":{\"name\":\"zig_coverage_map\",\"arguments\":{}}}", "\"replacement_arguments\":{\"mode\":\"map\"}", &scenarios);
    try expectEscapedStringIdRoundTrip(allocator, io, port, &scenarios);
    try http_transport_smoke.run(allocator, io, port, expected.value, &scenarios);
    try http_stream_smoke.run(allocator, io, port, &scenarios);

    try http_tool_contract_smoke.assertToolPaths(allocator, io, port, 3, "zigars_capabilities", "{\"view\":\"full\"}", expected.value, "schema_paths", &scenarios);
    try http_tool_contract_smoke.assertToolPaths(allocator, io, port, 4, "zigars_doctor", "{\"probe_backends\":false}", expected.value, "doctor_paths", &scenarios);
    try http_tool_contract_smoke.assertToolPaths(allocator, io, port, 41, "zigars_backend_catalog", "{}", expected.value, "backend_catalog_paths", &scenarios);
    {
        const doctor_json = try smoke.callHttpToolJson(allocator, io, port, 40, "zigars_doctor", "{\"probe_backends\":false}");
        defer allocator.free(doctor_json);
        const parsed = try std.json.parseFromSlice(JsonValue, allocator, doctor_json, .{});
        defer parsed.deinit();
        const workspace = valueAt(parsed.value, "workspace").?.string;
        try smoke.expectStringEq(io, workspace, abs_workspace, "doctor.workspace");
    }
    scenarios += 1;
    try http_tool_contract_smoke.runStaticAnalysisAssertions(allocator, io, port, expected.value, &scenarios);
    try @import("http_validation_workflow_smoke.zig").run(allocator, io, port, expected.value, &scenarios);
    try @import("http_transactional_editing_smoke.zig").run(allocator, io, port, expected.value, &scenarios);
    try @import("http_phase6_smoke.zig").run(allocator, io, port, expected.value, &scenarios);
    try @import("http_performance_smoke.zig").run(allocator, io, port, expected.value, &scenarios);
    try @import("http_diagnostics_smoke.zig").run(allocator, io, port, expected.value, &scenarios);
    try @import("http_adoption_smoke.zig").run(allocator, io, port, expected.value, &scenarios);
    try http_tool_contract_smoke.runWorkflowAssertions(allocator, io, port, expected.value, &scenarios);
    try runtime_ux_smoke.run(allocator, io, port, expected.value, &scenarios);

    try smoke.assertMinimumCount(io, "http-smoke scenarios", scenarios, coverage_config.min_http_smoke_scenarios);
    try shutdownHttpServer(allocator, io, port, &child, &child_done);
    // A Debug server reports DebugAllocator leaks on stderr at exit without
    // changing its exit code, so the clean exit above is not enough.
    try stderr_capture.expectNoLeaks(allocator, io, "http-smoke");
    try expectTokenFileReported(allocator, io, abs_workspace, port, &stderr_capture);
    try runNoAuthServer(allocator, io, options, abs_workspace);
    try stdoutWrite(io, "http smoke ok\n");
}

/// How the smoke server authenticates HTTP requests.
const AuthMode = enum {
    /// Default: the per-launch bearer token from the cache directory.
    bearer,
    /// `--http-no-auth`.
    none,
};

/// Path of the generated token file for a server on `port`; caller frees.
fn tokenFilePath(allocator: std.mem.Allocator, abs_workspace: []const u8, port: u16) ![]u8 {
    var name: [32]u8 = undefined;
    const file_name = try std.fmt.bufPrint(&name, "http-{d}.token", .{port});
    return std.fs.path.join(allocator, &.{ abs_workspace, ".zigars-cache", file_name });
}

/// Reads the server's token file into the smoke's bearer-token slot. Fails
/// while the server has not written it yet.
fn loadBearerToken(allocator: std.mem.Allocator, io: Io, abs_workspace: []const u8, port: u16) !void {
    const path = try tokenFilePath(allocator, abs_workspace, port);
    defer allocator.free(path);
    const contents = try Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(4096));
    defer allocator.free(contents);
    const token = std.mem.trim(u8, contents, " \t\r\n");
    if (token.len != 64) return error.TokenFileIncomplete;
    try smoke.setHttpBearerToken(token);
    if (@hasDecl(Io.File.Permissions, "toMode")) {
        const stat = try Io.Dir.cwd().statFile(io, path, .{});
        if (stat.permissions.toMode() & 0o077 != 0) {
            try stderrPrint(io, "http-smoke: token file {s} is accessible to group or others\n", .{path});
            return error.AssertionFailed;
        }
    }
}

/// After a clean shutdown the token file is gone, and stderr named it
/// without ever printing the token.
fn expectTokenFileReported(allocator: std.mem.Allocator, io: Io, abs_workspace: []const u8, port: u16, capture: *const smoke.StderrCapture) !void {
    const path = try tokenFilePath(allocator, abs_workspace, port);
    defer allocator.free(path);
    if (Io.Dir.cwd().statFile(io, path, .{})) |_| {
        try stderrPrint(io, "http-smoke: token file {s} was not removed at shutdown\n", .{path});
        return error.AssertionFailed;
    } else |_| {}
    const text = try capture.read(allocator, io);
    defer allocator.free(text);
    const announced = try std.fmt.allocPrint(allocator, "HTTP bearer token written to {s}", .{path});
    defer allocator.free(announced);
    if (std.mem.indexOf(u8, text, announced) == null) {
        try stderrPrint(io, "http-smoke: stderr does not name the token file {s}\n", .{path});
        return error.AssertionFailed;
    }
    const token = smoke.httpBearerToken() orelse return error.AssertionFailed;
    if (std.mem.indexOf(u8, text, token) != null) {
        try stderrPrint(io, "http-smoke: stderr printed the bearer token\n", .{});
        return error.AssertionFailed;
    }
}

/// `--http-no-auth` serves requests without a token, writes no token file,
/// and warns on stderr.
fn runNoAuthServer(allocator: std.mem.Allocator, io: Io, options: HttpSmokeOptions, abs_workspace: []const u8) !void {
    try smoke.setHttpBearerToken("");
    const started = try startHttpServer(allocator, io, options, .none);
    var child = started.child;
    var child_done = false;
    defer if (!child_done) child.kill(io);
    var capture = started.stderr;
    defer capture.deinit(allocator, io);
    errdefer capture.echo(allocator, io, "http-smoke --http-no-auth");
    const path = try tokenFilePath(allocator, abs_workspace, started.port);
    defer allocator.free(path);
    if (Io.Dir.cwd().statFile(io, path, .{})) |_| {
        try stderrPrint(io, "http-smoke: --http-no-auth wrote a token file {s}\n", .{path});
        return error.AssertionFailed;
    } else |_| {}
    try shutdownHttpServer(allocator, io, started.port, &child, &child_done);
    try capture.expectNoLeaks(allocator, io, "http-smoke --http-no-auth");
    const text = try capture.read(allocator, io);
    defer allocator.free(text);
    if (std.mem.indexOf(u8, text, "WARNING: --http-no-auth") == null) {
        try stderrPrint(io, "http-smoke: --http-no-auth printed no warning\n", .{});
        return error.AssertionFailed;
    }
}

/// Builds the server argv slice, prepending kcov when `options.server_kcov_dir`
/// is set. The ZLS and zlint paths are intentionally set to nonexistent paths so
/// optional backends do not interfere with transport-level smoke assertions.
/// Caller owns the returned `ArrayList` and must free it.
fn httpServerArgv(allocator: std.mem.Allocator, options: HttpSmokeOptions, port_text: []const u8, auth: AuthMode) !std.ArrayList([]const u8) {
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
        options.workspace,
        "--transport",
        "http",
        // The smoke exercises every tool family, so register them all.
        "--profile",
        "full",
        "--host",
        "127.0.0.1",
        "--port",
        port_text,
        "--zls-path",
        "/definitely/missing/zls",
        "--zlint-path",
        "/definitely/missing/zlint",
    });
    if (auth == .none) try argv.append(allocator, "--http-no-auth");
    return argv;
}

/// Sends a JSON-RPC shutdown request, waits for the child to exit cleanly, and
/// sets `child_done` so the deferred `kill` is skipped. Returns
/// `error.AssertionFailed` if the shutdown response contains an error field or
/// the child exits with a non-zero status.
fn shutdownHttpServer(allocator: std.mem.Allocator, io: Io, port: u16, child: *std.process.Child, child_done: *bool) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const response = try smoke.rpc(allocator, io, port,
        \\{"jsonrpc":"2.0","id":99999,"method":"shutdown"}
    );
    defer allocator.free(response);
    const parsed = try std.json.parseFromSlice(JsonValue, allocator, response, .{});
    defer parsed.deinit();
    if (parsed.value.object.get("error") != null) return error.AssertionFailed;
    const term = try child.wait(io);
    child_done.* = true;
    if (!termOk(term)) return error.AssertionFailed;
}

/// Returns true only for a clean zero-exit; signals and non-zero codes are
/// treated as unexpected failures.
fn termOk(term: std.process.Child.Term) bool {
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}
/// A spawned HTTP server bound to a verified-free loopback port, with its
/// stderr captured to a file for leak scanning.
const StartedServer = struct {
    child: std.process.Child,
    port: u16,
    stderr: smoke.StderrCapture,
};

/// Spawns the HTTP server on a verified-free loopback port (LOW-9). The port is
/// derived deterministically from the process id rather than the wall clock, and
/// `reserveLoopbackPort` bind-checks it so a lingering socket from a previous run
/// is skipped at selection time. Should the freshly released probe port be taken
/// by another process before the child rebinds (a narrow race surfacing as the
/// child exiting and `waitForInitialize` timing out), the whole spawn is retried
/// on a new port. The terminal attempt keeps the original 30s diagnostic wait so
/// a genuine startup failure still surfaces the child's stderr.
fn startHttpServer(allocator: std.mem.Allocator, io: Io, options: HttpSmokeOptions, auth: AuthMode) !StartedServer {
    const abs_workspace = try smoke.absolutePath(allocator, io, options.workspace);
    defer allocator.free(abs_workspace);
    const max_attempts: usize = 3;
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        const last_attempt = attempt + 1 >= max_attempts;
        const port = try smoke.reserveLoopbackPort(io);
        var port_buf: [16]u8 = undefined;
        const port_text = try std.fmt.bufPrint(&port_buf, "{d}", .{port});
        var server_argv = try httpServerArgv(allocator, options, port_text, auth);
        defer server_argv.deinit(allocator);
        // stderr goes to a capture file rather than a pipe: a file never fills,
        // so a chatty child cannot block on an unread pipe, and the smoke can
        // scan it for DebugAllocator leak reports once the server has exited.
        // Failure paths echo the captured tail so startup errors stay visible.
        var capture = try smoke.StderrCapture.create(allocator, io, "http-smoke");
        var capture_owned = true;
        defer if (capture_owned) capture.deinit(allocator, io);
        var child = try std.process.spawn(io, .{
            .argv = server_argv.items,
            .stdout = .ignore,
            .stderr = capture.stdio(),
        });
        capture.releaseParentHandle(io);
        // Run the full initialize handshake + assertions (serverInfo, trust
        // manifest URI). On a non-terminal attempt a startup failure (e.g. the
        // child lost the rebind race) is absorbed by retrying on a new port; the
        // terminal attempt propagates the diagnostic error.
        if (waitForInitialize(allocator, io, port, if (auth == .bearer) abs_workspace else null)) |_| {
            capture_owned = false;
            return .{ .child = child, .port = port, .stderr = capture };
        } else |err| {
            child.kill(io);
            if (last_attempt) {
                capture.echo(allocator, io, "http-smoke startup");
                return err;
            }
        }
    }
}

/// Polls the server with an initialize request until it responds or the 30-second
/// deadline expires. With `token_workspace`, the bearer token is first read
/// from that workspace's cache directory once the server has written it. The
/// session the server issues is recorded for every later smoke request. On
/// timeout it logs the connection error and returns it; the caller kills the
/// child and echoes the captured stderr. A retry sleep failure is also logged
/// and propagated; the sleep error is intentionally visible rather than
/// silently discarded.
fn waitForInitialize(allocator: std.mem.Allocator, io: Io, port: u16, token_workspace: ?[]const u8) !void {
    const deadline = smoke.nowNs(io) + 30 * std.time.ns_per_s;
    while (true) {
        const init_response = initializeWithToken(allocator, io, port, token_workspace) catch |err| {
            if (smoke.nowNs(io) > deadline) {
                try stderrPrint(io, "initialize timed out after 30s ({s})\n", .{@errorName(err)});
                return err;
            }
            Io.Timeout.sleep(.{ .duration = .{ .raw = Io.Duration.fromMilliseconds(100), .clock = .awake } }, io) catch |sleep_err| {
                try stderrPrint(io, "initialize retry sleep failed: {s}\n", .{@errorName(sleep_err)});
                return sleep_err;
            };
            continue;
        };
        defer allocator.free(init_response);
        const parsed = try std.json.parseFromSlice(JsonValue, allocator, init_response, .{});
        defer parsed.deinit();
        const name = valueAt(parsed.value, "result.serverInfo.name").?.string;
        try smoke.expectStringEq(io, name, "zigars", "initialize serverInfo.name");
        const trust_uri = try smoke.trustManifestUri(valueAt(parsed.value, "result").?);
        try smoke.expectStringEq(io, trust_uri, "zigars://trust/manifest", "initialize trust manifest URI");
        if (valueAt(parsed.value, "result.serverInfo.icons.0.src") == null) return error.AssertionFailed;
        // SSE streams carry log lines and resource updates over HTTP too.
        if (valueAt(parsed.value, "result.capabilities.logging") == null) return error.AssertionFailed;
        try smoke.expectJsonEq(io, valueAt(parsed.value, "result.capabilities.resources.subscribe").?, .{ .bool = true }, "http capabilities.resources.subscribe");
        // tasks/list and tasks/cancel are advertised; task-augmented tools/call
        // is not, because no tool declares execution.taskSupport.
        if (valueAt(parsed.value, "result.capabilities.tasks.list") == null) return error.AssertionFailed;
        if (valueAt(parsed.value, "result.capabilities.tasks.requests") != null) {
            try stderrPrint(io, "initialize must not advertise capabilities.tasks.requests\n", .{});
            return error.AssertionFailed;
        }
        return;
    }
}

/// Loads the bearer token (when `token_workspace` is set) and sends the
/// smoke's `initialize`, recording the session it opens.
fn initializeWithToken(allocator: std.mem.Allocator, io: Io, port: u16, token_workspace: ?[]const u8) ![]u8 {
    if (token_workspace) |workspace| try loadBearerToken(allocator, io, workspace, port);
    return smoke.initializeHttpSession(allocator, io, port,
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"zigars-smoke","version":"0"}}}
    );
}

test "http smoke command exposes run entrypoint" {
    try std.testing.expect(@hasDecl(@This(), "run"));
}

/// A string request id with a quote, a backslash, and a control byte must come
/// back as valid JSON with the same id (the serializer used to copy it raw).
fn expectEscapedStringIdRoundTrip(allocator: std.mem.Allocator, io: std.Io, port: u16, scenarios: *usize) !void {
    const body = try smoke.rpc(allocator, io, port, "{\"jsonrpc\":\"2.0\",\"id\":\"q\\\"x\\\\\\u0001\",\"method\":\"ping\"}");
    defer allocator.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
    defer parsed.deinit();
    const id = parsed.value.object.get("id") orelse return error.AssertionFailed;
    if (id != .string or !std.mem.eql(u8, id.string, "q\"x\\\x01")) return error.AssertionFailed;
    scenarios.* += 1;
}
