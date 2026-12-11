//! Pins `zig_build_events` over the Zig 0.17 build server protocol with
//! sessions captured from real Zig 0.17.1 builds (src/domain/zig/fixtures):
//! a passing `zig init` test build answered with step events and per-step
//! progress, a compile error answered with structured diagnostics, a failing
//! unit test that falls back to stderr parsing, a build.zig that does not
//! parse, and the stderr path for Zig 0.16, unsupported args, unknown steps,
//! another handshake version, and a configuration that changed.
const std = @import("std");

const app_context = @import("../../context.zig");
const ports = @import("../../ports.zig");
const fakes = @import("../../../testing/fakes/root.zig");
const project_intelligence = @import("project_intelligence.zig");
const build_protocol_events = @import("build_protocol_events.zig");
const validation_workflows = @import("workflows.zig");

const init_configuration = @embedFile("../../../domain/zig/fixtures/build_protocol_init.configuration.fixture");
const notes_configuration = @embedFile("../../../domain/zig/fixtures/build_protocol_notes.configuration.fixture");
const init_test_server = @embedFile("../../../domain/zig/fixtures/build_protocol_init_test.server.fixture");
const init_test_client = @embedFile("../../../domain/zig/fixtures/build_protocol_init_test.client.fixture");
const note_server = @embedFile("../../../domain/zig/fixtures/build_protocol_compile_error_note.server.fixture");
const note_client = @embedFile("../../../domain/zig/fixtures/build_protocol_compile_error_note.client.fixture");
const test_fail_server = @embedFile("../../../domain/zig/fixtures/build_protocol_test_fail.server.fixture");
const test_fail_client = @embedFile("../../../domain/zig/fixtures/build_protocol_test_fail.client.fixture");
const parse_error_server = @embedFile("../../../domain/zig/fixtures/build_protocol_buildzig_parse_error.server.fixture");

const init_path = ".zig-cache/c/a64d1a17560ef89c6001afb7186bf23b";
const notes_path = ".zig-cache/c/a1b8e61847768abad7e0bd888e392eed";
const test_fail_path = ".zig-cache/c/97c99282a889b218a702d53937c5c8fd";
const timeout_ms: i64 = 4_000;
const protocol_provenance = "zig_build_events.build_protocol";

/// Fakes behind one ProjectIntelligenceContext.
const Harness = struct {
    commands: fakes.FakeCommandRunner,
    sessions: fakes.FakeInteractiveProcess,
    store: fakes.FakeWorkspaceStore,
    scanner: fakes.FakeWorkspaceScanner,
    clock: fakes.FakeClockAndIds,
    version: fakes.FakeToolchainVersion,
    arena: std.heap.ArenaAllocator,

    fn init(version: ?[]const u8) Harness {
        const a = std.testing.allocator;
        return .{
            .commands = .init(a),
            .sessions = .init(a),
            .store = .init(a),
            .scanner = .init(a),
            .clock = .init(a),
            .version = .{ .version = version },
            .arena = .init(a),
        };
    }

    fn deinit(self: *Harness) void {
        self.commands.deinit();
        self.sessions.deinit();
        self.store.deinit();
        self.scanner.deinit();
        self.clock.deinit();
        self.arena.deinit();
    }

    fn context(self: *Harness) app_context.ProjectIntelligenceContext {
        return .{
            .workspace = .{ .root = "/workspace", .cache_root = "/workspace/.zigars-cache" },
            .tool_paths = .{ .zig = "zig" },
            .timeouts = .{},
            .zls_state = .{},
            .command_runner = self.commands.port(),
            .workspace_store = self.store.port(),
            .workspace_scanner = self.scanner.port(),
            .clock_and_ids = self.clock.port(),
            .toolchain_version = self.version.port(),
            .interactive_process = self.sessions.port(),
        };
    }

    /// `zig build --print-configuration` and `--print-configuration-path`.
    fn expectConfiguration(self: *Harness, options: []const []const u8, zon: []const u8, path: []const u8) !void {
        try self.commands.expectRun(.{
            .argv = try self.argv(&.{ "zig", "build", "--print-configuration" }, options),
            .cwd = "/workspace",
            .timeout_ms = timeout_ms,
            .max_stdout_bytes = build_protocol_events.max_configuration_bytes,
            .max_stderr_bytes = build_protocol_events.max_stderr_bytes,
            .provenance = protocol_provenance,
        }, .{ .stdout = zon });
        try self.commands.expectRun(.{
            .argv = try self.argv(&.{ "zig", "build", "--print-configuration-path" }, options),
            .cwd = "/workspace",
            .timeout_ms = timeout_ms,
            .max_stdout_bytes = 4096,
            .max_stderr_bytes = build_protocol_events.max_stderr_bytes,
            .provenance = protocol_provenance,
        }, .{ .stdout = try std.fmt.allocPrint(self.arena.allocator(), "{s}\n", .{path}) });
    }

    /// The stderr path: `zig build <args>`.
    fn expectStderrRun(self: *Harness, args: []const []const u8, result: ports.CommandResult) !void {
        try self.commands.expectRun(.{
            .argv = try self.argv(&.{ "zig", "build" }, args),
            .cwd = "/workspace",
            .timeout_ms = timeout_ms,
            .max_stdout_bytes = validation_workflows.command_output_limit,
            .max_stderr_bytes = validation_workflows.command_output_limit,
            .provenance = "zig_build_events",
        }, result);
    }

    fn argv(self: *Harness, head: []const []const u8, tail: []const []const u8) ![]const []const u8 {
        return std.mem.concat(self.arena.allocator(), []const u8, &.{ head, tail });
    }

    fn run(self: *Harness, args: []const []const u8) !std.json.Value {
        return project_intelligence.commandEventsValue(self.arena.allocator(), self.context(), "zig_build_events", .{
            .command = "build",
            .extra_args = args,
            .timeout_ms = timeout_ms,
            .kind = .build,
        });
    }

    fn verify(self: *Harness) !void {
        try self.commands.verify();
        try self.sessions.verify();
    }
};

fn field(value: std.json.Value, name: []const u8) std.json.Value {
    return value.object.get(name) orelse std.debug.panic("missing field {s}", .{name});
}

test "a passing zig init test build is answered over the build server protocol" {
    var h = Harness.init("0.17.1");
    defer h.deinit();
    try h.expectConfiguration(&.{}, init_configuration, init_path);
    try h.sessions.expectSession(.{ .argv = &.{ "zig", "build", "--listen=-" }, .stdout = init_test_server });

    const value = try h.run(&.{"test"});
    try h.verify();
    try std.testing.expectEqualStrings("build_protocol", field(value, "parsing_basis").string);
    try std.testing.expect(field(value, "ok").bool);
    const section = field(value, "build_protocol");
    try std.testing.expectEqualStrings("used", field(section, "status").string);
    try std.testing.expectEqualStrings(init_path, field(section, "configuration_path").string);
    try std.testing.expectEqual(@as(i64, 1), field(section, "handshake_version").integer);
    try std.testing.expectEqual(@as(i64, 5), field(section, "steps_completed").integer);
    const steps = field(section, "steps").array.items;
    try std.testing.expectEqual(@as(usize, 5), steps.len);
    for (steps) |step| try std.testing.expectEqualStrings("success", field(step, "status").string);
    try std.testing.expectEqualStrings("test", field(steps[4], "name").string);
    try std.testing.expectEqualStrings("local_cache", field(field(steps[0], "generated_files").array.items[0], "prefix").string);
    try std.testing.expectEqual(@as(i64, 5), field(field(value, "summary"), "step_count").integer);
    // The stderr-path objects are present too, so consumers see one shape.
    try std.testing.expectEqual(@as(i64, 0), field(field(value, "compiler"), "error_count").integer);
    try std.testing.expect(field(value, "tests") == .object and field(value, "timings") == .array);

    // zigars sent exactly what Zig 0.17.1 accepted: the step request, then exit.
    const session = h.sessions.session(0);
    try std.testing.expectEqualSlices(u8, init_test_client, session.writes.items);
    try std.testing.expect(session.finished and session.released);
    // One progress report per finished step, out of the requested closure.
    try std.testing.expectEqual(@as(usize, 5), session.progress.items.len);
    for (session.progress.items, 1..) |progress, completed| {
        try std.testing.expectEqual(@as(u32, @intCast(completed)), progress.completed);
        try std.testing.expectEqual(@as(u32, 5), progress.total);
    }
    try std.testing.expectEqualStrings("test", session.progress.items[4].name);
}

test "a compile error is answered with the error bundle's diagnostics" {
    var h = Harness.init("0.17.1");
    defer h.deinit();
    try h.expectConfiguration(&.{}, notes_configuration, notes_path);
    try h.sessions.expectSession(.{ .argv = &.{ "zig", "build", "--listen=-" }, .stdout = note_server });

    const value = try h.run(&.{"install"});
    try h.verify();
    try std.testing.expectEqualStrings("build_protocol", field(value, "parsing_basis").string);
    try std.testing.expect(!field(value, "ok").bool);
    try std.testing.expectEqual(@as(i64, 1), field(field(value, "summary"), "compiler_error_count").integer);
    try std.testing.expectEqual(@as(i64, 1), field(field(value, "compiler"), "error_count").integer);
    try std.testing.expect(std.mem.startsWith(u8, field(value, "diagnostics_text").string, "src/main.zig:9:16: error: no field named 'y' in struct 'main.Point'\n"));
    var found = false;
    for (field(field(value, "build_protocol"), "steps").array.items) |step| {
        const diagnostics = field(step, "diagnostics").array.items;
        if (diagnostics.len == 0) continue;
        found = true;
        try std.testing.expectEqualStrings("failure", field(step, "status").string);
        const diagnostic = diagnostics[0];
        try std.testing.expectEqualStrings("src/main.zig", field(diagnostic, "path").string);
        try std.testing.expectEqual(@as(i64, 9), field(diagnostic, "line").integer);
        try std.testing.expectEqual(@as(i64, 16), field(diagnostic, "column").integer);
        try std.testing.expectEqualStrings("struct declared here", field(field(diagnostic, "notes").array.items[0], "message").string);
        try std.testing.expectEqualStrings("main", field(field(diagnostic, "reference_trace").array.items[0], "decl").string);
    }
    try std.testing.expect(found);
    try std.testing.expectEqualSlices(u8, note_client, h.sessions.session(0).writes.items);
    // The reported command is the one a person runs; `--listen=-` is only
    // meaningful to a protocol client and stays in protocol_argv.
    try expectWords(&.{ "zig", "build", "install" }, field(value, "argv"));
    try expectWords(&.{ "zig", "build", "--listen=-" }, field(value, "protocol_argv"));
    try std.testing.expectEqualStrings("zig build install", field(field(value, "compiler"), "next_command").string);
    try std.testing.expectEqualStrings("zig build install", field(field(value, "tests"), "rerun_commands").array.items[0].string);
}

fn expectWords(expected: []const []const u8, actual: std.json.Value) !void {
    try std.testing.expectEqual(expected.len, actual.array.items.len);
    for (expected, actual.array.items) |word, item| try std.testing.expectEqualStrings(word, item.string);
}

test "a failing unit test falls back to stderr parsing and keeps the step events" {
    var h = Harness.init("0.17.1");
    defer h.deinit();
    try h.expectConfiguration(&.{}, init_configuration, test_fail_path);
    try h.sessions.expectSession(.{ .argv = &.{ "zig", "build", "--listen=-" }, .stdout = test_fail_server });
    try h.expectStderrRun(&.{"test"}, .{
        .exit_code = 1,
        .term = .{ .exited = 1 },
        .stderr = "error: 'root.test.zigars expects a failure' failed: expected 1, found 2\nerror: 1 of 2 tests failed\n",
    });

    const value = try h.run(&.{"test"});
    try h.verify();
    try std.testing.expectEqualStrings("executed_command", field(value, "parsing_basis").string);
    try std.testing.expect(!field(value, "ok").bool);
    const section = field(value, "build_protocol");
    try std.testing.expectEqualStrings("fallback", field(section, "status").string);
    try std.testing.expectEqualStrings("step_failed_without_error_bundle", field(section, "reason_code").string);
    try std.testing.expect(field(section, "build_completed").bool);
    try std.testing.expectEqual(@as(i64, 5), field(section, "steps_completed").integer);
    // The session still ended with `exit` and was waited for.
    try std.testing.expect(h.sessions.session(0).finished);
    try std.testing.expectEqualSlices(u8, test_fail_client, h.sessions.session(0).writes.items);
}

test "a build.zig that does not parse is reported from the configuration failure" {
    var h = Harness.init("0.17.1");
    defer h.deinit();
    try h.commands.expectRun(.{
        .argv = &.{ "zig", "build", "--print-configuration" },
        .cwd = "/workspace",
        .timeout_ms = timeout_ms,
        .max_stdout_bytes = build_protocol_events.max_configuration_bytes,
        .max_stderr_bytes = build_protocol_events.max_stderr_bytes,
        .provenance = protocol_provenance,
    }, .{ .exit_code = 1, .term = .{ .exited = 1 }, .stderr = "build.zig:10:20: error: expected expression, found ';'\n" });
    try h.sessions.expectSession(.{ .argv = &.{ "zig", "build", "--listen=-" }, .stdout = parse_error_server, .exit_code = 1, .stderr = "error: (zig build system) TODO stay running\n" });

    const value = try h.run(&.{"install"});
    try h.verify();
    try std.testing.expectEqualStrings("build_protocol", field(value, "parsing_basis").string);
    try std.testing.expect(!field(value, "ok").bool);
    const section = field(value, "build_protocol");
    try std.testing.expect(field(section, "configuration_failed").bool);
    try std.testing.expectEqual(@as(i64, 1), field(section, "session_exit_code").integer);
    const diagnostic = field(section, "configuration_diagnostics").array.items[0];
    try std.testing.expectEqualStrings("build.zig:10:20: error: expected expression, found ';'", field(diagnostic, "raw").string);
    try std.testing.expectEqualStrings("    const broken = ;", field(diagnostic, "source_line").string);
    // Nothing was requested from a session that never configured.
    try std.testing.expectEqual(@as(usize, 0), h.sessions.session(0).writes.items.len);
}

test "zig 0.16, unsupported args, and no step keep the stderr path" {
    {
        var h = Harness.init("0.16.0");
        defer h.deinit();
        try h.expectStderrRun(&.{"test"}, .{});
        const value = try h.run(&.{"test"});
        try h.verify();
        try std.testing.expectEqualStrings("executed_command", field(value, "parsing_basis").string);
        try std.testing.expectEqualStrings("zig_without_build_protocol", field(field(value, "build_protocol"), "reason_code").string);
    }
    {
        var h = Harness.init("0.17.1");
        defer h.deinit();
        try h.expectStderrRun(&.{ "test", "--summary", "all" }, .{});
        const value = try h.run(&.{ "test", "--summary", "all" });
        try h.verify();
        try std.testing.expectEqualStrings("unsupported_args", field(field(value, "build_protocol"), "reason_code").string);
    }
    {
        var h = Harness.init("0.17.1");
        defer h.deinit();
        try h.expectStderrRun(&.{}, .{});
        const value = try h.run(&.{});
        try h.verify();
        try std.testing.expectEqualStrings("no_step", field(field(value, "build_protocol"), "reason_code").string);
    }
    {
        var h = Harness.init(null);
        defer h.deinit();
        try h.expectStderrRun(&.{"test"}, .{});
        const value = try h.run(&.{"test"});
        try h.verify();
        try std.testing.expectEqualStrings("zig_version_unknown", field(field(value, "build_protocol"), "reason_code").string);
    }
}

test "-D options reach both configuration reads and the session" {
    var h = Harness.init("0.17.1");
    defer h.deinit();
    try h.expectConfiguration(&.{"-Doptimize=ReleaseFast"}, init_configuration, init_path);
    try h.sessions.expectSession(.{ .argv = &.{ "zig", "build", "--listen=-", "-Doptimize=ReleaseFast" }, .stdout = init_test_server });
    const value = try h.run(&.{ "-Doptimize=ReleaseFast", "test" });
    try h.verify();
    try std.testing.expectEqualStrings("used", field(field(value, "build_protocol"), "status").string);
    try expectWords(&.{ "zig", "build", "-Doptimize=ReleaseFast", "test" }, field(value, "argv"));
    try expectWords(&.{ "zig", "build", "--listen=-", "-Doptimize=ReleaseFast" }, field(value, "protocol_argv"));
}

test "an unknown step, another handshake version, or a changed configuration falls back" {
    {
        var h = Harness.init("0.17.1");
        defer h.deinit();
        try h.expectConfiguration(&.{}, init_configuration, init_path);
        try h.expectStderrRun(&.{"nope"}, .{ .exit_code = 1, .term = .{ .exited = 1 }, .stderr = "error: no step named 'nope'\n" });
        const value = try h.run(&.{"nope"});
        try h.verify();
        try std.testing.expectEqualStrings("unknown_step", field(field(value, "build_protocol"), "reason_code").string);
    }
    {
        var h = Harness.init("0.17.1");
        defer h.deinit();
        try h.expectConfiguration(&.{}, init_configuration, init_path);
        // A handshake that announces protocol version 2.
        const handshake = "\x00\x00\x00\x80\x08\x00\x00\x00\x02\x00\x00\x00\x01\x00\x00\x00";
        try h.sessions.expectSession(.{ .argv = &.{ "zig", "build", "--listen=-" }, .stdout = handshake });
        try h.expectStderrRun(&.{"test"}, .{});
        const value = try h.run(&.{"test"});
        try h.verify();
        const section = field(value, "build_protocol");
        try std.testing.expectEqualStrings("handshake_version", field(section, "reason_code").string);
        try std.testing.expectEqual(@as(i64, 2), field(section, "handshake_version").integer);
        try std.testing.expect(!h.sessions.session(0).finished and h.sessions.session(0).released);
    }
    {
        var h = Harness.init("0.17.1");
        defer h.deinit();
        try h.expectConfiguration(&.{}, init_configuration, ".zig-cache/c/00000000000000000000000000000000");
        try h.sessions.expectSession(.{ .argv = &.{ "zig", "build", "--listen=-" }, .stdout = init_test_server });
        try h.expectStderrRun(&.{"test"}, .{});
        const value = try h.run(&.{"test"});
        try h.verify();
        try std.testing.expectEqualStrings("configuration_changed", field(field(value, "build_protocol"), "reason_code").string);
        // No step was requested from a session that loaded another configuration.
        try std.testing.expectEqual(@as(usize, 0), h.sessions.session(0).writes.items.len);
    }
}

test "a session that times out is reported without a re-run" {
    var h = Harness.init("0.17.1");
    defer h.deinit();
    try h.expectConfiguration(&.{}, init_configuration, init_path);
    try h.sessions.expectSession(.{ .argv = &.{ "zig", "build", "--listen=-" }, .stdout = init_test_server, .read_error_at = 100, .read_error = error.Timeout });
    const value = try h.run(&.{"test"});
    try h.verify();
    try std.testing.expect(!field(value, "ok").bool);
    try std.testing.expectEqualStrings("timeout", field(value, "error_kind").string);
    try std.testing.expectEqualStrings("error", field(field(value, "build_protocol"), "status").string);
}

/// Queues the monotonic clock readings `commandEventsValue` takes, in order.
fn pushClock(h: *Harness, readings: []const u64) !void {
    for (readings) |ms| try h.clock.pushInstant(.{ .unix_ms = 0, .monotonic_ms = ms });
}

/// A configuration read with an explicit timeout.
fn expectConfigurationRead(h: *Harness, flag: []const u8, max_stdout: usize, timeout: u64, result: ports.CommandResult) !void {
    try h.commands.expectRun(.{
        .argv = try h.argv(&.{ "zig", "build" }, &.{flag}),
        .cwd = "/workspace",
        .timeout_ms = timeout,
        .max_stdout_bytes = max_stdout,
        .max_stderr_bytes = build_protocol_events.max_stderr_bytes,
        .provenance = protocol_provenance,
    }, result);
}

test "the configuration reads, the session, and a stderr fallback share one timeout" {
    var h = Harness.init("0.17.1");
    defer h.deinit();
    // Readings: the start, then one before each process. Each process gets
    // what is left of the 4000 ms: 4000, 2500, 2000, then 400.
    try pushClock(&h, &.{ 1_000, 1_000, 2_500, 3_000, 4_600 });
    try expectConfigurationRead(&h, "--print-configuration", build_protocol_events.max_configuration_bytes, 4_000, .{ .stdout = init_configuration });
    try expectConfigurationRead(&h, "--print-configuration-path", 4096, 2_500, .{ .stdout = test_fail_path ++ "\n" });
    try h.sessions.expectSession(.{ .argv = &.{ "zig", "build", "--listen=-" }, .stdout = test_fail_server, .timeout_ms = 2_000 });
    try h.commands.expectRun(.{
        .argv = &.{ "zig", "build", "test" },
        .cwd = "/workspace",
        .timeout_ms = 400,
        .max_stdout_bytes = validation_workflows.command_output_limit,
        .max_stderr_bytes = validation_workflows.command_output_limit,
        .provenance = "zig_build_events",
    }, .{ .exit_code = 1, .term = .{ .exited = 1 }, .stderr = "error: 1 of 2 tests failed\n" });

    const value = try h.run(&.{"test"});
    try h.verify();
    try h.clock.verify();
    try std.testing.expectEqualStrings("executed_command", field(value, "parsing_basis").string);
    try std.testing.expectEqualStrings("step_failed_without_error_bundle", field(field(value, "build_protocol"), "reason_code").string);
}

test "a spent timeout starts no further process" {
    {
        // Spent before the second configuration read: the protocol falls
        // back, and the stderr run is reported as timed out, not started.
        var h = Harness.init("0.17.1");
        defer h.deinit();
        try pushClock(&h, &.{ 1_000, 1_000, 5_000, 5_000 });
        try expectConfigurationRead(&h, "--print-configuration", build_protocol_events.max_configuration_bytes, 4_000, .{ .stdout = init_configuration });
        const value = try h.run(&.{"test"});
        try h.verify();
        try h.clock.verify();
        try std.testing.expect(!field(value, "ok").bool);
        try std.testing.expectEqualStrings("timeout", field(value, "error_kind").string);
        try std.testing.expectEqualStrings("configuration_path_unavailable", field(field(value, "build_protocol"), "reason_code").string);
    }
    {
        // Spent by the configuration reads: no session starts.
        var h = Harness.init("0.17.1");
        defer h.deinit();
        try pushClock(&h, &.{ 1_000, 1_000, 2_000, 5_000 });
        try expectConfigurationRead(&h, "--print-configuration", build_protocol_events.max_configuration_bytes, 4_000, .{ .stdout = init_configuration });
        try expectConfigurationRead(&h, "--print-configuration-path", 4096, 3_000, .{ .stdout = init_path ++ "\n" });
        const value = try h.run(&.{"test"});
        try h.verify();
        try h.clock.verify();
        try std.testing.expectEqualStrings("timeout", field(value, "error_kind").string);
        const section = field(value, "build_protocol");
        try std.testing.expectEqualStrings("error", field(section, "status").string);
        try std.testing.expectEqualStrings("Timeout", field(section, "reason_code").string);
    }
}

test "only step names and -D options are planned for the protocol" {
    const allocator = std.testing.allocator;
    const plan = (try build_protocol_events.planFromArgs(allocator, &.{ "install", "-Dtarget=x86_64-linux", "test" })).?;
    defer allocator.free(plan.steps);
    defer allocator.free(plan.options);
    try std.testing.expectEqual(@as(usize, 2), plan.steps.len);
    try std.testing.expectEqualStrings("-Dtarget=x86_64-linux", plan.options[0]);
    for ([_][]const u8{ "--summary", "-j4", "-D", "--", "-freference-trace", "" }) |arg| {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        try std.testing.expect(try build_protocol_events.planFromArgs(arena.allocator(), &.{ "test", arg }) == null);
    }
    try std.testing.expect(build_protocol_events.applies(.{ .command = "build", .timeout_ms = 1, .kind = .build }));
    try std.testing.expect(!build_protocol_events.applies(.{ .command = "build-test", .timeout_ms = 1, .kind = .build }));
    try std.testing.expect(!build_protocol_events.applies(.{ .timeout_ms = 1, .kind = .build }));
    try std.testing.expect(!build_protocol_events.applies(.{ .text = "x", .command = "build", .timeout_ms = 1, .kind = .build }));
}

test "a build runner that stops before the build completes falls back" {
    var h = Harness.init("0.17.1");
    defer h.deinit();
    // A rejected -D option fails the configuration read, and the session
    // exits after its handshake without configuring.
    try h.commands.expectRun(.{
        .argv = &.{ "zig", "build", "--print-configuration", "-Dbogus=1" },
        .cwd = "/workspace",
        .timeout_ms = timeout_ms,
        .max_stdout_bytes = build_protocol_events.max_configuration_bytes,
        .max_stderr_bytes = build_protocol_events.max_stderr_bytes,
        .provenance = protocol_provenance,
    }, .{ .exit_code = 1, .term = .{ .exited = 1 }, .stderr = "error: invalid option: -Dbogus\n" });
    const handshake = "\x00\x00\x00\x80\x08\x00\x00\x00\x01\x00\x00\x00\x01\x00\x00\x00";
    try h.sessions.expectSession(.{ .argv = &.{ "zig", "build", "--listen=-", "-Dbogus=1" }, .stdout = handshake, .exit_code = 1 });
    try h.expectStderrRun(&.{ "-Dbogus=1", "install" }, .{ .exit_code = 1, .term = .{ .exited = 1 }, .stderr = "error: invalid option: -Dbogus\n" });
    const value = try h.run(&.{ "-Dbogus=1", "install" });
    try h.verify();
    try std.testing.expectEqualStrings("executed_command", field(value, "parsing_basis").string);
    try std.testing.expectEqualStrings("session_ended", field(field(value, "build_protocol"), "reason_code").string);
}
