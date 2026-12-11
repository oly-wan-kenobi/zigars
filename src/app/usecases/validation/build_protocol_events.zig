//! `zig_build_events` for `command=build` with step names, answered over the
//! Zig 0.17 build server protocol (`zig build --listen=-`) instead of parsed
//! stderr. See docs/build-server-protocol.md.
//!
//! The run: read the configuration (`zig build --print-configuration`, ZON)
//! to turn step names into configuration step indices and to size the step
//! closure for progress; read `--print-configuration-path`; start the session
//! with the same `-D` options, check the handshake version and that the
//! session loaded that configuration, request the steps, and collect every
//! `bsp_step_started`/`bsp_step_completed` (with its error bundle and
//! generated files) until `bsp_build_completed`, reporting one progress step
//! per completion; then send `exit`.
//!
//! The stderr path stays in charge whenever the protocol cannot give the
//! whole answer, and the result says why in `build_protocol`: Zig 0.16 or an
//! unknown version, `args` other than step names and `-D` options, an unknown
//! step, another handshake version, a configuration that changed between the
//! reads, an unknown message, a malformed message, and a step that failed
//! without an error bundle (Zig 0.17.1 sends no test failure details or
//! run-step stderr). zigars adds `--listen=-` itself; callers can never pass
//! it (src/domain/zig/build_flags.zig rejects it in `args`).
const std = @import("std");

const app_context = @import("../../context.zig");
const ports = @import("../../ports.zig");
const build_configuration = @import("../../../domain/zig/build_configuration.zig");
const build_protocol = @import("../../../domain/zig/build_protocol.zig");
const project_values = @import("../static_analysis/project_values.zig");
const types = @import("project_intelligence/types.zig");

const Allocator = std.mem.Allocator;

/// Largest single protocol message read (an error bundle for a large build).
pub const max_message_bytes: usize = 16 * 1024 * 1024;
/// Largest configuration ZON read from `--print-configuration`.
pub const max_configuration_bytes: usize = 8 * 1024 * 1024;
/// Largest stderr kept from the configuration reads and the session.
pub const max_stderr_bytes: usize = 64 * 1024;
const provenance = "zig_build_events.build_protocol";

/// The caller's `timeout_ms` as one deadline for every process a protocol
/// run starts: the two configuration reads, the session, and the stderr run
/// after a fallback. Each process gets only what the earlier ones left, so
/// the whole call stays within `timeout_ms`. Without a clock reading each
/// process gets the whole timeout.
pub const Budget = struct {
    timeout_ms: u64,
    clock: ports.ClockAndIds,
    started_ms: ?u64 = null,

    /// Starts the budget at the current monotonic time.
    pub fn start(clock: ports.ClockAndIds, timeout_ms: i64) Budget {
        const total: u64 = @intCast(@max(1, timeout_ms));
        const instant = clock.now() catch return .{ .timeout_ms = total, .clock = clock };
        return .{ .timeout_ms = total, .clock = clock, .started_ms = instant.monotonic_ms };
    }

    /// Milliseconds left; 0 once the budget is spent.
    pub fn remaining(self: Budget) u64 {
        const started = self.started_ms orelse return self.timeout_ms;
        const instant = self.clock.now() catch return self.timeout_ms;
        return self.timeout_ms -| (instant.monotonic_ms -| started);
    }
};

/// What the protocol run produced for `zig_build_events`.
pub const Outcome = struct {
    /// The complete result when the protocol answered the build; null means
    /// the caller runs the stderr path.
    value: ?std.json.Value = null,
    /// The `build_protocol` object for the result (always set).
    section: std.json.Value,
};

/// True when the request is `command=build` (the scope of the protocol path).
pub fn applies(request: types.CommandEventsRequest) bool {
    if (request.text != null) return false;
    const command = request.command orelse return false;
    return std.mem.eql(u8, command, "build");
}

/// Step names and `-D` options from `args`.
pub const Plan = struct {
    steps: []const []const u8,
    options: []const []const u8,
};

/// Splits `args` into step names (words not starting with `-`) and `-D`
/// options. Null when anything else appears: other flags change how `zig
/// build` runs and keep the stderr path.
pub fn planFromArgs(allocator: Allocator, args: []const []const u8) Allocator.Error!?Plan {
    var steps: std.ArrayList([]const u8) = .empty;
    var options: std.ArrayList([]const u8) = .empty;
    for (args) |arg| {
        if (arg.len == 0) return null;
        if (arg[0] != '-') {
            try steps.append(allocator, arg);
        } else if (std.mem.startsWith(u8, arg, "-D") and arg.len > 2) {
            try options.append(allocator, arg);
        } else return null;
    }
    return .{ .steps = try steps.toOwnedSlice(allocator), .options = try options.toOwnedSlice(allocator) };
}

/// Runs the build over the protocol when it applies. `allocator` should be
/// the call's arena: the result borrows from what it allocates. Every
/// process takes its timeout from `budget`, which the caller also uses for a
/// stderr run after a fallback.
pub fn run(
    allocator: Allocator,
    context: app_context.ProjectIntelligenceContext,
    tool_name: []const u8,
    request: types.CommandEventsRequest,
    budget: Budget,
) Allocator.Error!Outcome {
    var report: Report = .{ .allocator = allocator };
    const interactive = context.interactive_process orelse return report.notAttempted("no_session_port", "This zigars runtime has no interactive process port.");
    const plan = try planFromArgs(allocator, request.extra_args) orelse
        return report.notAttempted("unsupported_args", "args holds more than step names and -D options; the build ran with stderr parsing.");
    if (plan.steps.len == 0) return report.notAttempted("no_step", "No step was named in args; the default step ran with stderr parsing.");
    report.requested = plan.steps;

    const version = try projectZigVersion(allocator, context);
    report.zig_version = version;
    switch (build_configuration.support(version)) {
        .supported => {},
        .too_old => return report.notAttempted("zig_without_build_protocol", "The project Zig predates the build server protocol (Zig 0.17); the build ran with stderr parsing."),
        .unknown => return report.notAttempted("zig_version_unknown", "The project Zig version is unknown; the build ran with stderr parsing."),
    }
    report.attempted = true;

    // Configuration: names to indices, and the path the session must load.
    var config: ?build_configuration.Configuration = null;
    var expected_path: ?[]const u8 = null;
    var configure_failed = false;
    const print = try configurationRead(allocator, context, budget, plan, build_configuration.print_flag, max_configuration_bytes);
    switch (print) {
        .output => |stdout| config = build_configuration.parse(allocator, stdout) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return report.fallback("configuration_unreadable", "zig build --print-configuration printed output zigars could not read."),
        },
        .failed => configure_failed = true,
        .unavailable => |err| return report.fallback("configuration_unavailable", try std.fmt.allocPrint(allocator, "zig build --print-configuration could not run ({s}).", .{@errorName(err)})),
    }
    if (config != null) {
        switch (try configurationRead(allocator, context, budget, plan, "--print-configuration-path", 4096)) {
            .output => |stdout| expected_path = std.mem.trim(u8, stdout, " \t\r\n"),
            else => return report.fallback("configuration_path_unavailable", "zig build --print-configuration-path did not answer."),
        }
    }
    var indices: []u32 = &.{};
    if (config) |cfg| {
        indices = try allocator.alloc(u32, plan.steps.len);
        for (plan.steps, indices) |name, *index| {
            index.* = topLevelIndex(cfg, name) orelse
                return report.fallback("unknown_step", try std.fmt.allocPrint(allocator, "No top-level step is named '{s}'; zig build reports it.", .{name}));
        }
        report.config = cfg;
        report.total = try closureSize(allocator, cfg, indices);
    }

    // The session, with the same -D options so it loads the same configuration.
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(allocator, &.{ context.tool_paths.zig, "build", build_protocol.listen_flag });
    try argv.appendSlice(allocator, plan.options);
    report.protocol_argv = argv.items;
    // What a person runs to get the same build: the caller's steps and -D
    // options in their order. `--listen=-` only makes sense to a protocol
    // client, so it stays in `protocol_argv`.
    var user_argv: std.ArrayList([]const u8) = .empty;
    try user_argv.appendSlice(allocator, &.{ context.tool_paths.zig, "build" });
    try user_argv.appendSlice(allocator, request.extra_args);
    report.argv = user_argv.items;
    const session_timeout_ms = budget.remaining();
    if (session_timeout_ms == 0) return report.sessionError(tool_name, error.Timeout, "The configuration reads spent the whole timeout_ms before the build server protocol session started.");
    const session = interactive.start(allocator, .{
        .argv = argv.items,
        .cwd = context.workspace.root,
        .timeout_ms = session_timeout_ms,
        .max_stderr_bytes = max_stderr_bytes,
        .provenance = provenance,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return report.fallback("session_unavailable", try std.fmt.allocPrint(allocator, "zig build --listen=- could not start ({s}).", .{@errorName(err)})),
    };
    defer session.deinit();
    report.drive(session, expected_path, indices, configure_failed) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Fallback => {
            // After `exit` the build runner stops on its own; otherwise
            // `deinit` terminates it.
            if (report.build_completed) report.collectExit(session);
            return report.finishFallback();
        },
        else => |e| return report.sessionError(tool_name, e, null),
    };
    report.collectExit(session);
    return report.complete(tool_name);
}

/// Configuration read outcome.
const ConfigurationRead = union(enum) {
    output: []const u8,
    /// `zig build` ran and failed (build.zig does not compile, for example).
    failed,
    unavailable: ports.PortError,
};

fn configurationRead(allocator: Allocator, context: app_context.ProjectIntelligenceContext, budget: Budget, plan: Plan, flag: []const u8, max_stdout: usize) Allocator.Error!ConfigurationRead {
    const timeout_ms = budget.remaining();
    if (timeout_ms == 0) return .{ .unavailable = error.Timeout };
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(allocator, &.{ context.tool_paths.zig, "build", flag });
    try argv.appendSlice(allocator, plan.options);
    const result = context.command_runner.run(allocator, .{
        .argv = argv.items,
        .cwd = context.workspace.root,
        .timeout_ms = timeout_ms,
        .max_stdout_bytes = max_stdout,
        .max_stderr_bytes = max_stderr_bytes,
        .provenance = provenance,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .unavailable = err },
    };
    if (result.timed_out or result.stdout_truncated) return .{ .unavailable = error.Timeout };
    if (result.effectiveTerm().failed()) return .failed;
    return .{ .output = result.stdout };
}

fn projectZigVersion(allocator: Allocator, context: app_context.ProjectIntelligenceContext) Allocator.Error!?[]const u8 {
    const probe = context.toolchain_version orelse return null;
    const answer = probe.zigVersion(allocator, .{ .mode = .probe, .provenance = provenance }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return if (answer.version) |value| try allocator.dupe(u8, value) else null;
}

fn topLevelIndex(config: build_configuration.Configuration, name: []const u8) ?u32 {
    for (config.top_level_steps) |top| {
        if (std.mem.eql(u8, top.name, name)) return top.step;
    }
    return null;
}

/// Number of steps the requested steps depend on, themselves included.
fn closureSize(allocator: Allocator, config: build_configuration.Configuration, roots: []const u32) Allocator.Error!u32 {
    const seen = try allocator.alloc(bool, config.steps.len);
    @memset(seen, false);
    for (roots) |root| try config.markReachable(allocator, root, seen);
    return @intCast(std.mem.count(bool, seen, &.{true}));
}

/// One step as the session reported it.
const StepRecord = struct {
    index: u32,
    started_order: ?u32 = null,
    completed_order: ?u32 = null,
    status: ?build_protocol.StepStatus = null,
    diagnostics: []const build_protocol.Diagnostic = &.{},
    compile_log: ?[]const u8 = null,
    generated_files: []const build_protocol.GeneratedFile = &.{},
};

const DriveError = Allocator.Error || ports.PortError || error{Fallback};

/// State of one protocol run, turned into the result at the end.
const Report = struct {
    allocator: Allocator,
    attempted: bool = false,
    status: []const u8 = "not_attempted",
    reason_code: []const u8 = "",
    reason: []const u8 = "",
    zig_version: ?[]const u8 = null,
    requested: []const []const u8 = &.{},
    /// The equivalent `zig build <steps> <-D...>` a person can run.
    argv: []const []const u8 = &.{},
    /// The `zig build --listen=- <-D...>` session zigars drove.
    protocol_argv: []const []const u8 = &.{},
    config: ?build_configuration.Configuration = null,
    total: u32 = 0,
    handshake_version: ?u32 = null,
    configuration_path: ?[]const u8 = null,
    configuration_failed: bool = false,
    configuration_diagnostics: []const build_protocol.Diagnostic = &.{},
    steps: std.ArrayList(StepRecord) = .empty,
    started: u32 = 0,
    completed: u32 = 0,
    build_completed: bool = false,
    stderr: []const u8 = "",
    exit_code: ?i64 = null,

    fn notAttempted(self: *Report, code: []const u8, reason: []const u8) Allocator.Error!Outcome {
        self.status = "not_attempted";
        self.reason_code = code;
        self.reason = reason;
        return .{ .section = try self.sectionValue() };
    }

    fn fallback(self: *Report, code: []const u8, reason: []const u8) Allocator.Error!Outcome {
        self.setFallback(code, reason);
        return self.finishFallback();
    }

    fn setFallback(self: *Report, code: []const u8, reason: []const u8) void {
        self.status = "fallback";
        self.reason_code = code;
        self.reason = reason;
    }

    fn finishFallback(self: *Report) Allocator.Error!Outcome {
        return .{ .section = try self.sectionValue() };
    }

    /// A session that timed out, was cancelled, or broke is reported like a
    /// failed command; nothing is re-run. `reason` replaces the default text.
    fn sessionError(self: *Report, tool_name: []const u8, err: ports.PortError, reason: ?[]const u8) Allocator.Error!Outcome {
        self.status = "error";
        self.reason_code = @errorName(err);
        self.reason = reason orelse try std.fmt.allocPrint(self.allocator, "The build server protocol session ended with {s}.", .{@errorName(err)});
        const section = try self.sectionValue();
        var obj = std.json.ObjectMap.empty;
        try obj.put(self.allocator, "kind", .{ .string = tool_name });
        try obj.put(self.allocator, "schema_version", .{ .integer = types.schema_version });
        try obj.put(self.allocator, "ok", .{ .bool = false });
        try obj.put(self.allocator, "argv", try stringArray(self.allocator, self.argv));
        try obj.put(self.allocator, "protocol_argv", try stringArray(self.allocator, self.protocol_argv));
        try obj.put(self.allocator, "parsing_basis", .{ .string = "build_protocol" });
        try obj.put(self.allocator, "events", .{ .array = std.json.Array.init(self.allocator) });
        try obj.put(self.allocator, "error_kind", .{ .string = errorKind(err) });
        try obj.put(self.allocator, "resolution", .{ .string = "Raise timeout_ms for a long build, or rerun without step names in args to use stderr parsing." });
        try obj.put(self.allocator, "build_protocol", section);
        return .{ .value = .{ .object = obj }, .section = section };
    }

    /// Reads the session until `bsp_build_completed` (or a configuration
    /// failure) and sends `exit`.
    fn drive(self: *Report, session: ports.InteractiveSession, expected_path: ?[]const u8, indices: []const u32, configure_failed: bool) DriveError!void {
        const handshake_message = try self.read(session);
        if (handshake_message.tag != .bsp_handshake) return self.bail("unexpected_message", "The session did not start with a handshake.");
        const handshake = build_protocol.decodeHandshake(handshake_message.body) catch return self.bail("malformed_message", "The handshake was malformed.");
        self.handshake_version = handshake.version;
        if (handshake.version != build_protocol.build_system_version) {
            return self.bail("handshake_version", try std.fmt.allocPrint(self.allocator, "The session speaks build protocol version {d}; zigars reads version {d}.", .{ handshake.version, build_protocol.build_system_version }));
        }

        const configured = try self.read(session);
        switch (configured.tag) {
            .bsp_configuration_failed => {
                const bundle = build_protocol.decodeConfigurationFailed(self.allocator, configured.body) catch return self.bail("malformed_message", "The configuration failure was malformed.");
                const decoded = build_protocol.diagnostics(self.allocator, bundle) catch return self.bail("malformed_message", "The configuration failure was malformed.");
                self.configuration_failed = true;
                self.configuration_diagnostics = decoded.items;
                return;
            },
            .bsp_configuration => self.configuration_path = configured.body,
            else => return self.bail("unexpected_message", "The session did not report its configuration."),
        }
        if (configure_failed or self.config == null) return self.bail("configuration_changed", "zig build --print-configuration failed, but the session configured the build.");
        if (expected_path) |path| {
            if (!std.mem.eql(u8, path, configured.body)) {
                return self.bail("configuration_changed", "The session loaded another configuration than zig build --print-configuration read (build.zig or its inputs changed).");
            }
        }

        const request = try build_protocol.encodeBuildSteps(self.allocator, indices, false);
        try session.write(request);
        while (true) {
            const message = try self.read(session);
            switch (message.tag) {
                .bsp_build_started => {},
                .bsp_step_started => {
                    const index = build_protocol.decodeStepIndex(message.body) catch return self.bail("malformed_message", "A step start was malformed.");
                    const entry = try self.stepRecord(index);
                    entry.started_order = self.started;
                    self.started += 1;
                },
                .bsp_step_completed => try self.stepCompleted(session, message.body),
                .bsp_build_completed => break,
                else => return self.bail("unexpected_message", try std.fmt.allocPrint(self.allocator, "The session sent message 0x{x}, which zigars does not read.", .{@backingInt(message.tag)})),
            }
        }
        self.build_completed = true;
        const exit = build_protocol.encodeExit();
        try session.write(&exit);
        if (self.originatingFailure()) |name| {
            self.setFallback("step_failed_without_error_bundle", try std.fmt.allocPrint(self.allocator, "Step '{s}' failed without an error bundle (Zig 0.17.1 sends no run-step output); the build was re-run with stderr parsing.", .{name}));
            return error.Fallback;
        }
    }

    fn stepCompleted(self: *Report, session: ports.InteractiveSession, body: []const u8) DriveError!void {
        const completed = build_protocol.decodeStepCompleted(self.allocator, body) catch return self.bail("malformed_message", "A step completion was malformed.");
        const decoded = build_protocol.diagnostics(self.allocator, completed.errors) catch return self.bail("malformed_message", "A step error bundle was malformed.");
        const entry = try self.stepRecord(completed.step_index);
        entry.status = completed.status;
        entry.completed_order = self.completed;
        entry.diagnostics = decoded.items;
        entry.compile_log = decoded.compile_log;
        entry.generated_files = completed.generated_files;
        self.completed += 1;
        session.reportProgress(.{
            .completed = self.completed,
            .total = @max(self.total, self.completed),
            .name = self.stepName(completed.step_index),
            .status = completed.status.text(),
        });
    }

    fn read(self: *Report, session: ports.InteractiveSession) DriveError!struct { tag: build_protocol.ServerTag, body: []const u8 } {
        var header_bytes: [build_protocol.header_len]u8 = undefined;
        try self.readExact(session, &header_bytes);
        const header = build_protocol.decodeHeader(&header_bytes);
        if (header.len > max_message_bytes) return self.bail("malformed_message", "A message was larger than zigars reads.");
        const body = try self.allocator.alloc(u8, header.len);
        try self.readExact(session, body);
        return .{ .tag = header.tag, .body = body };
    }

    /// A build runner that closes its output before the build completed (a
    /// crash, or a `-D` option it rejects before configuring) falls back to
    /// stderr parsing, which reports why.
    fn readExact(self: *Report, session: ports.InteractiveSession, buffer: []u8) DriveError!void {
        session.readExact(buffer) catch |err| switch (err) {
            error.EndOfStream => return self.bail("session_ended", "The build runner closed its output before the build completed; the build was re-run with stderr parsing."),
            else => |e| return e,
        };
    }

    /// Waits for the build runner to exit and keeps its exit code and stderr;
    /// a failure here does not change the build's result.
    fn collectExit(self: *Report, session: ports.InteractiveSession) void {
        const result = session.finish(self.allocator) catch return;
        self.stderr = result.stderr;
        self.exit_code = result.term.exitCode();
    }

    fn bail(self: *Report, code: []const u8, reason: []const u8) error{Fallback} {
        self.setFallback(code, reason);
        return error.Fallback;
    }

    fn stepRecord(self: *Report, index: u32) Allocator.Error!*StepRecord {
        for (self.steps.items) |*existing| {
            if (existing.index == index) return existing;
        }
        try self.steps.append(self.allocator, .{ .index = index });
        return &self.steps.items[self.steps.items.len - 1];
    }

    fn stepName(self: *const Report, index: u32) []const u8 {
        const config = self.config orelse return "step";
        return config.stepName(index) orelse "step";
    }

    /// The first step that failed with no error bundle while none of the
    /// steps it depends on failed: it failed for a reason the protocol does
    /// not carry (a failing test, a run step's exit code).
    fn originatingFailure(self: *const Report) ?[]const u8 {
        const config = self.config orelse return null;
        outer: for (self.steps.items) |step| {
            if (step.status != .failure or step.diagnostics.len > 0) continue;
            const configured = config.step(step.index) orelse continue;
            for (configured.deps) |dep| {
                for (self.steps.items) |other| {
                    if (other.index == dep and other.status != null and other.status.? != .success) continue :outer;
                }
            }
            return self.stepName(step.index);
        }
        return null;
    }

    /// The complete `zig_build_events` result from the protocol run.
    fn complete(self: *Report, tool_name: []const u8) Allocator.Error!Outcome {
        self.status = "used";
        self.reason_code = "";
        self.reason = if (self.configuration_failed) "build.zig did not compile; the errors come from the build server protocol." else "Step events and compile errors come from the Zig build server protocol.";
        const a = self.allocator;
        var all: std.ArrayList(build_protocol.Diagnostic) = .empty;
        try all.appendSlice(a, self.configuration_diagnostics);
        for (self.steps.items) |step| try all.appendSlice(a, step.diagnostics);
        const text = try build_protocol.renderText(a, all.items);

        var events = std.json.Array.init(a);
        for (self.steps.items) |step| {
            const status = step.status orelse continue;
            var event = std.json.ObjectMap.empty;
            try event.put(a, "stream", .{ .string = "build_protocol" });
            try event.put(a, "event", .{ .string = "build_step" });
            try event.put(a, "step", .{ .string = self.stepName(step.index) });
            try event.put(a, "step_index", .{ .integer = step.index });
            try event.put(a, "status", .{ .string = status.text() });
            try event.put(a, "message", .{ .string = try std.fmt.allocPrint(a, "{s}: {s}", .{ self.stepName(step.index), status.text() }) });
            try events.append(.{ .object = event });
        }
        for (all.items) |diagnostic| {
            var event = std.json.ObjectMap.empty;
            try event.put(a, "stream", .{ .string = "build_protocol" });
            try event.put(a, "event", .{ .string = "compiler_error" });
            try event.put(a, "message", .{ .string = diagnostic.line.raw });
            try events.append(.{ .object = event });
        }

        const ok = !self.configuration_failed and self.requestedSucceeded();
        var obj = std.json.ObjectMap.empty;
        try obj.put(a, "kind", .{ .string = tool_name });
        try obj.put(a, "schema_version", .{ .integer = types.schema_version });
        try obj.put(a, "ok", .{ .bool = ok });
        try obj.put(a, "argv", try stringArray(a, self.argv));
        try obj.put(a, "protocol_argv", try stringArray(a, self.protocol_argv));
        try obj.put(a, "parsing_basis", .{ .string = "build_protocol" });
        try obj.put(a, "events", .{ .array = events });
        try obj.put(a, "diagnostics_text", .{ .string = text });
        // The same `compiler`, `tests`, and `timings` objects the stderr path
        // returns, built from the decoded diagnostics (the protocol carries no
        // test output or timings).
        try obj.put(a, "compiler", try project_values.compilerInsightsValue(a, "", text, self.argv));
        try obj.put(a, "tests", try project_values.testFailureTriageValue(a, "", "", self.argv, ok));
        try obj.put(a, "timings", .{ .array = std.json.Array.init(a) });
        var summary = std.json.ObjectMap.empty;
        try summary.put(a, "event_count", .{ .integer = @intCast(events.items.len) });
        try summary.put(a, "compiler_error_count", .{ .integer = @intCast(all.items.len) });
        try summary.put(a, "test_failure_count", .{ .integer = 0 });
        try summary.put(a, "step_count", .{ .integer = self.completed });
        try summary.put(a, "failed_step_count", .{ .integer = @intCast(self.countStatus(.failure)) });
        try obj.put(a, "summary", .{ .object = summary });
        try obj.put(a, "confidence", .{ .string = "high" });
        try obj.put(a, "limitations", .{ .string = "Step events and compile errors come from the Zig build server protocol. Zig 0.17.1 sends no test failure details, run-step stderr, durations, or peak memory; a step that fails without an error bundle is re-run with stderr parsing." });
        const section = try self.sectionValue();
        try obj.put(a, "build_protocol", section);
        return .{ .value = .{ .object = obj }, .section = section };
    }

    fn requestedSucceeded(self: *const Report) bool {
        const config = self.config orelse return false;
        for (self.requested) |name| {
            const index = topLevelIndex(config, name) orelse return false;
            const step = for (self.steps.items) |step| {
                if (step.index == index) break step;
            } else return false;
            if (step.status != .success) return false;
        }
        return true;
    }

    fn countStatus(self: *const Report, status: build_protocol.StepStatus) usize {
        var count: usize = 0;
        for (self.steps.items) |step| {
            if (step.status == status) count += 1;
        }
        return count;
    }

    /// The `build_protocol` object.
    fn sectionValue(self: *Report) Allocator.Error!std.json.Value {
        const a = self.allocator;
        var obj = std.json.ObjectMap.empty;
        try obj.put(a, "status", .{ .string = self.status });
        try obj.put(a, "reason_code", if (self.reason_code.len > 0) .{ .string = self.reason_code } else .null);
        try obj.put(a, "reason", .{ .string = self.reason });
        try obj.put(a, "zig_version", if (self.zig_version) |value| .{ .string = value } else .null);
        try obj.put(a, "requested_steps", try stringArray(a, self.requested));
        if (!self.attempted) return .{ .object = obj };
        try obj.put(a, "protocol_version", .{ .integer = build_protocol.build_system_version });
        try obj.put(a, "handshake_version", if (self.handshake_version) |value| .{ .integer = value } else .null);
        try obj.put(a, "configuration_path", if (self.configuration_path) |value| .{ .string = value } else .null);
        try obj.put(a, "configuration_failed", .{ .bool = self.configuration_failed });
        try obj.put(a, "step_total", .{ .integer = self.total });
        try obj.put(a, "steps_completed", .{ .integer = self.completed });
        try obj.put(a, "build_completed", .{ .bool = self.build_completed });
        var steps = std.json.Array.init(a);
        for (self.steps.items) |step| try steps.append(try self.stepValue(step));
        try obj.put(a, "steps", .{ .array = steps });
        var config_diags = std.json.Array.init(a);
        for (self.configuration_diagnostics) |diagnostic| try config_diags.append(try diagnosticValue(a, diagnostic, null));
        try obj.put(a, "configuration_diagnostics", .{ .array = config_diags });
        try obj.put(a, "session_exit_code", if (self.exit_code) |code| .{ .integer = code } else .null);
        try obj.put(a, "session_stderr", .{ .string = self.stderr });
        return .{ .object = obj };
    }

    fn stepValue(self: *const Report, step: StepRecord) Allocator.Error!std.json.Value {
        const a = self.allocator;
        var obj = std.json.ObjectMap.empty;
        try obj.put(a, "index", .{ .integer = step.index });
        try obj.put(a, "name", .{ .string = self.stepName(step.index) });
        if (self.config) |config| {
            if (config.step(step.index)) |configured| try obj.put(a, "tag", .{ .string = configured.tag });
        }
        try obj.put(a, "status", if (step.status) |status| .{ .string = status.text() } else .{ .string = "started" });
        try obj.put(a, "started_order", if (step.started_order) |value| .{ .integer = value } else .null);
        try obj.put(a, "completed_order", if (step.completed_order) |value| .{ .integer = value } else .null);
        var diagnostics = std.json.Array.init(a);
        for (step.diagnostics) |diagnostic| try diagnostics.append(try diagnosticValue(a, diagnostic, self.stepName(step.index)));
        try obj.put(a, "diagnostics", .{ .array = diagnostics });
        try obj.put(a, "compile_log", if (step.compile_log) |text| .{ .string = text } else .null);
        var files = std.json.Array.init(a);
        for (step.generated_files) |file| {
            var item = std.json.ObjectMap.empty;
            try item.put(a, "prefix", .{ .string = file.prefix.text() });
            try item.put(a, "path", .{ .string = file.sub_path });
            try files.append(.{ .object = item });
        }
        try obj.put(a, "generated_files", .{ .array = files });
        return .{ .object = obj };
    }
};

/// A diagnostic in the compiler_output.CompilerLine shape plus what the
/// error bundle adds.
fn diagnosticValue(a: Allocator, diagnostic: build_protocol.Diagnostic, step: ?[]const u8) Allocator.Error!std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(a, "severity", .{ .string = diagnostic.line.severity });
    try obj.put(a, "path", if (diagnostic.line.path) |value| .{ .string = value } else .null);
    try obj.put(a, "line", if (diagnostic.line.line) |value| .{ .integer = value } else .null);
    try obj.put(a, "column", if (diagnostic.line.column) |value| .{ .integer = value } else .null);
    try obj.put(a, "message", .{ .string = diagnostic.line.message });
    try obj.put(a, "raw", .{ .string = diagnostic.line.raw });
    try obj.put(a, "source_line", if (diagnostic.source_line) |value| .{ .string = value } else .null);
    try obj.put(a, "count", .{ .integer = diagnostic.count });
    if (step) |name| try obj.put(a, "step", .{ .string = name });
    var notes = std.json.Array.init(a);
    for (diagnostic.notes) |note| try notes.append(try diagnosticValue(a, note, null));
    try obj.put(a, "notes", .{ .array = notes });
    var references = std.json.Array.init(a);
    for (diagnostic.reference_trace) |reference| {
        var item = std.json.ObjectMap.empty;
        if (reference.hidden) |hidden| {
            try item.put(a, "hidden_references", .{ .integer = hidden });
        } else {
            try item.put(a, "decl", .{ .string = reference.decl_name });
            try item.put(a, "path", if (reference.path) |value| .{ .string = value } else .null);
            try item.put(a, "line", if (reference.line) |value| .{ .integer = value } else .null);
            try item.put(a, "column", if (reference.column) |value| .{ .integer = value } else .null);
        }
        try references.append(.{ .object = item });
    }
    try obj.put(a, "reference_trace", .{ .array = references });
    return .{ .object = obj };
}

fn stringArray(a: Allocator, values: []const []const u8) Allocator.Error!std.json.Value {
    var array = std.json.Array.init(a);
    for (values) |value| try array.append(.{ .string = value });
    return .{ .array = array };
}

fn errorKind(err: ports.PortError) []const u8 {
    return switch (err) {
        error.Timeout, error.RequestTimeout => "timeout",
        error.Cancelled => "cancelled",
        error.StreamTooLong, error.OutputLimitExceeded => "output_limit",
        error.FileNotFound, error.NotFound => "executable_not_found",
        else => "execution",
    };
}
