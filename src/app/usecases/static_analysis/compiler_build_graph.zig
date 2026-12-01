//! Compiler-backed build graph for `zig_build_graph`, `zig_build_targets`, and
//! `zig_build_options`.
//!
//! When the project's Zig is 0.17 or newer, these tools run
//! `zig build --print-configuration` in the workspace root and report the step
//! graph, artifacts, tests, and `-D` options the compiler resolved
//! (`evidence_source: compiler_backed`). Otherwise, or when that run fails,
//! they return the heuristic build.zig text scan from project_values.zig
//! (`evidence_source: heuristic`) and say why in `compiler_probe`.
//!
//! Running `zig build` executes the project's build.zig (project code), may
//! fetch missing build.zig.zon dependencies, and writes the project's
//! `.zig-cache`. The argv is fixed (no caller arguments), the working
//! directory is the workspace root, the child gets the managed allowlisted
//! environment, and the run is bounded by the tool timeout and output caps.
//! `source: heuristic` never runs it.
const std = @import("std");

const app_context = @import("../../context.zig");
const ports = @import("../../ports.zig");
const project_values = @import("project_values.zig");
const build_configuration = @import("../../../domain/zig/build_configuration.zig");
const parser_toolchain = @import("../../../domain/zig/parser_toolchain.zig");

const Allocator = std.mem.Allocator;
const Configuration = build_configuration.Configuration;

/// Command shown in results and docs; the real argv uses the configured zig path.
pub const configuration_command = "zig build " ++ build_configuration.print_flag;
/// Provenance attached to the configure run and its version lookup.
pub const provenance = "static_analysis.build_configuration";
/// Largest configuration accepted on stdout.
pub const max_configuration_bytes: usize = 16 * 1024 * 1024;
/// Largest configure stderr kept; the run is stopped when stderr exceeds it.
pub const max_configure_stderr_bytes: usize = 1024 * 1024;
/// Most steps listed in `build_configuration.steps`; the rest are counted.
pub const max_listed_steps: usize = 1000;
const stderr_excerpt_lines: usize = 12;
const stderr_excerpt_bytes: usize = 2000;

/// Error set of the tool value builders.
pub const Error = project_values.StaticProjectError;

/// Which evidence the caller allows.
pub const Source = enum {
    /// Compiler-backed when the project Zig supports it, else heuristic.
    auto,
    /// Heuristic build.zig scan only; never runs build.zig.
    heuristic,

    /// Parses the `source` argument; null for unknown values.
    pub fn parse(text: []const u8) ?Source {
        return std.meta.stringToEnum(Source, text);
    }
};

/// Per-call options.
pub const Request = struct {
    source: Source = .auto,
    /// Configure-run timeout; null uses the context command timeout.
    timeout_ms: ?u64 = null,
};

/// Evidence behind a result.
pub const EvidenceSource = enum {
    compiler_backed,
    heuristic,

    /// Serialized token.
    pub fn text(self: EvidenceSource) []const u8 {
        return @tagName(self);
    }
};

/// Outcome of the configure probe.
pub const ProbeStatus = enum {
    /// The configuration was printed and parsed.
    used,
    /// The probe did not run (heuristic requested, Zig too old or unknown,
    /// no build.zig, or no command runner).
    skipped,
    /// The probe ran and failed; the heuristic scan is used instead.
    failed,
};

/// What happened when the tool tried to read the compiler configuration.
/// Strings are owned by the call's arena.
pub const Probe = struct {
    status: ProbeStatus,
    reason: []const u8,
    support: build_configuration.Support = .unknown,
    project_zig_version: ?[]const u8 = null,
    /// ToolchainVersionProbe status (`fresh`, `cached`, `unavailable`, ...),
    /// or `not_checked` when the version was not needed.
    version_lookup: []const u8 = "not_checked",
    zig_path: []const u8 = "zig",
    /// True once `zig build` was started (build.zig may have run).
    executed_build_script: bool = false,
    exit_code: ?i64 = null,
    term: ?[]const u8 = null,
    duration_ms: ?u64 = null,
    timed_out: bool = false,
    stderr_excerpt: ?[]const u8 = null,
    configuration: ?Configuration = null,

    /// Evidence the tool result is built from.
    pub fn evidence(self: Probe) EvidenceSource {
        return if (self.configuration != null) .compiler_backed else .heuristic;
    }
};

/// Runs `zig build --print-configuration` when allowed and supported. Never
/// fails for command or parse problems: those are reported in the probe and
/// the caller falls back to the heuristic scan.
pub fn probe(arena: Allocator, context: app_context.StaticAnalysisContext, request: Request, has_build_zig: bool) Allocator.Error!Probe {
    var result: Probe = .{ .status = .skipped, .reason = "", .zig_path = context.tool_paths.zig };
    if (request.source == .heuristic) {
        result.reason = "source=heuristic was requested, so build.zig was not executed.";
        return result;
    }
    if (!has_build_zig) {
        result.reason = "The workspace root has no readable build.zig.";
        return result;
    }
    const runner = context.command_runner orelse {
        result.reason = "No command runner is available to run zig build.";
        return result;
    };

    const version = try projectZigVersion(arena, context);
    result.project_zig_version = version.version;
    result.version_lookup = version.lookup;
    result.support = build_configuration.support(version.version);
    switch (result.support) {
        .supported => {},
        .too_old => {
            result.reason = try std.fmt.allocPrint(arena, "Project Zig {s} predates `{s}` (added in Zig 0.17), so the heuristic build.zig scan was used.", .{ version.version.?, configuration_command });
            return result;
        },
        .unknown => {
            result.reason = try std.fmt.allocPrint(arena, "The project Zig version is unknown (lookup {s}{s}{s}), so build.zig was not executed and the heuristic scan was used.", .{
                version.lookup,
                if (version.unavailable_reason != null) ": " else "",
                version.unavailable_reason orelse "",
            });
            return result;
        },
    }

    result.executed_build_script = true;
    const argv = [_][]const u8{ context.tool_paths.zig, "build", build_configuration.print_flag };
    const run = runner.run(arena, .{
        .argv = &argv,
        .cwd = context.workspace.root,
        .timeout_ms = request.timeout_ms orelse @intCast(@max(1, context.timeouts.command_ms)),
        .max_stdout_bytes = max_configuration_bytes,
        .max_stderr_bytes = max_configure_stderr_bytes,
        .provenance = provenance,
    }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        result.status = .failed;
        result.timed_out = err == error.Timeout or err == error.RequestTimeout;
        result.reason = if (result.timed_out)
            try std.fmt.allocPrint(arena, "`{s}` timed out; raise timeout_ms or use source=heuristic.", .{configuration_command})
        else
            try std.fmt.allocPrint(arena, "`{s}` could not run: {s}.", .{ configuration_command, @errorName(err) });
        return result;
    };
    const term = run.effectiveTerm();
    result.exit_code = term.exitCode();
    result.term = term.name();
    result.duration_ms = run.duration_ms;
    result.timed_out = run.timed_out;
    if (excerpt(run.stderr)) |text| result.stderr_excerpt = text;

    if (run.timed_out) {
        result.status = .failed;
        result.reason = try std.fmt.allocPrint(arena, "`{s}` timed out; raise timeout_ms or use source=heuristic.", .{configuration_command});
        return result;
    }
    if (run.stdout_truncated or run.stderr_truncated) {
        result.status = .failed;
        result.reason = try std.fmt.allocPrint(arena, "`{s}` exceeded the output limit ({d} bytes of configuration, {d} bytes of stderr).", .{ configuration_command, max_configuration_bytes, max_configure_stderr_bytes });
        return result;
    }
    if (term.failed()) {
        result.status = .failed;
        result.reason = if (term.exitCode()) |code|
            try std.fmt.allocPrint(arena, "`{s}` exited with code {d}; build.zig may not compile. See stderr_excerpt.", .{ configuration_command, code })
        else
            try std.fmt.allocPrint(arena, "`{s}` ended by {s}.", .{ configuration_command, term.name() });
        return result;
    }
    const config = build_configuration.parse(arena, run.stdout) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidZon, error.UnexpectedShape => {
            result.status = .failed;
            result.reason = try std.fmt.allocPrint(arena, "`{s}` printed output zigars could not read ({s}).", .{ configuration_command, @errorName(err) });
            return result;
        },
    };
    result.status = .used;
    result.reason = "Read from the configuration the project's Zig resolved for this workspace.";
    result.configuration = config;
    return result;
}

/// Project `zig version` from the cached ToolchainVersionProbe.
const ProjectVersion = struct {
    version: ?[]const u8 = null,
    lookup: []const u8 = "no_probe",
    unavailable_reason: ?[]const u8 = null,
};

/// Looks the project Zig version up (spawning `zig version` at most once
/// per zig path and PATH; see the ToolchainVersionProbe port).
fn projectZigVersion(arena: Allocator, context: app_context.StaticAnalysisContext) Allocator.Error!ProjectVersion {
    const version_probe = context.toolchain_version orelse return .{};
    const answer = version_probe.zigVersion(arena, .{ .mode = .probe, .provenance = provenance }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .lookup = "unavailable", .unavailable_reason = @errorName(err) },
    };
    return .{
        .version = if (answer.version) |value| try arena.dupe(u8, value) else null,
        .lookup = @tagName(answer.status),
        .unavailable_reason = if (answer.unavailable_reason) |value| try arena.dupe(u8, value) else null,
    };
}

/// Bounded stderr excerpt, or null when stderr is blank.
fn excerpt(stderr: []const u8) ?[]const u8 {
    const text = parser_toolchain.stderrExcerpt(stderr, stderr_excerpt_lines, stderr_excerpt_bytes);
    return if (text.len == 0) null else text;
}

/// `zig_build_graph`: the heuristic build-file summary plus, when available,
/// the compiler-resolved `build_configuration`.
pub fn graphValue(arena: Allocator, context: app_context.StaticAnalysisContext, request: Request) Error!std.json.Value {
    var value = try project_values.buildWorkspaceValue(arena, context);
    const obj = &value.object;
    const has_build_zig = if (obj.get("build_zig")) |build_zig| build_zig == .object else false;
    const result = try probe(arena, context, request, has_build_zig);
    try putEvidence(arena, obj, result);
    if (result.configuration) |config| {
        try obj.put(arena, "build_configuration", try configurationValue(arena, config));
        try obj.put(arena, "heuristic_fields", try stringArray(arena, &.{ "build_zig", "build_zig_zon" }));
    }
    return value;
}

/// `zig_build_targets`: compiler-resolved top-level steps, artifacts, tests,
/// and commands when available; modules always come from the heuristic scan.
pub fn targetsValue(arena: Allocator, context: app_context.StaticAnalysisContext, request: Request) Error!std.json.Value {
    var value = try project_values.buildTargetsValue(arena, context);
    const obj = &value.object;
    const result = try probe(arena, context, request, true);
    try putEvidence(arena, obj, result);
    if (result.configuration) |config| {
        const reach = try topLevelReach(arena, config);
        try obj.put(arena, "default_step", optionalString(config.defaultStepName()));
        try obj.put(arena, "steps", try topLevelStepsValue(arena, config));
        try obj.put(arena, "artifacts", try artifactsValue(arena, config, reach, .artifacts));
        try obj.put(arena, "tests", try artifactsValue(arena, config, reach, .tests));
        try obj.put(arena, "commands", try commandsValue(arena, config));
        try obj.put(arena, "heuristic_fields", try stringArray(arena, &.{ "modules", "named_artifacts" }));
    }
    return value;
}

/// `zig_build_options`: the `-D` options the configure run registered, with
/// build.zig line references merged in from the heuristic scan by name.
pub fn optionsValue(arena: Allocator, context: app_context.StaticAnalysisContext, request: Request) Error!std.json.Value {
    var value = try project_values.buildOptionsValue(arena, context);
    const obj = &value.object;
    const result = try probe(arena, context, request, true);
    try putEvidence(arena, obj, result);
    const config = result.configuration orelse return value;

    const heuristic_options: []const std.json.Value = if (obj.get("options")) |options| switch (options) {
        .array => |array| array.items,
        else => &.{},
    } else &.{};
    var options = std.json.Array.init(arena);
    var has_target = false;
    var has_optimize = false;
    for (config.options) |option| {
        if (std.mem.eql(u8, option.name, "target")) has_target = true;
        if (std.mem.eql(u8, option.name, "optimize")) has_optimize = true;
        var item = std.json.ObjectMap.empty;
        try item.put(arena, "name", .{ .string = option.name });
        try item.put(arena, "flag", .{ .string = try std.fmt.allocPrint(arena, "-D{s}=<value>", .{option.name}) });
        try item.put(arena, "type", .{ .string = option.type_name });
        try item.put(arena, "description", .{ .string = option.description });
        try item.put(arena, "standard", .{ .bool = option.isStandard() });
        try item.put(arena, "source", .{ .string = "build_configuration" });
        if (findByName(heuristic_options, option.name)) |scan| {
            if (scan.get("line")) |line| try item.put(arena, "line", line);
            if (scan.get("text")) |text_value| try item.put(arena, "text", text_value);
        }
        try options.append(.{ .object = item });
    }
    // Options the text scan saw that this configure run did not register,
    // for example ones declared only under a condition.
    var unregistered = std.json.Array.init(arena);
    for (heuristic_options) |scan| {
        const scan_obj = switch (scan) {
            .object => |o| o,
            else => continue,
        };
        const name = switch (scan_obj.get("name") orelse continue) {
            .string => |s| s,
            else => continue,
        };
        if (!configHasOption(config, name)) try unregistered.append(scan);
    }

    var commands = std.json.Array.init(arena);
    try commands.append(.{ .string = "zig build --help" });
    if (has_target) try commands.append(.{ .string = "zig build -Dtarget=<triple>" });
    if (has_optimize) try commands.append(.{ .string = try std.fmt.allocPrint(arena, "zig build -Doptimize={s}", .{parser_toolchain.optimizeModeChoices(result.project_zig_version)}) });
    try obj.put(arena, "options", .{ .array = options });
    try obj.put(arena, "option_count", .{ .integer = @intCast(config.options.len) });
    try obj.put(arena, "unregistered_scanned_options", .{ .array = unregistered });
    try obj.put(arena, "commands", .{ .array = commands });
    return value;
}

/// Stamps `evidence_source`, `evidence_note`, and `compiler_probe`.
pub fn putEvidence(arena: Allocator, obj: *std.json.ObjectMap, result: Probe) Allocator.Error!void {
    try obj.put(arena, "evidence_source", .{ .string = result.evidence().text() });
    try obj.put(arena, "evidence_note", .{ .string = evidenceNote(result) });
    try obj.put(arena, "compiler_probe", try probeValue(arena, result));
}

/// One-line provenance for a result. A heuristic fallback after a configure
/// run that started must not claim build.zig was not executed: the build
/// script may have run, with its side effects, before the run failed.
pub fn evidenceNote(result: Probe) []const u8 {
    return switch (result.evidence()) {
        .compiler_backed => "Steps, artifacts, and options come from `zig build --print-configuration`, which executed the project's build.zig.",
        .heuristic => if (result.executed_build_script)
            "Heuristic build.zig text scan. `zig build --print-configuration` was started first and failed, so the project's build.zig may have executed (side effects included); compiler_probe.reason says why it failed."
        else
            "Heuristic build.zig text scan; build.zig was not executed. compiler_probe.reason says why.",
    };
}

/// Serializes a probe outcome.
pub fn probeValue(arena: Allocator, result: Probe) Allocator.Error!std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(arena, "status", .{ .string = @tagName(result.status) });
    try obj.put(arena, "reason", .{ .string = result.reason });
    try obj.put(arena, "command", .{ .string = configuration_command });
    try obj.put(arena, "zig_path", .{ .string = result.zig_path });
    try obj.put(arena, "project_zig_version", optionalString(result.project_zig_version));
    try obj.put(arena, "version_lookup", .{ .string = result.version_lookup });
    try obj.put(arena, "print_configuration_support", .{ .string = result.support.text() });
    try obj.put(arena, "executed_build_script", .{ .bool = result.executed_build_script });
    try obj.put(arena, "exit_code", if (result.exit_code) |code| .{ .integer = code } else .null);
    try obj.put(arena, "term", optionalString(result.term));
    try obj.put(arena, "duration_ms", if (result.duration_ms) |ms| .{ .integer = @intCast(@min(ms, std.math.maxInt(i64))) } else .null);
    try obj.put(arena, "timed_out", .{ .bool = result.timed_out });
    try obj.put(arena, "stderr_excerpt", optionalString(result.stderr_excerpt));
    return .{ .object = obj };
}

/// Serializes the full configuration for `zig_build_graph`.
pub fn configurationValue(arena: Allocator, config: Configuration) Allocator.Error!std.json.Value {
    const reach = try topLevelReach(arena, config);
    var steps = std.json.Array.init(arena);
    const listed = @min(config.steps.len, max_listed_steps);
    for (config.steps[0..listed]) |step| try steps.append(try stepValue(arena, step));

    var obj = std.json.ObjectMap.empty;
    try obj.put(arena, "command", .{ .string = configuration_command });
    try obj.put(arena, "default_step", optionalString(config.defaultStepName()));
    try obj.put(arena, "top_level_steps", try topLevelStepsValue(arena, config));
    try obj.put(arena, "artifacts", try artifactsValue(arena, config, reach, .artifacts));
    try obj.put(arena, "tests", try artifactsValue(arena, config, reach, .tests));
    try obj.put(arena, "options", try optionListValue(arena, config));
    try obj.put(arena, "steps", .{ .array = steps });
    try obj.put(arena, "step_count", .{ .integer = @intCast(config.step_count) });
    try obj.put(arena, "steps_listed", .{ .integer = @intCast(listed) });
    try obj.put(arena, "steps_truncated", .{ .bool = config.steps_truncated or listed < config.steps.len });
    try obj.put(arena, "search_prefixes", try stringArray(arena, config.search_prefixes));
    try obj.put(arena, "unlazy_dependencies", try stringArray(arena, config.unlazy_deps));
    var path_deps = std.json.Array.init(arena);
    for (config.path_deps) |dep| {
        var item = std.json.ObjectMap.empty;
        try item.put(arena, "base", .{ .string = dep.base });
        try item.put(arena, "sub", .{ .string = dep.sub });
        try path_deps.append(.{ .object = item });
    }
    try obj.put(arena, "path_dependencies", .{ .array = path_deps });
    var integrations = std.json.Array.init(arena);
    for (config.system_integrations) |integration| {
        var item = std.json.ObjectMap.empty;
        try item.put(arena, "name", .{ .string = integration.name });
        try item.put(arena, "status", .{ .string = integration.status });
        try integrations.append(.{ .object = item });
    }
    try obj.put(arena, "system_integrations", .{ .array = integrations });
    return .{ .object = obj };
}

/// One step with its edges and the payload fields zigars reads.
fn stepValue(arena: Allocator, step: build_configuration.Step) Allocator.Error!std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(arena, "index", .{ .integer = step.index });
    try obj.put(arena, "name", .{ .string = step.name });
    try obj.put(arena, "tag", .{ .string = step.tag });
    try putOwner(arena, &obj, step.owner);
    var deps = std.json.Array.init(arena);
    for (step.deps) |dep| try deps.append(.{ .integer = dep });
    try obj.put(arena, "deps", .{ .array = deps });
    if (step.description) |description| try obj.put(arena, "description", .{ .string = description });
    if (step.compile) |compile| {
        try obj.put(arena, "artifact_kind", .{ .string = compile.kind });
        try obj.put(arena, "root_name", .{ .string = compile.root_name });
    }
    if (step.producer) |producer| try obj.put(arena, "producer", .{ .integer = producer });
    return .{ .object = obj };
}

/// Top-level steps with descriptions, direct dependency names, and commands.
fn topLevelStepsValue(arena: Allocator, config: Configuration) Allocator.Error!std.json.Value {
    var array = std.json.Array.init(arena);
    for (config.top_level_steps) |top| {
        var obj = std.json.ObjectMap.empty;
        try obj.put(arena, "name", .{ .string = top.name });
        try obj.put(arena, "step_index", .{ .integer = top.step });
        const step = config.step(top.step);
        try obj.put(arena, "description", optionalString(if (step) |s| s.description else null));
        try obj.put(arena, "default", .{ .bool = config.default_step != null and config.default_step.? == top.step });
        try obj.put(arena, "command", .{ .string = try stepCommand(arena, top.name) });
        var deps = std.json.Array.init(arena);
        const dep_indices: []const u32 = if (step) |s| s.deps else &.{};
        for (dep_indices) |dep| {
            if (config.stepName(dep)) |name| try deps.append(.{ .string = name });
        }
        try obj.put(arena, "depends_on", .{ .array = deps });
        try array.append(.{ .object = obj });
    }
    return .{ .array = array };
}

/// `zig build` commands for the default step and every top-level step.
fn commandsValue(arena: Allocator, config: Configuration) Allocator.Error!std.json.Value {
    var array = std.json.Array.init(arena);
    var default_cmd = std.json.ObjectMap.empty;
    try default_cmd.put(arena, "kind", .{ .string = "default" });
    try default_cmd.put(arena, "name", optionalString(config.defaultStepName()));
    try default_cmd.put(arena, "command", .{ .string = "zig build" });
    try array.append(.{ .object = default_cmd });
    for (config.top_level_steps) |top| {
        var cmd = std.json.ObjectMap.empty;
        try cmd.put(arena, "kind", .{ .string = "step" });
        try cmd.put(arena, "name", .{ .string = top.name });
        try cmd.put(arena, "command", .{ .string = try stepCommand(arena, top.name) });
        const description = if (config.step(top.step)) |s| s.description else null;
        try cmd.put(arena, "description", optionalString(description));
        try array.append(.{ .object = cmd });
    }
    return .{ .array = array };
}

/// Every option the configure run registered (the graph's option list).
fn optionListValue(arena: Allocator, config: Configuration) Allocator.Error!std.json.Value {
    var array = std.json.Array.init(arena);
    for (config.options) |option| {
        var obj = std.json.ObjectMap.empty;
        try obj.put(arena, "name", .{ .string = option.name });
        try obj.put(arena, "type", .{ .string = option.type_name });
        try obj.put(arena, "description", .{ .string = option.description });
        try obj.put(arena, "standard", .{ .bool = option.isStandard() });
        try array.append(.{ .object = obj });
    }
    return .{ .array = array };
}

/// For each step, the names of the top-level steps that reach it.
const Reach = []const std.ArrayList([]const u8);

/// Walks the graph once per top-level step.
fn topLevelReach(arena: Allocator, config: Configuration) Allocator.Error!Reach {
    const reach = try arena.alloc(std.ArrayList([]const u8), config.steps.len);
    for (reach) |*list| list.* = .empty;
    const seen = try arena.alloc(bool, config.steps.len);
    for (config.top_level_steps) |top| {
        @memset(seen, false);
        try config.markReachable(arena, top.step, seen);
        for (seen, 0..) |hit, i| {
            if (hit) try reach[i].append(arena, top.name);
        }
    }
    return reach;
}

const ArtifactFilter = enum { artifacts, tests };

/// Compile steps (non-test artifacts or tests) with install and reach data.
fn artifactsValue(arena: Allocator, config: Configuration, reach: Reach, filter: ArtifactFilter) Allocator.Error!std.json.Value {
    var array = std.json.Array.init(arena);
    for (config.steps) |step| {
        const compile = step.compile orelse continue;
        const is_test = std.mem.startsWith(u8, compile.kind, "test");
        if ((filter == .tests) != is_test) continue;
        var obj = std.json.ObjectMap.empty;
        try obj.put(arena, "name", .{ .string = compile.root_name });
        try obj.put(arena, "kind", .{ .string = compile.kind });
        try obj.put(arena, "step", .{ .string = step.name });
        try obj.put(arena, "step_index", .{ .integer = step.index });
        try putOwner(arena, &obj, step.owner);
        switch (filter) {
            .artifacts => {
                const install = config.installStepFor(step.index);
                try obj.put(arena, "installed", .{ .bool = install != null });
                try obj.put(arena, "install_step", optionalString(if (install) |i| config.stepName(i) else null));
            },
            .tests => {
                var runs = std.json.Array.init(arena);
                for (config.steps) |candidate| {
                    if (candidate.producer != null and candidate.producer.? == step.index) try runs.append(.{ .string = candidate.name });
                }
                try obj.put(arena, "run_steps", .{ .array = runs });
            },
        }
        try obj.put(arena, "top_level_steps", try stringArray(arena, reach[step.index].items));
        try array.append(.{ .object = obj });
    }
    return .{ .array = array };
}

/// Adds `owner` (`root`/`dependency`) and `owner_package`.
fn putOwner(arena: Allocator, obj: *std.json.ObjectMap, owner: build_configuration.Owner) Allocator.Error!void {
    try obj.put(arena, "owner", .{ .string = owner.kindName() });
    try obj.put(arena, "owner_package", switch (owner) {
        .root => .null,
        .dependency => |package| .{ .integer = package },
    });
}

/// `zig build <step>`, single-quoting names a shell would split or expand.
pub fn stepCommand(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    if (isPlainWord(name)) return std.fmt.allocPrint(arena, "zig build {s}", .{name});
    var quoted: std.ArrayList(u8) = .empty;
    try quoted.appendSlice(arena, "zig build '");
    for (name) |c| {
        if (c == '\'') try quoted.appendSlice(arena, "'\\''") else try quoted.append(arena, c);
    }
    try quoted.append(arena, '\'');
    return quoted.items;
}

/// True for a non-empty word a POSIX shell passes through unchanged.
fn isPlainWord(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (!(std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "_-.:/+=@%,", c) != null)) return false;
    }
    return true;
}

fn configHasOption(config: Configuration, name: []const u8) bool {
    for (config.options) |option| {
        if (std.mem.eql(u8, option.name, name)) return true;
    }
    return false;
}

/// Heuristic option object with `name == wanted`, if any.
fn findByName(items: []const std.json.Value, wanted: []const u8) ?std.json.ObjectMap {
    for (items) |item| {
        const obj = switch (item) {
            .object => |o| o,
            else => continue,
        };
        const name = switch (obj.get("name") orelse continue) {
            .string => |s| s,
            else => continue,
        };
        if (std.mem.eql(u8, name, wanted)) return obj;
    }
    return null;
}

fn optionalString(value: ?[]const u8) std.json.Value {
    return if (value) |text| .{ .string = text } else .null;
}

fn stringArray(arena: Allocator, values: []const []const u8) Allocator.Error!std.json.Value {
    var array = std.json.Array.init(arena);
    for (values) |value| try array.append(.{ .string = value });
    return .{ .array = array };
}
