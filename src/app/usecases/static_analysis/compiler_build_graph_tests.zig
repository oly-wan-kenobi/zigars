//! Pins the compiler-backed build graph: Zig 0.17+ projects run exactly
//! `zig build --print-configuration` in the workspace root and report the
//! resolved steps, artifacts, tests, and options; older, unknown, or failing
//! toolchains fall back to the heuristic scan and say why, and
//! `source=heuristic` never runs the build script.
const std = @import("std");

const app_context = @import("../../context.zig");
const ports = @import("../../ports.zig");
const compiler_build_graph = @import("compiler_build_graph.zig");
const project_values = @import("project_values.zig");
const command_runner_fake = @import("../../../testing/fakes/command_runner.zig");
const toolchain_version_fake = @import("../../../testing/fakes/toolchain_version.zig");
const workspace_store_fake = @import("../../../testing/fakes/workspace_store.zig");
const workspace_scanner_fake = @import("../../../testing/fakes/workspace_scanner.zig");

const fixture_017 = @embedFile("../../../domain/zig/fixtures/build_configuration_017.fixture");

const build_zig =
    \\const target = b.standardTargetOptions(.{});
    \\const optimize = b.standardOptimizeOption(.{});
    \\const enable_tracing = b.option(bool, "tracing", "Enable tracing support") orelse false;
    \\const legacy = b.option(bool, "legacy", "Only declared under a condition") orelse false;
    \\const mod = b.addModule("rich", .{ .root_source_file = b.path("src/root.zig") });
    \\const run_step = b.step("run", "Run the app");
    \\
;
const build_zon =
    \\.{ .dependencies = .{ .helper = .{ .path = "deps/helper" } } }
;

/// Fakes shared by one test.
const Harness = struct {
    store: workspace_store_fake.FakeWorkspaceStore,
    scanner: workspace_scanner_fake.FakeWorkspaceScanner,
    runner: command_runner_fake.FakeCommandRunner,
    version: toolchain_version_fake.FakeToolchainVersion,

    fn init(version: ?[]const u8) Harness {
        return .{
            .store = workspace_store_fake.FakeWorkspaceStore.init(std.testing.allocator),
            .scanner = workspace_scanner_fake.FakeWorkspaceScanner.init(std.testing.allocator),
            .runner = command_runner_fake.FakeCommandRunner.init(std.testing.allocator),
            .version = .{ .version = version },
        };
    }

    fn deinit(self: *Harness) void {
        self.store.deinit();
        self.scanner.deinit();
        self.runner.deinit();
    }

    fn context(self: *Harness) app_context.StaticAnalysisContext {
        return .{
            .workspace = .{ .root = "/workspace", .cache_root = "/workspace/.zigars-cache" },
            .tool_paths = .{ .zig = "/opt/zig/zig" },
            .timeouts = .{ .command_ms = 300_000 },
            .command_runner = self.runner.port(),
            .workspace_store = self.store.port(),
            .workspace_scanner = self.scanner.port(),
            .toolchain_version = self.version.port(),
        };
    }

    fn expectGraphReads(self: *Harness) !void {
        try self.store.expectRead(.{ .path = "build.zig", .max_bytes = project_values.default_build_read_limit, .provenance = "static_analysis.build_graph" }, build_zig);
        try self.store.expectRead(.{ .path = "build.zig.zon", .max_bytes = project_values.default_build_read_limit, .provenance = "static_analysis.build_graph" }, build_zon);
    }

    fn expectConfigure(self: *Harness, timeout_ms: u64, result: ports.CommandResult) !void {
        try self.runner.expectRun(.{
            .argv = &.{ "/opt/zig/zig", "build", "--print-configuration" },
            .cwd = "/workspace",
            .timeout_ms = timeout_ms,
            .max_stdout_bytes = compiler_build_graph.max_configuration_bytes,
            .max_stderr_bytes = compiler_build_graph.max_configure_stderr_bytes,
            .provenance = compiler_build_graph.provenance,
        }, result);
    }

    fn verify(self: *Harness) !void {
        try self.store.verify();
        try self.runner.verify();
    }
};

fn field(value: std.json.Value, name: []const u8) std.json.Value {
    return value.object.get(name).?;
}

fn names(items: []const std.json.Value, key: []const u8, out: *[16][]const u8) []const []const u8 {
    var count: usize = 0;
    for (items) |item| {
        out[count] = item.object.get(key).?.string;
        count += 1;
    }
    return out[0..count];
}

fn expectStrings(expected: []const []const u8, actual: std.json.Value) !void {
    try std.testing.expectEqual(expected.len, actual.array.items.len);
    for (expected, actual.array.items) |want, got| try std.testing.expectEqualStrings(want, got.string);
}

test "Zig 0.17 build graph is compiler-backed and runs the fixed configure argv" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var h = Harness.init("0.17.1");
    defer h.deinit();
    try h.expectGraphReads();
    try h.expectConfigure(300_000, .{ .stdout = fixture_017, .duration_ms = 42 });

    const value = try compiler_build_graph.graphValue(arena.allocator(), h.context(), .{});
    try h.verify();
    try std.testing.expectEqualStrings("compiler_backed", field(value, "evidence_source").string);
    const probe = field(value, "compiler_probe");
    try std.testing.expectEqualStrings("used", field(probe, "status").string);
    try std.testing.expectEqualStrings("0.17.1", field(probe, "project_zig_version").string);
    try std.testing.expectEqualStrings("supported", field(probe, "print_configuration_support").string);
    try std.testing.expect(field(probe, "executed_build_script").bool);
    try std.testing.expectEqual(@as(i64, 0), field(probe, "exit_code").integer);
    try std.testing.expectEqual(@as(usize, 1), h.version.probe_calls);

    const config = field(value, "build_configuration");
    try std.testing.expectEqualStrings("install", field(config, "default_step").string);
    try std.testing.expectEqual(@as(i64, 18), field(config, "step_count").integer);
    try std.testing.expect(!field(config, "steps_truncated").bool);
    var buf: [16][]const u8 = undefined;
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "install", "uninstall", "run", "test", "docs", "fmt", "check" }), names(field(config, "top_level_steps").array.items, "name", &buf));
    const run_step = field(config, "top_level_steps").array.items[2];
    try std.testing.expectEqualStrings("Run the app", field(run_step, "description").string);
    try std.testing.expectEqualStrings("zig build run", field(run_step, "command").string);
    try expectStrings(&.{"run exe rich"}, field(run_step, "depends_on"));
    try std.testing.expect(field(field(config, "top_level_steps").array.items[0], "default").bool);

    const artifacts = field(config, "artifacts").array.items;
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "rich", "richlib", "helperlib" }), names(artifacts, "name", &buf));
    try std.testing.expectEqualStrings("exe", field(artifacts[0], "kind").string);
    try std.testing.expect(field(artifacts[0], "installed").bool);
    try std.testing.expectEqualStrings("install rich", field(artifacts[0], "install_step").string);
    try expectStrings(&.{ "install", "run", "check" }, field(artifacts[0], "top_level_steps"));
    try std.testing.expectEqualStrings("dependency", field(artifacts[2], "owner").string);
    try std.testing.expectEqual(@as(i64, 121), field(artifacts[2], "owner_package").integer);

    const tests = field(config, "tests").array.items;
    try std.testing.expectEqual(@as(usize, 1), tests.len);
    try expectStrings(&.{"run test"}, field(tests[0], "run_steps"));
    try expectStrings(&.{"test"}, field(tests[0], "top_level_steps"));

    try std.testing.expectEqual(@as(usize, 9), field(config, "options").array.items.len);
    try std.testing.expectEqual(@as(usize, 18), field(config, "steps").array.items.len);
    // The heuristic build-file summary stays available for line references.
    try std.testing.expect(field(value, "build_zig") == .object);
    try expectStrings(&.{ "build_zig", "build_zig_zon" }, field(value, "heuristic_fields"));
}

test "Zig 0.17 build targets list resolved steps, artifacts, tests, and commands" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var h = Harness.init("0.17.1");
    defer h.deinit();
    try h.expectGraphReads();
    try h.expectConfigure(5_000, .{ .stdout = fixture_017 });

    const value = try compiler_build_graph.targetsValue(arena.allocator(), h.context(), .{ .timeout_ms = 5_000 });
    try h.verify();
    try std.testing.expectEqualStrings("compiler_backed", field(value, "evidence_source").string);
    try std.testing.expectEqualStrings("install", field(value, "default_step").string);
    var buf: [16][]const u8 = undefined;
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "install", "uninstall", "run", "test", "docs", "fmt", "check" }), names(field(value, "steps").array.items, "name", &buf));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "rich", "richlib", "helperlib" }), names(field(value, "artifacts").array.items, "name", &buf));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"test"}), names(field(value, "tests").array.items, "name", &buf));
    const commands = field(value, "commands").array.items;
    try std.testing.expectEqualStrings("zig build", field(commands[0], "command").string);
    try std.testing.expectEqualStrings("install", field(commands[0], "name").string);
    try std.testing.expectEqualStrings("zig build test", field(commands[4], "command").string);
    try std.testing.expectEqualStrings("Run tests", field(commands[4], "description").string);
    // Modules are not in the printed configuration; they stay heuristic.
    try std.testing.expect(field(value, "modules").array.items.len >= 1);
    try expectStrings(&.{ "modules", "named_artifacts" }, field(value, "heuristic_fields"));
}

test "Zig 0.17 build options come from the configuration with line references" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var h = Harness.init("0.17.1");
    defer h.deinit();
    try h.store.expectRead(.{ .path = "build.zig", .max_bytes = project_values.default_build_read_limit, .provenance = "static_analysis.build_options" }, build_zig);
    try h.expectConfigure(300_000, .{ .stdout = fixture_017 });

    const value = try compiler_build_graph.optionsValue(arena.allocator(), h.context(), .{});
    try h.verify();
    try std.testing.expectEqualStrings("compiler_backed", field(value, "evidence_source").string);
    const options = field(value, "options").array.items;
    try std.testing.expectEqual(@as(usize, 9), options.len);
    try std.testing.expectEqual(@as(i64, 9), field(value, "option_count").integer);
    const tracing = options[5];
    try std.testing.expectEqualStrings("tracing", field(tracing, "name").string);
    try std.testing.expectEqualStrings("-Dtracing=<value>", field(tracing, "flag").string);
    try std.testing.expectEqualStrings("bool", field(tracing, "type").string);
    try std.testing.expectEqualStrings("Enable tracing support", field(tracing, "description").string);
    try std.testing.expect(!field(tracing, "standard").bool);
    try std.testing.expectEqual(@as(i64, 3), field(tracing, "line").integer);
    try std.testing.expect(field(options[0], "standard").bool);
    // Declared in build.zig text but not registered by this configure run.
    const unregistered = field(value, "unregistered_scanned_options").array.items;
    try std.testing.expectEqual(@as(usize, 1), unregistered.len);
    try std.testing.expectEqualStrings("legacy", field(unregistered[0], "name").string);
    try expectStrings(&.{ "zig build --help", "zig build -Dtarget=<triple>", "zig build -Doptimize=debug|safe|fast|small" }, field(value, "commands"));
}

test "Zig 0.16 projects fall back to the heuristic scan without running build.zig" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var h = Harness.init("0.16.0");
    defer h.deinit();
    try h.expectGraphReads();

    const value = try compiler_build_graph.graphValue(arena.allocator(), h.context(), .{});
    try h.verify();
    try std.testing.expectEqual(@as(usize, 0), h.runner.calls().len);
    try std.testing.expectEqualStrings("heuristic", field(value, "evidence_source").string);
    const probe = field(value, "compiler_probe");
    try std.testing.expectEqualStrings("skipped", field(probe, "status").string);
    try std.testing.expectEqualStrings("too_old", field(probe, "print_configuration_support").string);
    try std.testing.expect(!field(probe, "executed_build_script").bool);
    try std.testing.expect(std.mem.indexOf(u8, field(probe, "reason").string, "Zig 0.16.0 predates") != null);
    try std.testing.expect(std.mem.indexOf(u8, field(value, "evidence_note").string, "build.zig was not executed") != null);
    try std.testing.expect(value.object.get("build_configuration") == null);
    try std.testing.expect(field(value, "build_zig") == .object);
}

test "source=heuristic never probes the toolchain or runs build.zig" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var h = Harness.init("0.17.1");
    defer h.deinit();
    try h.expectGraphReads();

    const value = try compiler_build_graph.targetsValue(arena.allocator(), h.context(), .{ .source = .heuristic });
    try h.verify();
    try std.testing.expectEqual(@as(usize, 0), h.runner.calls().len);
    try std.testing.expectEqual(@as(usize, 0), h.version.probe_calls);
    try std.testing.expectEqualStrings("heuristic", field(value, "evidence_source").string);
    try std.testing.expectEqualStrings("not_checked", field(field(value, "compiler_probe"), "version_lookup").string);
    // Heuristic targets keep their line-scan shape.
    try std.testing.expect(field(value, "steps").array.items[0].object.get("line") != null);
}

test "a failing configure run falls back and reports the stderr excerpt" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var h = Harness.init("0.17.1");
    defer h.deinit();
    try h.expectGraphReads();
    try h.expectConfigure(300_000, .{
        .exit_code = 1,
        .term = .{ .exited = 1 },
        .stderr = "build.zig:40:48: error: expected type 'Build.LazyPath', found '*const [3:0]u8'\n",
    });

    const value = try compiler_build_graph.graphValue(arena.allocator(), h.context(), .{});
    try h.verify();
    try std.testing.expectEqualStrings("heuristic", field(value, "evidence_source").string);
    const probe = field(value, "compiler_probe");
    try std.testing.expectEqualStrings("failed", field(probe, "status").string);
    try std.testing.expectEqual(@as(i64, 1), field(probe, "exit_code").integer);
    try std.testing.expect(field(probe, "executed_build_script").bool);
    try std.testing.expect(std.mem.indexOf(u8, field(probe, "stderr_excerpt").string, "expected type 'Build.LazyPath'") != null);
    try std.testing.expect(std.mem.indexOf(u8, field(probe, "reason").string, "exited with code 1") != null);
    // build.zig was handed to zig build, so the note must not claim it never ran.
    const note = field(value, "evidence_note").string;
    try std.testing.expect(std.mem.indexOf(u8, note, "may have executed") != null);
    try std.testing.expect(std.mem.indexOf(u8, note, "not executed") == null);
    try std.testing.expect(std.mem.indexOf(u8, note, "not evaluated") == null);
}

test "evidence notes follow the probe outcome" {
    const used: compiler_build_graph.Probe = .{ .status = .used, .reason = "", .executed_build_script = true, .configuration = .{} };
    try std.testing.expect(std.mem.indexOf(u8, compiler_build_graph.evidenceNote(used), "which executed the project's build.zig") != null);
    const skipped: compiler_build_graph.Probe = .{ .status = .skipped, .reason = "" };
    try std.testing.expect(std.mem.indexOf(u8, compiler_build_graph.evidenceNote(skipped), "build.zig was not executed") != null);
    // Every failure after the run started (exit, timeout, output limit,
    // unreadable output) keeps executed_build_script and the hedged note.
    const failed: compiler_build_graph.Probe = .{ .status = .failed, .reason = "", .executed_build_script = true, .timed_out = true };
    try std.testing.expect(std.mem.indexOf(u8, compiler_build_graph.evidenceNote(failed), "may have executed") != null);
}

test "timeouts, output limits, and unreadable output fall back" {
    const Case = struct { result: ?ports.CommandResult, err: ?ports.PortError, reason: []const u8, timed_out: bool };
    const cases = [_]Case{
        .{ .result = null, .err = error.Timeout, .reason = "timed out", .timed_out = true },
        .{ .result = null, .err = error.FileNotFound, .reason = "could not run: FileNotFound", .timed_out = false },
        .{ .result = .{ .stdout = ".{ .steps = .{", .stdout_truncated = true }, .err = null, .reason = "exceeded the output limit", .timed_out = false },
        .{ .result = .{ .stdout = "not zon at all" }, .err = null, .reason = "could not read (InvalidZon)", .timed_out = false },
        .{ .result = .{ .stdout = ".{ .default_step = 0 }" }, .err = null, .reason = "could not read (UnexpectedShape)", .timed_out = false },
        .{ .result = .{ .term = .signal }, .err = null, .reason = "ended by signal", .timed_out = false },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var h = Harness.init("0.17.1");
        defer h.deinit();
        try h.expectGraphReads();
        if (case.err) |err| {
            try h.runner.expectRunError(.{
                .argv = &.{ "/opt/zig/zig", "build", "--print-configuration" },
                .cwd = "/workspace",
                .timeout_ms = 300_000,
                .max_stdout_bytes = compiler_build_graph.max_configuration_bytes,
                .max_stderr_bytes = compiler_build_graph.max_configure_stderr_bytes,
                .provenance = compiler_build_graph.provenance,
            }, err);
        } else try h.expectConfigure(300_000, case.result.?);

        const value = try compiler_build_graph.graphValue(arena.allocator(), h.context(), .{});
        try h.verify();
        const probe = field(value, "compiler_probe");
        try std.testing.expectEqualStrings("heuristic", field(value, "evidence_source").string);
        try std.testing.expectEqualStrings("failed", field(probe, "status").string);
        try std.testing.expectEqual(case.timed_out, field(probe, "timed_out").bool);
        try std.testing.expect(std.mem.indexOf(u8, field(probe, "reason").string, case.reason) != null);
    }
}

test "unknown versions, missing runners, and missing build.zig skip the probe" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    {
        var h = Harness.init(null);
        defer h.deinit();
        h.version.unavailable_reason = "FileNotFound";
        const probe = try compiler_build_graph.probe(allocator, h.context(), .{}, true);
        try std.testing.expectEqual(compiler_build_graph.ProbeStatus.skipped, probe.status);
        try std.testing.expectEqualStrings("unavailable", probe.version_lookup);
        try std.testing.expect(std.mem.indexOf(u8, probe.reason, "unknown (lookup unavailable: FileNotFound)") != null);
        try std.testing.expectEqual(@as(usize, 0), h.runner.calls().len);
    }
    {
        var h = Harness.init("0.17.1");
        defer h.deinit();
        var context = h.context();
        context.command_runner = null;
        const probe = try compiler_build_graph.probe(allocator, context, .{}, true);
        try std.testing.expectEqual(compiler_build_graph.ProbeStatus.skipped, probe.status);
        try std.testing.expectEqual(@as(usize, 0), h.version.probe_calls);
    }
    {
        var h = Harness.init("0.17.1");
        defer h.deinit();
        try h.store.expectReadError(.{ .path = "build.zig", .max_bytes = project_values.default_build_read_limit, .provenance = "static_analysis.build_graph" }, error.FileNotFound);
        try h.store.expectReadError(.{ .path = "build.zig.zon", .max_bytes = project_values.default_build_read_limit, .provenance = "static_analysis.build_graph" }, error.FileNotFound);
        const value = try compiler_build_graph.graphValue(allocator, h.context(), .{});
        try h.verify();
        try std.testing.expectEqualStrings("heuristic", field(value, "evidence_source").string);
        try std.testing.expect(std.mem.indexOf(u8, field(field(value, "compiler_probe"), "reason").string, "no readable build.zig") != null);
        try std.testing.expectEqual(@as(usize, 0), h.runner.calls().len);
    }
}

test "source argument and step commands are parsed and quoted safely" {
    try std.testing.expectEqual(compiler_build_graph.Source.auto, compiler_build_graph.Source.parse("auto").?);
    try std.testing.expectEqual(compiler_build_graph.Source.heuristic, compiler_build_graph.Source.parse("heuristic").?);
    try std.testing.expect(compiler_build_graph.Source.parse("compiler") == null);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try std.testing.expectEqualStrings("zig build test", (try compiler_build_graph.stepCommand(allocator, "test")).?);
    try std.testing.expectEqualStrings("zig build run-e2e:fast", (try compiler_build_graph.stepCommand(allocator, "run-e2e:fast")).?);
    try std.testing.expectEqualStrings("zig build 'my step'", (try compiler_build_graph.stepCommand(allocator, "my step")).?);
    try std.testing.expectEqualStrings("zig build '$(x)'\\''y'", (try compiler_build_graph.stepCommand(allocator, "$(x)'y")).?);
    // The build runner reads a leading `-` as an option, so no command names
    // such a step (or an empty one).
    try std.testing.expect(try compiler_build_graph.stepCommand(allocator, "--prefix=/") == null);
    try std.testing.expect(try compiler_build_graph.stepCommand(allocator, "") == null);
}
