//! CLI-facing workflow handlers for performance evidence capture and analysis tools.
const std = @import("std");
const result_limits = @import("../../../domain/result_limits.zig");

const app_context = @import("../../context.zig");
const ports = @import("../../ports.zig");
const support = @import("../usecase_support.zig");
const benchmark_model = @import("../../../domain/performance/benchmark_model.zig");
const benchmark_usecase = @import("benchmark.zig");
const coverage_usecase = @import("coverage.zig");
const sessions = @import("../sessions/envelope.zig");

/// Aliases the app context wrapper used by this workflow module.
pub const App = support.UsecaseApp(app_context.PerformanceContext);
/// Aliases the structured result type returned by workflow entrypoints.
pub const Result = support.Result;
const CommandRunResult = support.CommandRunResult;
const argBool = support.argBool;
const argInt = support.argInt;
const argString = support.argString;
const argvValue = support.argvValue;
const backendErrorResult = support.backendErrorResult;
const backendUnavailableResult = support.backendUnavailableResult;
const checkBackend = support.checkBackend;
/// Aliases the shared command-error serializer for structured payloads.
const commandErrorValue = support.commandErrorValue;
/// Aliases the shared command-result serializer for structured payloads.
const commandResultValue = support.commandResultValue;
const missingArgumentResult = support.missingArgumentResult;
const runCommand = support.runCommand;
const runUserCommand = support.runUserCommand;
const serializeAlloc = support.serializeAlloc;
const splitToolArgs = support.splitToolArgs;
const splitToolArgsErrorResult = support.splitToolArgsErrorResult;
const structured = support.structured;
const toolTimeout = support.toolTimeout;
const unixMs = support.unixMs;
const workspacePathErrorResult = support.workspacePathErrorResult;

const max_evidence_bytes = internals.max_evidence_bytes;
const default_coverage_baseline = ".zigars-cache/coverage/baseline.json";
const default_bench_baseline = ".zigars-cache/benchmarks/baseline.json";
const default_bench_history = ".zigars-cache/benchmarks/history.json";
const bench_gate_session_kind = "bench_regression_gate";
const default_samply_profile = ".zigars-cache/profile/samply/profile.json";
const default_tracy_profile = ".zigars-cache/profile/tracy/capture.tracy";
const default_perf_evidence = ".zigars-cache/performance/evidence-pack.json";
/// Registered id of the merged coverage tool; its map, diff, and budget modes
/// report errors under this id (the per-mode ids are retired).
const coverage_tool = "zig_coverage";

// Performance internals extracted to workflows/internals.zig.
const internals = @import("workflows/internals.zig");
const BenchSet = internals.BenchSet;
const readEvidenceInput = internals.readEvidenceInput;
const evidenceInputError = internals.evidenceInputError;
const coverageMapValue = internals.coverageMapValue;
const coverageSummaryValue = internals.coverageSummaryValue;
const coverageFilesValue = internals.coverageFilesValue;
const coverageDiffValue = internals.coverageDiffValue;
const coverageBudgetValue = internals.coverageBudgetValue;
const benchSamplesValue = internals.benchSamplesValue;
const benchCompareValue = internals.benchCompareValue;
const benchRunArtifactValue = internals.benchRunArtifactValue;
const benchDiscoverValue = internals.benchDiscoverValue;
const coverageRunArtifactValue = internals.coverageRunArtifactValue;
const profileSummaryValue = internals.profileSummaryValue;
const profileImportValue = internals.profileImportValue;
const tracyPlanValue = internals.tracyPlanValue;
const maybeWriteArtifact = internals.maybeWriteArtifact;
const registerExistingArtifactResult = internals.registerExistingArtifactResult;
const writeAndRegisterArtifact = internals.writeAndRegisterArtifact;
const artifactIdentityValue = internals.artifactIdentityValue;
const preimageIdentityForPath = internals.preimageIdentityForPath;
const putBase = internals.putBase;
const backendStatusValue = internals.backendStatusValue;
const stringArrayValue = internals.stringArrayValue;
const stringOrNull = internals.stringOrNull;
const intField = internals.intField;
const floatField = internals.floatField;
const stringField = internals.stringField;
const freeArgv = internals.freeArgv;
const jsonArrayLength = internals.jsonArrayLength;
const profileSamplesCount = internals.profileSamplesCount;
const firstSignalLine = internals.firstSignalLine;
const containsAny = internals.containsAny;
const asciiLowerAlloc = internals.asciiLowerAlloc;
const appendEvidencePointer = internals.appendEvidencePointer;
const hintValue = internals.hintValue;
const samplyRecordArgv = internals.samplyRecordArgv;
const tracyCaptureArgv = internals.tracyCaptureArgv;
const backendPreviewResult = internals.backendPreviewResult;
const ensureParentDir = internals.ensureParentDir;
const commandResultFailure = internals.commandResultFailure;
const unsupportedBackendResult = internals.unsupportedBackendResult;
const performanceToolError = internals.performanceToolError;
const comparisonEvidenceError = internals.comparisonEvidenceError;
const artifactWriteErrorResult = internals.artifactWriteErrorResult;
const resolveArtifactOutput = internals.resolveArtifactOutput;
const outputPreimage = internals.outputPreimage;

/// Invokes zig coverage run with caller-owned inputs; command and allocation failures propagate.
pub fn zigCoverageRun(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const command_text = argString(args, "command") orelse return missingArgumentResult(allocator, "zig_coverage_run", "command", "non-empty command string");
    const output = argString(args, "output") orelse ".zigars-cache/coverage/run.json";
    const apply = argBool(args, "apply", false);
    const timeout_ms = toolTimeout(a, args);
    const argv = splitToolArgs(allocator, command_text) catch |err| return splitToolArgsErrorResult(allocator, "zig_coverage_run", "command", command_text, err);
    defer freeArgv(allocator, argv);
    // Refuse an unusable output before the command runs, not after.
    const output_abs = resolveArtifactOutput(a, output) catch |err| return workspacePathErrorResult(a, allocator, "zig_coverage_run", output, err);
    a.workspace.allocator.free(output_abs);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    if (!apply) {
        var obj = std.json.ObjectMap.empty;
        try putBase(scratch, &obj, a, "zig_coverage_run", "Coverage command preview", "medium", &.{
            "The command is not executed until apply=true.",
            "Coverage format depends on the caller-supplied command and artifacts.",
        });
        try obj.put(scratch, "command_argv", try argvValue(scratch, argv));
        try obj.put(scratch, "target", stringOrNull(argString(args, "target")));
        try obj.put(scratch, "output", .{ .string = output });
        try obj.put(scratch, "applied", .{ .bool = false });
        try obj.put(scratch, "requires_apply", .{ .bool = true });
        try obj.put(scratch, "preimage_identity", preimageIdentityForPath(a, scratch, output) catch .null);
        try obj.put(scratch, "skipped_validation", try stringArrayValue(scratch, &.{"coverage command execution skipped by preview"}));
        return structured(allocator, .{ .object = obj });
    }
    // An output that cannot be a file (an existing directory) is refused
    // before the command runs, so its evidence is not lost after the run.
    const preimage_identity = outputPreimage(a, scratch, output) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return artifactWriteErrorResult(a, allocator, "zig_coverage_run", output, err),
    };
    const result = runUserCommand(allocator, a, argv, timeout_ms) catch |err| {
        const value = commandErrorValue(scratch, "coverage command", argv, a.workspace.root, timeout_ms, err) catch return error.OutOfMemory;
        return structured(allocator, value);
    };
    defer result.deinit(allocator);
    const command_result = commandResultValue(scratch, "coverage command", argv, a.workspace.root, timeout_ms, result) catch return error.OutOfMemory;
    const artifact_value = coverageRunArtifactValue(scratch, a, args, command_result) catch return error.OutOfMemory;
    const bytes = serializeAlloc(scratch, artifact_value) catch return error.OutOfMemory;
    writeAndRegisterArtifact(a, scratch, output, bytes, "zig_coverage_run", "coverage_run", argv, argString(args, "coverage_backend") orelse "caller_command", "", argString(args, "target") orelse "", "coverage run evidence") catch |err| return artifactWriteErrorResult(a, allocator, "zig_coverage_run", output, err);

    var obj = std.json.ObjectMap.empty;
    try putBase(scratch, &obj, a, "zig_coverage_run", "Executed caller-supplied coverage command", "medium", &.{
        "Coverage validity depends on the external command and produced artifacts.",
    });
    try obj.put(scratch, "command_result", command_result);
    try obj.put(scratch, "output", .{ .string = output });
    try obj.put(scratch, "artifact_identity", artifactIdentityValue(scratch, a, output, bytes) catch .null);
    try obj.put(scratch, "preimage_identity", preimage_identity);
    try obj.put(scratch, "applied", .{ .bool = true });
    try obj.put(scratch, "requires_apply", .{ .bool = false });
    return structured(allocator, .{ .object = obj });
}

/// Executes the zig coverage map workflow and returns an allocator-owned structured result.
pub fn zigCoverageMap(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var input = readEvidenceInput(a, allocator, args, coverage_tool, "coverage", "path", "content", true) catch |err| return evidenceInputError(a, allocator, coverage_tool, args, "coverage", err);
    defer input.deinit(allocator);
    var set = coverage_usecase.map(allocator, .{
        .bytes = input.bytes,
        .source_kind = input.source_kind,
        .format = argString(args, "format") orelse "auto",
    }) catch |err| return performanceToolError(allocator, coverage_tool, "parse_coverage", err);
    defer set.deinit(allocator);
    set.source_kind = input.source_kind;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const value = coverageMapValue(arena.allocator(), a, "zig_coverage_map", set, "Normalized coverage map", "high") catch return error.OutOfMemory;
    return structured(allocator, value);
}

/// Executes the zig coverage merge workflow and returns an allocator-owned structured result.
pub fn zigCoverageMerge(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const left_field = if (argString(args, "left") != null) "left" else "current";
    const right_field = if (argString(args, "right") != null) "right" else "baseline";
    var left_input = readEvidenceInput(a, allocator, args, "zig_coverage_merge", left_field, null, null, true) catch |err| return evidenceInputError(a, allocator, "zig_coverage_merge", args, left_field, err);
    defer left_input.deinit(allocator);
    var right_input = readEvidenceInput(a, allocator, args, "zig_coverage_merge", right_field, null, null, true) catch |err| return evidenceInputError(a, allocator, "zig_coverage_merge", args, right_field, err);
    defer right_input.deinit(allocator);
    var merged = coverage_usecase.merge(allocator, .{
        .left = .{ .bytes = left_input.bytes, .source_kind = left_input.source_kind },
        .right = .{ .bytes = right_input.bytes, .source_kind = right_input.source_kind },
    }) catch |err| return performanceToolError(allocator, "zig_coverage_merge", "merge_coverage", err);
    defer merged.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const coverage = coverageMapValue(scratch, a, "zig_coverage_merge", merged, "Merged coverage evidence", "high") catch return error.OutOfMemory;
    return maybeWriteArtifact(a, allocator, scratch, args, "zig_coverage_merge", coverage, argString(args, "output") orelse ".zigars-cache/coverage/merged.json", "coverage_merged", &.{});
}

/// Executes the zig coverage diff workflow and returns an allocator-owned structured result.
pub fn zigCoverageDiff(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var current_input = readEvidenceInput(a, allocator, args, coverage_tool, "current", null, null, true) catch |err| return evidenceInputError(a, allocator, coverage_tool, args, "current", err);
    defer current_input.deinit(allocator);
    var baseline_input = readEvidenceInput(a, allocator, args, coverage_tool, "baseline", null, null, true) catch |err| return evidenceInputError(a, allocator, coverage_tool, args, "baseline", err);
    defer baseline_input.deinit(allocator);
    var diff = coverage_usecase.diff(allocator, .{
        .current = .{ .bytes = current_input.bytes, .source_kind = current_input.source_kind },
        .baseline = .{ .bytes = baseline_input.bytes, .source_kind = baseline_input.source_kind },
    }) catch |err| return performanceToolError(allocator, coverage_tool, "diff_coverage", err);
    defer diff.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const value = coverageDiffValue(arena.allocator(), a, diff) catch return error.OutOfMemory;
    return structured(allocator, value);
}

/// Executes the zig coverage baseline workflow and returns an allocator-owned structured result.
pub fn zigCoverageBaseline(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var input = readEvidenceInput(a, allocator, args, "zig_coverage_baseline", "coverage", "path", "content", true) catch |err| return evidenceInputError(a, allocator, "zig_coverage_baseline", args, "coverage", err);
    defer input.deinit(allocator);
    var set = coverage_usecase.map(allocator, .{
        .bytes = input.bytes,
        .source_kind = input.source_kind,
        .format = argString(args, "format") orelse "auto",
    }) catch |err| return performanceToolError(allocator, "zig_coverage_baseline", "parse_coverage", err);
    defer set.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var obj = std.json.ObjectMap.empty;
    try putBase(scratch, &obj, a, "zig_coverage_baseline", "Coverage baseline snapshot", "high", &.{
        "Baseline quality depends on the supplied coverage evidence.",
    });
    try obj.put(scratch, "baseline_identity", .{ .string = argString(args, "baseline_id") orelse "workspace-current" });
    try obj.put(scratch, "coverage", try coverageSummaryValue(scratch, set));
    try obj.put(scratch, "files", try coverageFilesValue(scratch, set));
    const value: std.json.Value = .{ .object = obj };
    return maybeWriteArtifact(a, allocator, scratch, args, "zig_coverage_baseline", value, argString(args, "output") orelse default_coverage_baseline, "coverage_baseline", &.{});
}

/// Executes the zig coverage budget check workflow and returns an allocator-owned structured result.
pub fn zigCoverageBudgetCheck(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var input = readEvidenceInput(a, allocator, args, coverage_tool, "coverage", null, null, true) catch |err| return evidenceInputError(a, allocator, coverage_tool, args, "coverage", err);
    defer input.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    // The changed-file budget is scored against the paths the caller names;
    // this read-only tool never asks git (or any other command) for them.
    const changed = changedFilesArg(scratch, args) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidChangedFiles => return support.invalidArgumentResult(allocator, coverage_tool, "changed_files", "array of workspace-relative path strings", "a value that is not a list of strings", "Pass changed_files as a JSON array of workspace-relative paths, then retry."),
    };
    const min_changed_line_rate_bp: usize = @intCast(@max(0, argInt(args, "min_changed_line_rate_bp", 0)));
    if (min_changed_line_rate_bp > 0 and changed.len == 0) return missingArgumentResult(allocator, coverage_tool, "changed_files", "array of workspace-relative paths to score against min_changed_line_rate_bp");
    var budget = coverage_usecase.budget(allocator, .{
        .coverage = .{ .bytes = input.bytes, .source_kind = input.source_kind },
        .changed_files = changed,
        .min_line_rate_bp = @intCast(@max(0, argInt(args, "min_line_rate_bp", 8000))),
        .min_changed_line_rate_bp = min_changed_line_rate_bp,
    }) catch |err| return performanceToolError(allocator, coverage_tool, "coverage_budget", err);
    defer budget.deinit(allocator);
    const value = coverageBudgetValue(scratch, a, budget) catch return error.OutOfMemory;
    var obj = value.object;
    try obj.put(scratch, "changed_file_budget", .{ .string = if (changed.len == 0) "not_evaluated" else if (min_changed_line_rate_bp == 0) "reported_only" else "evaluated" });
    return structured(allocator, .{ .object = obj });
}

/// Reads `changed_files` as the caller wrote it: a JSON array of path strings
/// (the documented form), or one string of comma- or whitespace-separated
/// paths. Absent means no changed files; nothing is looked up elsewhere.
fn changedFilesArg(allocator: std.mem.Allocator, args: ?std.json.Value) error{ OutOfMemory, InvalidChangedFiles }![]const []const u8 {
    const root = args orelse return &.{};
    if (root != .object) return &.{};
    const value = root.object.get("changed_files") orelse return &.{};
    var paths: std.ArrayList([]const u8) = .empty;
    switch (value) {
        .null => {},
        .string => |text| {
            var tokens = std.mem.tokenizeAny(u8, text, ", \t\r\n");
            while (tokens.next()) |token| try paths.append(allocator, token);
        },
        .array => |items| for (items.items) |item| {
            if (item != .string) return error.InvalidChangedFiles;
            const path = std.mem.trim(u8, item.string, " \t\r\n");
            if (path.len > 0) try paths.append(allocator, path);
        },
        else => return error.InvalidChangedFiles,
    }
    return paths.toOwnedSlice(allocator);
}

/// Executes the zig bench discover workflow and returns an allocator-owned structured result.
pub fn zigBenchDiscover(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const value = benchDiscoverValue(arena.allocator(), a, @intCast(result_limits.clampLimit(argInt(args, "limit", 50)))) catch |err| return performanceToolError(allocator, "zig_bench_discover", "scan_workspace", err);
    return structured(allocator, value);
}

/// Invokes zig bench run with caller-owned inputs; command and allocation failures propagate.
pub fn zigBenchRun(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const command_text = argString(args, "command") orelse return missingArgumentResult(allocator, "zig_bench_run", "command", "non-empty command string");
    const output = argString(args, "output") orelse ".zigars-cache/benchmarks/run.json";
    const apply = argBool(args, "apply", false);
    const timeout_ms = toolTimeout(a, args);
    const argv = splitToolArgs(allocator, command_text) catch |err| return splitToolArgsErrorResult(allocator, "zig_bench_run", "command", command_text, err);
    defer freeArgv(allocator, argv);
    // Refuse an unusable output before the command runs, not after.
    const output_abs = resolveArtifactOutput(a, output) catch |err| return workspacePathErrorResult(a, allocator, "zig_bench_run", output, err);
    a.workspace.allocator.free(output_abs);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    if (!apply) {
        var obj = std.json.ObjectMap.empty;
        try putBase(scratch, &obj, a, "zig_bench_run", "Benchmark command preview", "medium", &.{
            "The benchmark command is not executed until apply=true.",
        });
        try obj.put(scratch, "command_argv", try argvValue(scratch, argv));
        try obj.put(scratch, "output", .{ .string = output });
        try obj.put(scratch, "applied", .{ .bool = false });
        try obj.put(scratch, "requires_apply", .{ .bool = true });
        try obj.put(scratch, "preimage_identity", preimageIdentityForPath(a, scratch, output) catch .null);
        return structured(allocator, .{ .object = obj });
    }
    // An output that cannot be a file (an existing directory) is refused
    // before the command runs, so its evidence is not lost after the run.
    const preimage_identity = outputPreimage(a, scratch, output) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return artifactWriteErrorResult(a, allocator, "zig_bench_run", output, err),
    };
    const result = runUserCommand(allocator, a, argv, timeout_ms) catch |err| {
        const value = commandErrorValue(scratch, "benchmark command", argv, a.workspace.root, timeout_ms, err) catch return error.OutOfMemory;
        return structured(allocator, value);
    };
    defer result.deinit(allocator);
    var parsed = benchmark_model.parseText(allocator, result.stdout) catch BenchSet{};
    defer parsed.deinit(allocator);
    const value = benchRunArtifactValue(scratch, a, argv, timeout_ms, result, parsed) catch return error.OutOfMemory;
    const bytes = serializeAlloc(scratch, value) catch return error.OutOfMemory;
    writeAndRegisterArtifact(a, scratch, output, bytes, "zig_bench_run", "benchmark_run", argv, "caller_command", "", "", "benchmark run evidence") catch |err| return artifactWriteErrorResult(a, allocator, "zig_bench_run", output, err);
    var obj = value.object;
    try obj.put(scratch, "artifact_identity", artifactIdentityValue(scratch, a, output, bytes) catch .null);
    try obj.put(scratch, "preimage_identity", preimage_identity);
    try obj.put(scratch, "output", .{ .string = output });
    try obj.put(scratch, "applied", .{ .bool = true });
    try obj.put(scratch, "requires_apply", .{ .bool = false });
    return structured(allocator, .{ .object = obj });
}

/// Executes the zig bench baseline workflow and returns an allocator-owned structured result.
pub fn zigBenchBaseline(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    // `current` is the documented alternative spelling of `results`.
    const input_field = if (argString(args, "results") == null and argString(args, "current") != null) "current" else "results";
    var input = readEvidenceInput(a, allocator, args, "zig_bench_baseline", input_field, null, null, true) catch |err| return evidenceInputError(a, allocator, "zig_bench_baseline", args, input_field, err);
    defer input.deinit(allocator);
    var set = benchmark_usecase.parse(allocator, .{
        .bytes = input.bytes,
        .source_kind = input.source_kind,
    }) catch |err| return performanceToolError(allocator, "zig_bench_baseline", "parse_results", err);
    defer set.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var obj = std.json.ObjectMap.empty;
    try putBase(scratch, &obj, a, "zig_bench_baseline", "Benchmark baseline snapshot", "high", &.{
        "Baseline quality depends on stable machine state and benchmark determinism.",
    });
    try obj.put(scratch, "baseline_identity", .{ .string = argString(args, "baseline_id") orelse "workspace-current" });
    // Recorded as provenance only; the command is never run here.
    try obj.put(scratch, "command", stringOrNull(argString(args, "command")));
    try obj.put(scratch, "benchmarks", try benchSamplesValue(scratch, set));
    try obj.put(scratch, "benchmark_count", .{ .integer = @intCast(set.samples.items.len) });
    return maybeWriteArtifact(a, allocator, scratch, args, "zig_bench_baseline", .{ .object = obj }, argString(args, "output") orelse default_bench_baseline, "benchmark_baseline", &.{});
}

/// Executes the zig benchmark history workflow and returns an allocator-owned structured result.
pub fn zigBenchmarkHistory(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const path = argString(args, "path") orelse default_bench_history;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var obj = std.json.ObjectMap.empty;
    try putBase(scratch, &obj, a, "zig_benchmark_history", "Benchmark history artifact read", "medium", &.{
        "History is caller-maintained; missing files are reported as empty history.",
    });
    try obj.put(scratch, "path", .{ .string = path });
    const bytes = a.workspace.readFileAlloc(a.io, path, max_evidence_bytes) catch |err| switch (err) {
        error.FileNotFound => {
            try obj.put(scratch, "history", try stringArrayValue(scratch, &.{}));
            try obj.put(scratch, "history_count", .{ .integer = 0 });
            try obj.put(scratch, "artifact_status", .{ .string = "missing" });
            return structured(allocator, .{ .object = obj });
        },
        else => return workspacePathErrorResult(a, allocator, "zig_benchmark_history", path, err),
    };
    defer allocator.free(bytes);
    const parsed = std.json.parseFromSlice(std.json.Value, scratch, bytes, .{}) catch null;
    if (parsed) |p| {
        try obj.put(scratch, "history", p.value);
        try obj.put(scratch, "history_count", .{ .integer = @intCast(jsonArrayLength(p.value)) });
    } else {
        try obj.put(scratch, "history", .{ .string = bytes });
        try obj.put(scratch, "history_count", .{ .integer = 1 });
    }
    try obj.put(scratch, "artifact_status", .{ .string = "present" });
    return structured(allocator, .{ .object = obj });
}

/// Executes the zig bench compare workflow and returns an allocator-owned structured result.
pub fn zigBenchCompare(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var current_input = readEvidenceInput(a, allocator, args, "zig_bench_compare", "current", null, null, true) catch |err| return evidenceInputError(a, allocator, "zig_bench_compare", args, "current", err);
    defer current_input.deinit(allocator);
    var baseline_input = readEvidenceInput(a, allocator, args, "zig_bench_compare", "baseline", null, null, true) catch |err| return evidenceInputError(a, allocator, "zig_bench_compare", args, "baseline", err);
    defer baseline_input.deinit(allocator);
    var outcome = benchmark_usecase.compareEvaluated(allocator, .{
        .current = .{ .bytes = current_input.bytes, .source_kind = current_input.source_kind },
        .baseline = .{ .bytes = baseline_input.bytes, .source_kind = baseline_input.source_kind },
        .threshold_pct = @max(0, argInt(args, "threshold_pct", 5)),
    }) catch |err| return performanceToolError(allocator, "zig_bench_compare", "compare_benchmarks", err);
    defer outcome.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const value = benchCompareValue(arena.allocator(), a, outcome) catch return error.OutOfMemory;
    return structured(allocator, value);
}

/// Compares benchmark evidence against a regression threshold and optionally persists a one-shot gate session.
pub fn zigBenchRegressionGate(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var current_input = readEvidenceInput(a, allocator, args, "zig_bench_regression_gate", "current", null, null, true) catch |err| return evidenceInputError(a, allocator, "zig_bench_regression_gate", args, "current", err);
    defer current_input.deinit(allocator);
    var baseline_input = readEvidenceInput(a, allocator, args, "zig_bench_regression_gate", "baseline", null, null, true) catch |err| return evidenceInputError(a, allocator, "zig_bench_regression_gate", args, "baseline", err);
    defer baseline_input.deinit(allocator);
    var outcome = benchmark_usecase.compareEvaluated(allocator, .{
        .current = .{ .bytes = current_input.bytes, .source_kind = current_input.source_kind },
        .baseline = .{ .bytes = baseline_input.bytes, .source_kind = baseline_input.source_kind },
        .threshold_pct = @max(0, argInt(args, "threshold_pct", 5)),
    }) catch |err| return performanceToolError(allocator, "zig_bench_regression_gate", "compare_benchmarks", err);
    defer outcome.deinit(allocator);
    const comparison = outcome.comparison;
    // A gate that measured nothing has not passed: disjoint benchmark names or
    // zero baselines leave no evidence either way.
    const gate_passed = outcome.passed();
    const gate_event = if (gate_passed)
        "benchmark regression gate passed"
    else if (outcome.evaluated_count == 0)
        "benchmark regression gate failed: no benchmark could be compared against the baseline"
    else
        "benchmark regression gate failed";

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const apply = argBool(args, "apply", false);
    const now = unixMs(a);
    const session_id = if (argString(args, "session_id")) |id|
        id
    else
        try std.fmt.allocPrint(scratch, "bench-gate-{x}", .{std.hash.Wyhash.hash(0, current_input.bytes) ^ std.hash.Wyhash.hash(1, baseline_input.bytes)});
    const comparison_value = try benchCompareValue(scratch, a, outcome);

    var events = std.json.Array.init(scratch);
    try events.append(try sessions.eventValue(scratch, "evaluated", gate_event, now));
    var validation = std.json.ObjectMap.empty;
    try validation.put(scratch, "passed", .{ .bool = gate_passed });
    try validation.put(scratch, "outcome", .{ .string = outcome.status() });
    try validation.put(scratch, "threshold_pct", .{ .integer = comparison.threshold_pct });
    try validation.put(scratch, "compared_count", .{ .integer = @intCast(comparison.compared_count) });
    try validation.put(scratch, "evaluated_count", .{ .integer = @intCast(outcome.evaluated_count) });
    try validation.put(scratch, "regression_count", .{ .integer = @intCast(comparison.regressions.items.len) });
    try validation.put(scratch, "worst_regression_pct", .{ .float = comparison.worst_regression_pct });

    const envelope = try sessions.envelopeValue(scratch, .{
        .id = session_id,
        .kind = bench_gate_session_kind,
        .status = if (gate_passed) "completed" else "failed",
        .workspace_root = a.context.workspace.root,
        .created_at = now,
        .updated_at = now,
        .events = .{ .array = events },
        .validation = .{ .object = validation },
    });
    var obj = envelope.object;
    try obj.put(scratch, "tool", .{ .string = "zig_bench_regression_gate" });
    try obj.put(scratch, "comparison", comparison_value);
    try obj.put(scratch, "one_shot", .{ .bool = true });
    try obj.put(scratch, "resumable", .{ .bool = false });
    try obj.put(scratch, "applied", .{ .bool = apply });
    try obj.put(scratch, "requires_apply", .{ .bool = !apply });
    if (apply) {
        const path = sessions.appendSnapshot(scratch, a.context.workspace_store, bench_gate_session_kind, session_id, .{ .object = obj }, "performance.bench_regression_gate_session") catch |err| return workspacePathErrorResult(a, allocator, "zig_bench_regression_gate", sessions.session_root, err);
        try obj.put(scratch, "session_path", .{ .string = path });
    } else {
        try obj.put(scratch, "session_path", .{ .string = try sessions.sessionPath(scratch, bench_gate_session_kind, session_id) });
    }
    return structured(allocator, .{ .object = obj });
}

/// Executes the zig perf budget check workflow and returns an allocator-owned structured result.
pub fn zigPerfBudgetCheck(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const input_field = if (argString(args, "comparison") != null) "comparison" else if (argString(args, "results") != null) "results" else "comparison";
    // No evidence is a missing argument, not a budget that passed.
    var input = readEvidenceInput(a, allocator, args, "zig_perf_budget_check", input_field, null, null, true) catch |err| return evidenceInputError(a, allocator, "zig_perf_budget_check", args, input_field, err);
    defer input.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const max_regression_pct: f64 = @floatFromInt(@max(0, argInt(args, "max_regression_pct", 5)));
    const budget = benchmark_usecase.budget(scratch, .{
        .comparison = input.bytes,
        .max_regression_pct = max_regression_pct,
    }) catch |err| return comparisonEvidenceError(allocator, "zig_perf_budget_check", err);
    var obj = std.json.ObjectMap.empty;
    try putBase(scratch, &obj, a, "zig_perf_budget_check", "Performance comparison budget check", "medium", &.{
        "Budget check is only as complete as the supplied benchmark comparison evidence.",
        "Reported regressions pass only when the evidence shows the worst one within max_regression_pct; regressions without a magnitude are over budget.",
    });
    try obj.put(scratch, "status", .{ .string = budget.status() });
    try obj.put(scratch, "max_regression_pct", .{ .float = max_regression_pct });
    try obj.put(scratch, "regression_count", .{ .integer = @intCast(budget.summary.regression_count) });
    try obj.put(scratch, "worst_regression_pct", if (budget.summary.worst_regression_pct) |worst| .{ .float = worst } else .null);
    try obj.put(scratch, "passed", .{ .bool = budget.passed() });
    return structured(allocator, .{ .object = obj });
}

/// Executes the zig profile regression workflow and returns an allocator-owned structured result.
pub fn zigProfileRegression(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var input = readEvidenceInput(a, allocator, args, "zig_profile_regression", "comparison", null, null, true) catch |err| return evidenceInputError(a, allocator, "zig_profile_regression", args, "comparison", err);
    defer input.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const backend = argString(args, "backend") orelse "samply";
    const threshold_pct = @max(0, argInt(args, "threshold_pct", 5));
    const plan = benchmark_usecase.planProfileRegression(scratch, .{
        .comparison = input.bytes,
        .backend = backend,
        .threshold_pct = @floatFromInt(threshold_pct),
    }) catch |err| return comparisonEvidenceError(allocator, "zig_profile_regression", err);
    var obj = std.json.ObjectMap.empty;
    try putBase(scratch, &obj, a, "zig_profile_regression", "Regression-focused profiling plan", "medium", &.{
        "This tool plans profiling only; capture tools remain explicit and apply-gated.",
    });
    try obj.put(scratch, "backend", .{ .string = backend });
    try obj.put(scratch, "command", stringOrNull(argString(args, "command")));
    try obj.put(scratch, "threshold_pct", .{ .integer = threshold_pct });
    try obj.put(scratch, "reported_regression_count", .{ .integer = @intCast(plan.summary.regression_count) });
    try obj.put(scratch, "regression_count", .{ .integer = @intCast(plan.summary.over_threshold_count) });
    try obj.put(scratch, "needs_profile", .{ .bool = plan.needsProfile() });
    try obj.put(scratch, "recommended_tools", try stringArrayValue(scratch, plan.recommendedTools()));
    try obj.put(scratch, "stop_condition", .{ .string = "Capture a focused profile only for benchmarks whose comparison evidence still exceeds the configured regression threshold." });
    return structured(allocator, .{ .object = obj });
}

/// Executes the zig samply record workflow and returns an allocator-owned structured result.
pub fn zigSamplyRecord(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (a.context.platform.is_windows) return unsupportedBackendResult(a, allocator, "samply", "record", "Samply recording is not supported by zigars on this platform.");
    const command_text = argString(args, "command") orelse return missingArgumentResult(allocator, "zig_samply_record", "command", "non-empty command string");
    const samply_path = support.backendArg(a, args, "samply_path", "samply") orelse return support.backendArgRejectedResult(a, allocator, "zig_samply_record", args, "samply_path", "samply");
    const output = argString(args, "output") orelse default_samply_profile;
    const apply = argBool(args, "apply", false);
    const command_argv = splitToolArgs(allocator, command_text) catch |err| return splitToolArgsErrorResult(allocator, "zig_samply_record", "command", command_text, err);
    defer freeArgv(allocator, command_argv);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const output_abs = resolveArtifactOutput(a, output) catch |err| return workspacePathErrorResult(a, allocator, "zig_samply_record", output, err);
    defer a.workspace.allocator.free(output_abs);
    const argv = try samplyRecordArgv(scratch, samply_path, output_abs, command_argv);
    if (!apply) return backendPreviewResult(a, allocator, scratch, "zig_samply_record", "samply", "record", argv, output, "Samply profile capture preview");
    const probe = checkBackend(a, scratch, "samply", &.{ samply_path, "--help" }, @min(toolTimeout(a, args), 5000));
    if (!probe.ok) return backendUnavailableResult(allocator, "samply", "record", samply_path, probe.status, "Install samply separately and put it on PATH, or restart zigars with --backend-path samply=<path>; zigars never installs it.");
    ensureParentDir(a, output_abs) catch |err| return workspacePathErrorResult(a, allocator, "zig_samply_record", output, err);
    const run = runUserCommand(allocator, a, argv, toolTimeout(a, args)) catch |err| return backendErrorResult(allocator, "samply", "record", err, "Run the shown samply argv directly to inspect profiler-specific failures.");
    defer run.deinit(allocator);
    if (!run.succeeded()) return commandResultFailure(allocator, scratch, a, "zig_samply_record", argv, toolTimeout(a, args), run);
    return registerExistingArtifactResult(a, allocator, scratch, "zig_samply_record", output, "samply_profile", argv, "samply", "captured Samply profile", true);
}

/// Executes the zig samply summary workflow and returns an allocator-owned structured result.
pub fn zigSamplySummary(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    var input = readEvidenceInput(a, allocator, args, "zig_samply_summary", "profile", "path", "content", true) catch |err| return evidenceInputError(a, allocator, "zig_samply_summary", args, "profile", err);
    defer input.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const value = profileSummaryValue(arena.allocator(), a, "zig_samply_summary", input.bytes, "Samply or Firefox profile summary", @intCast(result_limits.clampLimit(argInt(args, "limit", 20)))) catch |err| return performanceToolError(allocator, "zig_samply_summary", "summarize_profile", err);
    return structured(allocator, value);
}

/// Executes the zig samply import workflow and returns an allocator-owned structured result.
pub fn zigSamplyImport(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var input = readEvidenceInput(a, allocator, args, "zig_samply_import", "profile", "path", "content", true) catch |err| return evidenceInputError(a, allocator, "zig_samply_import", args, "profile", err);
    defer input.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const value = profileImportValue(scratch, a, input.bytes, input.source_kind) catch |err| return performanceToolError(allocator, "zig_samply_import", "import_profile", err);
    return maybeWriteArtifact(a, allocator, scratch, args, "zig_samply_import", value, argString(args, "output") orelse ".zigars-cache/profile/samply/imported.json", "samply_import", &.{});
}

/// Executes the zig samply artifact workflow and returns an allocator-owned structured result.
pub fn zigSamplyArtifact(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    const path = argString(args, "path") orelse return missingArgumentResult(allocator, "zig_samply_artifact", "path", "workspace profile artifact path");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    return registerExistingArtifactResult(a, allocator, arena.allocator(), "zig_samply_artifact", path, "samply_profile", &.{}, "samply", "registered Samply profile artifact", argBool(args, "apply", false));
}

/// Executes the zig profile open workflow and returns an allocator-owned structured result.
pub fn zigProfileOpen(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const path = argString(args, "path") orelse return missingArgumentResult(allocator, "zig_profile_open", "path", "workspace profile artifact path");
    const resolved = a.workspace.resolve(path) catch |err| return workspacePathErrorResult(a, allocator, "zig_profile_open", path, err);
    defer a.workspace.allocator.free(resolved);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const abs_path = try scratch.dupe(u8, resolved);
    var obj = std.json.ObjectMap.empty;
    try putBase(scratch, &obj, a, "zig_profile_open", "Profile viewer launch plan", "high", &.{
        "zigars does not launch GUI viewers; the returned command is informational.",
    });
    try obj.put(scratch, "path", .{ .string = path });
    try obj.put(scratch, "abs_path", .{ .string = abs_path });
    try obj.put(scratch, "viewer", .{ .string = argString(args, "viewer") orelse "system default or profiler UI" });
    try obj.put(scratch, "launches_viewer", .{ .bool = false });
    try obj.put(scratch, "recommended_action", .{ .string = "Open the artifact with the selected profiler UI outside zigars." });
    return structured(allocator, .{ .object = obj });
}

/// Executes the zig tracy plan workflow and returns an allocator-owned structured result.
pub fn zigTracyPlan(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const value = tracyPlanValue(arena.allocator(), a, @intCast(result_limits.clampLimit(argInt(args, "limit", 50)))) catch |err| return performanceToolError(allocator, "zig_tracy_plan", "scan_workspace", err);
    return structured(allocator, value);
}

/// Executes the zig tracy probe workflow and returns an allocator-owned structured result.
pub fn zigTracyProbe(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const tracy_path = support.backendArg(a, args, "tracy_capture_path", "tracy-capture") orelse return support.backendArgRejectedResult(a, allocator, "zig_tracy_probe", args, "tracy_capture_path", "tracy-capture");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var obj = std.json.ObjectMap.empty;
    try putBase(scratch, &obj, a, "zig_tracy_probe", "Tracy capture backend probe", "high", &.{
        "Tracy is an optional external backend and is never installed by zigars.",
    });
    if (!argBool(args, "probe_backend", false)) {
        try obj.put(scratch, "backend_status", try backendStatusValue(scratch, "tracy-capture", false, "not_probed", "pass probe_backend=true to run tracy-capture --help", tracy_path));
        return structured(allocator, .{ .object = obj });
    }
    const probe = checkBackend(a, scratch, "tracy-capture", &.{ tracy_path, "--help" }, @min(toolTimeout(a, args), 5000));
    try obj.put(scratch, "backend_status", try backendStatusValue(scratch, "tracy-capture", probe.ok, probe.status, probe.resolution, tracy_path));
    return structured(allocator, .{ .object = obj });
}

/// Executes the zig tracy capture workflow and returns an allocator-owned structured result.
pub fn zigTracyCapture(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (a.context.platform.is_windows) return unsupportedBackendResult(a, allocator, "tracy-capture", "capture", "Tracy capture is not supported by zigars on this platform.");
    const tracy_path = support.backendArg(a, args, "tracy_capture_path", "tracy-capture") orelse return support.backendArgRejectedResult(a, allocator, "zig_tracy_capture", args, "tracy_capture_path", "tracy-capture");
    const output = argString(args, "output") orelse default_tracy_profile;
    const output_abs = resolveArtifactOutput(a, output) catch |err| return workspacePathErrorResult(a, allocator, "zig_tracy_capture", output, err);
    defer a.workspace.allocator.free(output_abs);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const argv = try tracyCaptureArgv(scratch, tracy_path, output_abs, argString(args, "address") orelse "127.0.0.1", std.math.clamp(argInt(args, "port", 8086), 1, 65535), std.math.clamp(argInt(args, "seconds", 5), 1, 3600));
    if (!argBool(args, "apply", false)) return backendPreviewResult(a, allocator, scratch, "zig_tracy_capture", "tracy-capture", "capture", argv, output, "Tracy capture preview");
    const probe = checkBackend(a, scratch, "tracy-capture", &.{ tracy_path, "--help" }, @min(toolTimeout(a, args), 5000));
    if (!probe.ok) return backendUnavailableResult(allocator, "tracy-capture", "capture", tracy_path, probe.status, "Install Tracy capture tooling separately and put it on PATH, or restart zigars with --backend-path tracy-capture=<path>.");
    ensureParentDir(a, output_abs) catch |err| return workspacePathErrorResult(a, allocator, "zig_tracy_capture", output, err);
    const run = runCommand(allocator, a, argv, toolTimeout(a, args)) catch |err| return backendErrorResult(allocator, "tracy-capture", "capture", err, "Run the shown tracy-capture argv directly to inspect backend-specific failures.");
    defer run.deinit(allocator);
    if (!run.succeeded()) return commandResultFailure(allocator, scratch, a, "zig_tracy_capture", argv, toolTimeout(a, args), run);
    return registerExistingArtifactResult(a, allocator, scratch, "zig_tracy_capture", output, "tracy_capture", argv, "tracy-capture", "captured Tracy trace", true);
}

/// Executes the zig tracy artifacts workflow and returns an allocator-owned structured result.
pub fn zigTracyArtifacts(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    const path = argString(args, "path") orelse return missingArgumentResult(allocator, "zig_tracy_artifacts", "path", "workspace Tracy artifact path");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    return registerExistingArtifactResult(a, allocator, arena.allocator(), "zig_tracy_artifacts", path, "tracy_capture", &.{}, "tracy-capture", "registered Tracy trace artifact", argBool(args, "apply", false));
}

/// Executes the zig tracy hints workflow and returns an allocator-owned structured result.
pub fn zigTracyHints(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var obj = std.json.ObjectMap.empty;
    try putBase(scratch, &obj, a, "zig_tracy_hints", "Tracy instrumentation hints", "medium", &.{
        "Hints are advisory and do not modify source.",
    });
    var hints = std.json.Array.init(scratch);
    if (argString(args, "profile")) |profile| if (std.mem.indexOf(u8, profile, "hot") != null) try hints.append(try hintValue(scratch, "profile_hotspot", "Add a Tracy zone around the hottest function or loop identified by the profile."));
    if (argString(args, "bench")) |bench| if (std.mem.indexOf(u8, bench, "regression") != null) try hints.append(try hintValue(scratch, "benchmark_regression", "Place Tracy zones around the regressed benchmark setup, iteration body, and teardown paths."));
    if (hints.items.len == 0) {
        try hints.append(try hintValue(scratch, "entrypoints", "Instrument benchmark entrypoints before adding fine-grained zones."));
        try hints.append(try hintValue(scratch, "allocations", "Add counters around allocator-heavy paths when benchmark output suggests memory-driven variance."));
    }
    try obj.put(scratch, "hints", .{ .array = hints });
    try obj.put(scratch, "hint_count", .{ .integer = @intCast(hints.items.len) });
    return structured(allocator, .{ .object = obj });
}

/// Executes the zig perf evidence pack workflow and returns an allocator-owned structured result.
pub fn zigPerfEvidencePack(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var obj = std.json.ObjectMap.empty;
    try putBase(scratch, &obj, a, "zig_perf_evidence_pack", "Performance evidence bundle", "medium", &.{
        "Evidence pack stores supplied evidence and pointers; it does not run validation.",
    });
    var evidence = std.json.Array.init(scratch);
    var provided_count: usize = 0;
    for ([_][]const u8{ "coverage", "benchmarks", "samply", "tracy", "flamegraph", "validation" }) |name| {
        if (try appendEvidencePointer(scratch, &evidence, name, argString(args, name))) provided_count += 1;
    }
    try obj.put(scratch, "evidence", .{ .array = evidence });
    // Count what the caller supplied, not the slots: an empty pack is not ready.
    try obj.put(scratch, "evidence_slot_count", .{ .integer = @intCast(evidence.items.len) });
    try obj.put(scratch, "evidence_count", .{ .integer = @intCast(provided_count) });
    try obj.put(scratch, "status", .{ .string = if (provided_count > 0) "evidence_supplied" else "no_evidence" });
    try obj.put(scratch, "ready_for_review", .{ .bool = provided_count > 0 });
    return maybeWriteArtifact(a, allocator, scratch, args, "zig_perf_evidence_pack", .{ .object = obj }, argString(args, "output") orelse default_perf_evidence, "performance_evidence_pack", &.{});
}

const fakes = @import("../../../testing/fakes/root.zig");

/// Returns a typed context backed by this fixture or runtime state.
fn performanceTestContext(
    command_runner: *fakes.FakeCommandRunner,
    workspace_store: *fakes.FakeWorkspaceStore,
    workspace_scanner: *fakes.FakeWorkspaceScanner,
    backend_probe: ?*fakes.FakeBackendProbe,
    artifact_store: ?*fakes.FakeArtifactStore,
    platform: app_context.PlatformView,
) app_context.PerformanceContext {
    return .{
        .workspace = .{ .root = "/repo", .cache_root = "/repo/.zigars-cache" },
        .tool_paths = .{ .zig = "zig", .zls = "zls", .zflame = "zflame", .diff_folded = "diff-folded" },
        .timeouts = .{ .command_ms = 1000, .zls_ms = 1000 },
        .platform = platform,
        .command_runner = command_runner.port(),
        .workspace_store = workspace_store.port(),
        .workspace_scanner = workspace_scanner.port(),
        .backend_probe = if (backend_probe) |probe| probe.port() else null,
        .artifact_store = if (artifact_store) |store| store.port() else null,
    };
}

/// Parses argument input using caller-provided storage; malformed input and allocation failures propagate.
fn parsedArgs(allocator: std.mem.Allocator, text: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, allocator, text, .{});
}

/// Implements command request workflow logic using caller-owned inputs.
fn commandRequest(argv: []const []const u8, timeout_ms: u64) ports.CommandRequest {
    return .{
        .argv = argv,
        .cwd = "/repo",
        .timeout_ms = timeout_ms,
        .max_stdout_bytes = support.command_output_limit,
        .max_stderr_bytes = support.command_output_limit,
        .provenance = "arch110-workflow-command",
    };
}

/// Builds preimage identity metadata for the requested workspace path.
fn expectMissingPreimage(workspace: *fakes.FakeWorkspaceStore, path: []const u8) !void {
    try workspace.expectReadError(.{
        .path = path,
        .max_bytes = max_evidence_bytes,
        .provenance = "arch110-workflow-read",
    }, error.FileNotFound);
}

/// Implements expect resolve output workflow logic using caller-owned inputs.
fn expectResolveOutput(workspace: *fakes.FakeWorkspaceStore, path: []const u8, abs_path: []const u8) !void {
    try workspace.expectResolve(.{
        .path = path,
        .for_output = true,
        .provenance = "arch110-workflow-resolve-output",
    }, abs_path);
}

/// Implements expect resolve input workflow logic using caller-owned inputs.
fn expectResolveInput(workspace: *fakes.FakeWorkspaceStore, path: []const u8, abs_path: []const u8) !void {
    try workspace.expectResolve(.{
        .path = path,
        .provenance = "arch110-workflow-resolve",
    }, abs_path);
}

/// Implements expect artifact record workflow logic using caller-owned inputs.
fn expectArtifactRecord(
    allocator: std.mem.Allocator,
    store: *fakes.FakeArtifactStore,
    path: []const u8,
    producer: []const u8,
    artifact_kind: []const u8,
    argv: []const []const u8,
    backend: []const u8,
    backend_version: []const u8,
    target: []const u8,
    notes: []const u8,
) !void {
    const abs_path = try std.fmt.allocPrint(allocator, "/repo/{s}", .{path});
    try store.expectRecordWorkspace(.{
        .path = path,
        .producer = producer,
        .artifact_kind = artifact_kind,
        .command_argv = argv,
        .backend_name = backend,
        .backend_version = backend_version,
        .target = target,
        .notes = notes,
        .toolchain = .{
            .zig_path = "zig",
            .zls_path = "zls",
            .zflame_path = "zflame",
            .diff_folded_path = "diff-folded",
        },
        .indexed_at_unix_ms = 0,
    }, .{
        .path = path,
        .abs_path = abs_path,
        .bytes = 0,
        .sha256 = "sha256",
        .indexed_at_unix_ms = 0,
    });
}

test "performance command workflows execute and register coverage and benchmark artifacts" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    var artifacts_fake = fakes.FakeArtifactStore.init(std.testing.allocator);
    defer artifacts_fake.deinit();

    const context = performanceTestContext(&commands, &workspace, &scanner, null, &artifacts_fake, .{});
    var app = App.init(context, allocator);

    var coverage_args = try parsedArgs(allocator,
        \\{"command":"zig test --coverage","output":"coverage/run.json","target":"native","coverage_backend":"kcov","coverage_artifacts":"kcov-out","apply":true}
    );
    defer coverage_args.deinit();
    const coverage_argv = &.{ "zig", "test", "--coverage" };
    const coverage_run = CommandRunResult{
        .term = .{ .exited = 0 },
        .stdout = "coverage ok\n",
        .stderr = "",
        .duration_ms = 12,
    };
    const coverage_command_value = try commandResultValue(allocator, "coverage command", coverage_argv, "/repo", 1000, coverage_run);
    const coverage_artifact_value = try coverageRunArtifactValue(allocator, &app, coverage_args.value, coverage_command_value);
    const coverage_bytes = try serializeAlloc(allocator, coverage_artifact_value);

    try commands.expectRun(commandRequest(coverage_argv, 1000), .{
        .exit_code = 0,
        .stdout = "coverage ok\n",
        .stderr = "",
        .duration_ms = 12,
    });
    try expectResolveOutput(&workspace, "coverage/run.json", "/repo/coverage/run.json");
    try expectMissingPreimage(&workspace, "coverage/run.json");
    try workspace.expectWrite(.{
        .path = "coverage/run.json",
        .bytes = coverage_bytes,
        .create_parent_dirs = true,
        .replace_existing = true,
        .provenance = "arch110-workflow-write",
    }, .{ .bytes_written = coverage_bytes.len });
    try expectResolveOutput(&workspace, "coverage/run.json", "/repo/coverage/run.json");
    try expectArtifactRecord(allocator, &artifacts_fake, "coverage/run.json", "zig_coverage_run", "coverage_run", coverage_argv, "kcov", "", "native", "coverage run evidence");
    try expectResolveOutput(&workspace, "coverage/run.json", "/repo/coverage/run.json");

    const coverage_result = try zigCoverageRun(&app, allocator, coverage_args.value);
    try std.testing.expect(!coverage_result.is_error);
    try std.testing.expect(coverage_result.value.object.get("applied").?.bool);

    var bench_args = try parsedArgs(allocator,
        \\{"command":"zig build bench","output":"bench/run.json","apply":true}
    );
    defer bench_args.deinit();
    const bench_argv = &.{ "zig", "build", "bench" };
    const bench_run = CommandRunResult{
        .term = .{ .exited = 0 },
        .stdout = "parseJson 25 ns\nrender 1.5 ms\n",
        .stderr = "",
        .duration_ms = 31,
    };
    const parsed = try benchmark_model.parseText(allocator, bench_run.stdout);
    const bench_value = try benchRunArtifactValue(allocator, &app, bench_argv, 1000, bench_run, parsed);
    const bench_bytes = try serializeAlloc(allocator, bench_value);

    try commands.expectRun(commandRequest(bench_argv, 1000), .{
        .exit_code = 0,
        .stdout = bench_run.stdout,
        .stderr = "",
        .duration_ms = 31,
    });
    try expectResolveOutput(&workspace, "bench/run.json", "/repo/bench/run.json");
    try expectMissingPreimage(&workspace, "bench/run.json");
    try workspace.expectWrite(.{
        .path = "bench/run.json",
        .bytes = bench_bytes,
        .create_parent_dirs = true,
        .replace_existing = true,
        .provenance = "arch110-workflow-write",
    }, .{ .bytes_written = bench_bytes.len });
    try expectResolveOutput(&workspace, "bench/run.json", "/repo/bench/run.json");
    try expectArtifactRecord(allocator, &artifacts_fake, "bench/run.json", "zig_bench_run", "benchmark_run", bench_argv, "caller_command", "", "", "benchmark run evidence");
    try expectResolveOutput(&workspace, "bench/run.json", "/repo/bench/run.json");

    const bench_result = try zigBenchRun(&app, allocator, bench_args.value);
    try std.testing.expect(!bench_result.is_error);
    try std.testing.expectEqual(@as(i64, 2), bench_result.value.object.get("benchmark_count").?.integer);

    // The coverage and benchmark commands are caller-chosen argv, so they
    // run with the allowlisted environment even under --inherit-env
    // (docs/security-model.md), like zig_profile_run.
    const command_calls = commands.calls();
    try std.testing.expect(command_calls.len >= 2);
    for (command_calls[command_calls.len - 2 ..]) |call| try std.testing.expectEqual(ports.EnvPolicy.untrusted, call.env);

    try commands.verify();
    try workspace.verify();
    try scanner.verify();
    try artifacts_fake.verify();
}

test "bench regression gate is preview-only unless apply is set" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();

    const context = performanceTestContext(&commands, &workspace, &scanner, null, null, .{});
    var app = App.init(context, allocator);
    var args = try parsedArgs(allocator,
        \\{"current":"parse 120 ns\n","baseline":"parse 100 ns\n","threshold_pct":5,"session_id":"gate-1","apply":false}
    );
    defer args.deinit();

    const result = try zigBenchRegressionGate(&app, allocator, args.value);
    try std.testing.expect(!result.is_error);
    try std.testing.expectEqualStrings("zig_bench_regression_gate", result.value.object.get("tool").?.string);
    try std.testing.expectEqualStrings("failed", result.value.object.get("status").?.string);
    try std.testing.expect(!result.value.object.get("applied").?.bool);
    try std.testing.expect(result.value.object.get("requires_apply").?.bool);
    try std.testing.expectEqualStrings(".zigars-cache/sessions/bench_regression_gate/gate-1.jsonl", result.value.object.get("session_path").?.string);
    try workspace.verify();
    try commands.verify();
}

test "coverage budget check tolerates negative thresholds and huge coverage counts" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    const context = performanceTestContext(&commands, &workspace, &scanner, null, null, .{});
    var app = App.init(context, allocator);

    // DoS payload: a negative budget bp traps on the unsigned `@intCast` pre-fix,
    // while huge JSON line counts overflow the `covered * 10000` rate multiply.
    // zig_coverage_budget_check is read-only (no apply gate).
    var args = try parsedArgs(allocator,
        \\{"coverage":"{\"files\":[{\"path\":\"a.zig\",\"total_lines\":2000000000000000,\"covered_lines\":2000000000000000}]}","min_line_rate_bp":-1,"min_changed_line_rate_bp":-1}
    );
    defer args.deinit();
    const result = try zigCoverageBudgetCheck(&app, allocator, args.value);
    try std.testing.expect(!result.is_error);
    // Negative minimums clamp to 0, so full coverage trivially passes.
    try std.testing.expect(result.value.object.get("passed").?.bool);
    try std.testing.expectEqual(@as(i64, 0), result.value.object.get("min_line_rate_bp").?.integer);
    try std.testing.expectEqual(@as(i64, 10000), result.value.object.get("line_rate_bp").?.integer);
    try commands.verify();
    try workspace.verify();
}

test "coverage map clamps overflowing line counts so projection does not trap" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    const context = performanceTestContext(&commands, &workspace, &scanner, null, null, .{});
    var app = App.init(context, allocator);

    // DoS payload: two distinct files, each with line counts near i64 max. The
    // coverage model accumulates totals with saturating adds (`+|`), so
    // `set.total` climbs above maxInt(i64) (9.2e18) while staying below
    // maxInt(usize). The aggregate `coverageSummaryValue` cast `@intCast(i64,
    // set.total)` then trapped ("integer does not fit") under ReleaseSafe pre-fix,
    // crashing the read-only zig_coverage_map tool. Clamping to maxInt(i64) keeps
    // the projection finite and structured. Per-file counts (9e18) still fit i64
    // and round-trip exactly; only the saturated aggregate is capped.
    var args = try parsedArgs(allocator,
        \\{"content":"{\"files\":[{\"path\":\"a.zig\",\"total_lines\":9000000000000000000,\"covered_lines\":9000000000000000000},{\"path\":\"b.zig\",\"total_lines\":9000000000000000000,\"covered_lines\":9000000000000000000}]}"}
    );
    defer args.deinit();
    const result = try zigCoverageMap(&app, allocator, args.value);
    try std.testing.expect(!result.is_error);
    const coverage = result.value.object.get("coverage").?.object;
    // Aggregate saturated above i64 max, so the cast clamps to maxInt(i64).
    try std.testing.expectEqual(@as(i64, std.math.maxInt(i64)), coverage.get("total_lines").?.integer);
    try std.testing.expectEqual(@as(i64, std.math.maxInt(i64)), coverage.get("covered_lines").?.integer);
    // Rate stays capped at 100% (covered == total before saturation).
    try std.testing.expectEqual(@as(i64, 10000), coverage.get("line_rate_bp").?.integer);
    try std.testing.expectEqual(@as(i64, 2), coverage.get("file_count").?.integer);
    // Per-file counts (9e18) still fit i64, so the files projection round-trips them.
    const files = result.value.object.get("files").?.array;
    try std.testing.expectEqual(@as(usize, 2), files.items.len);
    try std.testing.expectEqual(@as(i64, 9000000000000000000), files.items[0].object.get("total_lines").?.integer);
    try std.testing.expectEqual(@as(i64, 9000000000000000000), files.items[0].object.get("covered_lines").?.integer);
    try commands.verify();
    try workspace.verify();
}

test "bench regression gate clamps negative threshold so it does not invert" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    const context = performanceTestContext(&commands, &workspace, &scanner, null, null, .{});
    var app = App.init(context, allocator);

    // DoS/logic payload: a negative threshold makes `pct > threshold` true for an
    // unchanged benchmark (0 > -5), flagging it as a regression and inverting the
    // gate to "failed". Clamping to 0 keeps an unchanged bench passing.
    var args = try parsedArgs(allocator,
        \\{"current":"parse 100 ns\n","baseline":"parse 100 ns\n","threshold_pct":-5,"session_id":"gate-neg","apply":false}
    );
    defer args.deinit();
    const result = try zigBenchRegressionGate(&app, allocator, args.value);
    try std.testing.expect(!result.is_error);
    // A passing one-shot gate reports envelope status "completed".
    try std.testing.expectEqualStrings("completed", result.value.object.get("status").?.string);
    const validation = result.value.object.get("validation").?.object;
    try std.testing.expect(validation.get("passed").?.bool);
    try std.testing.expectEqual(@as(i64, 0), validation.get("threshold_pct").?.integer);
    try std.testing.expectEqual(@as(i64, 0), validation.get("regression_count").?.integer);
    try workspace.verify();
    try commands.verify();
}

test "performance workflows report command errors and parse workspace evidence variants" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    const context = performanceTestContext(&commands, &workspace, &scanner, null, null, .{});
    var app = App.init(context, allocator);

    var error_args = try parsedArgs(allocator,
        \\{"command":"zig test","apply":true}
    );
    defer error_args.deinit();
    try expectResolveOutput(&workspace, ".zigars-cache/coverage/run.json", "/repo/.zigars-cache/coverage/run.json");
    try commands.expectRunError(commandRequest(&.{ "zig", "test" }, 1000), error.Timeout);
    const command_error = try zigCoverageRun(&app, allocator, error_args.value);
    try std.testing.expect(!command_error.value.object.get("ok").?.bool);
    try std.testing.expectEqualStrings("command_error", command_error.value.object.get("kind").?.string);

    var bench_error_args = try parsedArgs(allocator,
        \\{"command":"zig bench","apply":true}
    );
    defer bench_error_args.deinit();
    try expectResolveOutput(&workspace, ".zigars-cache/benchmarks/run.json", "/repo/.zigars-cache/benchmarks/run.json");
    try commands.expectRunError(commandRequest(&.{ "zig", "bench" }, 1000), error.Unavailable);
    const bench_error = try zigBenchRun(&app, allocator, bench_error_args.value);
    try std.testing.expect(!bench_error.value.object.get("ok").?.bool);
    try std.testing.expectEqualStrings("command_error", bench_error.value.object.get("kind").?.string);

    var history_args = try parsedArgs(allocator,
        \\{"path":"bench/history.json"}
    );
    defer history_args.deinit();
    try workspace.expectRead(.{ .path = "bench/history.json", .max_bytes = max_evidence_bytes, .provenance = "arch110-workflow-read" }, "[{\"name\":\"render\"}]");
    const history = try zigBenchmarkHistory(&app, allocator, history_args.value);
    try std.testing.expectEqual(@as(i64, 1), history.value.object.get("history_count").?.integer);

    var text_history_args = try parsedArgs(allocator,
        \\{"path":"bench/history.txt"}
    );
    defer text_history_args.deinit();
    try workspace.expectRead(.{ .path = "bench/history.txt", .max_bytes = max_evidence_bytes, .provenance = "arch110-workflow-read" }, "render 25 ns\n");
    const text_history = try zigBenchmarkHistory(&app, allocator, text_history_args.value);
    try std.testing.expectEqual(@as(i64, 1), text_history.value.object.get("history_count").?.integer);

    var path_args = try parsedArgs(allocator,
        \\{"path":"coverage/lcov.info","format":"lcov"}
    );
    defer path_args.deinit();
    try workspace.expectRead(.{ .path = "coverage/lcov.info", .max_bytes = max_evidence_bytes, .provenance = "arch110-workflow-read" },
        \\SF:src/main.zig
        \\DA:1,1
        \\DA:2,0
        \\end_of_record
        \\
    );
    const mapped = try zigCoverageMap(&app, allocator, path_args.value);
    try std.testing.expectEqual(@as(i64, 2), mapped.value.object.get("coverage").?.object.get("total_lines").?.integer);

    var primary_path_args = try parsedArgs(allocator,
        \\{"coverage":"coverage/current.info"}
    );
    defer primary_path_args.deinit();
    try workspace.expectRead(.{ .path = "coverage/current.info", .max_bytes = max_evidence_bytes, .provenance = "arch110-workflow-read" },
        \\SF:src/main.zig
        \\DA:1,1
        \\end_of_record
        \\
    );
    const budget_from_path = try zigCoverageBudgetCheck(&app, allocator, primary_path_args.value);
    try std.testing.expect(budget_from_path.value.object.get("passed").?.bool);

    const missing_evidence = try zigCoverageMap(&app, allocator, null);
    try std.testing.expect(missing_evidence.is_error);
    try std.testing.expectEqualStrings("missing_required_argument", missing_evidence.value.object.get("code").?.string);

    var denied_path_args = try parsedArgs(allocator,
        \\{"path":"coverage/denied.info"}
    );
    defer denied_path_args.deinit();
    try workspace.expectReadError(.{ .path = "coverage/denied.info", .max_bytes = max_evidence_bytes, .provenance = "arch110-workflow-read" }, error.AccessDenied);
    const denied_evidence = try zigCoverageMap(&app, allocator, denied_path_args.value);
    try std.testing.expect(denied_evidence.is_error);
    // An unreadable in-workspace file is a read failure, not a sandbox violation.
    try std.testing.expectEqualStrings("tool_error", denied_evidence.value.object.get("kind").?.string);
    try std.testing.expectEqualStrings("evidence_read_failed", denied_evidence.value.object.get("code").?.string);

    // A budget check without evidence is a missing argument, never a pass.
    const missing_budget = try zigPerfBudgetCheck(&app, allocator, null);
    try std.testing.expect(missing_budget.is_error);
    try std.testing.expectEqualStrings("missing_required_argument", missing_budget.value.object.get("code").?.string);
    try std.testing.expect(missing_budget.value.object.get("passed") == null);

    var invalid_profile_args = try parsedArgs(allocator,
        \\{"content":"not json"}
    );
    defer invalid_profile_args.deinit();
    const invalid_profile = try zigSamplySummary(&app, allocator, invalid_profile_args.value);
    try std.testing.expect(invalid_profile.is_error);
    try std.testing.expectEqualStrings("tool_error", invalid_profile.value.object.get("kind").?.string);

    try commands.verify();
    try workspace.verify();
    try scanner.verify();
}

test "performance scanner and profile helpers cover discovery summaries and private edges" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    const context = performanceTestContext(&commands, &workspace, &scanner, null, null, .{});
    var app = App.init(context, allocator);

    try workspace.expectScanDirectory(.{ .path = ".", .provenance = "arch110-workflow-scan" }, &.{
        "build.zig",
        "src/main.zig",
        ".zig-cache/generated.zig",
        "README.md",
    });
    try workspace.expectRead(.{ .path = "build.zig", .max_bytes = 128 * 1024, .provenance = "arch110-workflow-read" }, "const zbench = @import(\"zbench\");\n");
    try workspace.expectRead(.{ .path = "src/main.zig", .max_bytes = 128 * 1024, .provenance = "arch110-workflow-read" }, "pub fn main() void {}\n");
    var discover_args = try parsedArgs(allocator, "{\"limit\":3}");
    defer discover_args.deinit();
    const discovered = try zigBenchDiscover(&app, allocator, discover_args.value);
    try std.testing.expectEqual(@as(i64, 1), discovered.value.object.get("suite_count").?.integer);

    try workspace.expectScanDirectory(.{ .path = ".", .provenance = "arch110-workflow-scan" }, &.{
        "src/tracy.zig",
        "src/plain.zig",
    });
    try workspace.expectRead(.{ .path = "src/tracy.zig", .max_bytes = 128 * 1024, .provenance = "arch110-workflow-read" }, "pub fn work() void {\n    TracyCZone();\n}\n");
    try workspace.expectRead(.{ .path = "src/plain.zig", .max_bytes = 128 * 1024, .provenance = "arch110-workflow-read" }, "pub fn plain() void {}\n");
    const tracy_plan = try zigTracyPlan(&app, allocator, discover_args.value);
    try std.testing.expectEqual(@as(i64, 1), tracy_plan.value.object.get("signal_count").?.integer);

    const profile_json =
        \\{"threads":[{"name":"main","samples":{"data":[1,2,3]},"frameTable":{"length":4}},{"samples":[1]}]}
    ;
    var summary_args = try parsedArgs(allocator,
        \\{"content":"{\"threads\":[{\"name\":\"main\",\"samples\":{\"data\":[1,2,3]},\"frameTable\":{\"length\":4}},{\"samples\":[1]}]}","limit":2}
    );
    defer summary_args.deinit();
    const summary = try zigSamplySummary(&app, allocator, summary_args.value);
    try std.testing.expectEqual(@as(i64, 4), summary.value.object.get("sample_count").?.integer);

    const parsed_profile = try std.json.parseFromSlice(std.json.Value, allocator, profile_json, .{});
    defer parsed_profile.deinit();
    try std.testing.expectEqual(@as(usize, 3), profileSamplesCount(parsed_profile.value.object.get("threads").?.array.items[0].object.get("samples").?));
    try std.testing.expectEqual(@as(usize, 0), jsonArrayLength(parsed_profile.value.object.get("threads").?.array.items[0]));
    try std.testing.expectEqual(@as(usize, 2), firstSignalLine("nope\nTracyFrameMark();\n"));
    try std.testing.expectEqual(@as(usize, 1), firstSignalLine("no signals\n"));
    try std.testing.expectEqual(@as(?i64, 7), intField(parsed_profile.value.object, "missing") orelse 7);
    try std.testing.expectEqual(@as(?f64, 2.5), floatField(parsed_profile.value.object, "missing") orelse 2.5);
    try std.testing.expectEqual(@as(?[]const u8, null), stringField(parsed_profile.value.object, "missing"));
    var numbers = std.json.ObjectMap.empty;
    try numbers.put(allocator, "int_float", .{ .float = 9.75 });
    try numbers.put(allocator, "huge_float", .{ .float = 1e308 });
    try numbers.put(allocator, "nan_float", .{ .float = std.math.nan(f64) });
    try numbers.put(allocator, "int_text", .{ .number_string = "42" });
    try numbers.put(allocator, "float_int", .{ .integer = 5 });
    try numbers.put(allocator, "float_text", .{ .number_string = "2.5" });
    try numbers.put(allocator, "bad_text", .{ .number_string = "nan?" });
    try std.testing.expectEqual(@as(?i64, 9), intField(numbers, "int_float"));
    try std.testing.expectEqual(@as(?i64, null), intField(numbers, "huge_float"));
    try std.testing.expectEqual(@as(?i64, null), intField(numbers, "nan_float"));
    try std.testing.expectEqual(@as(?i64, 42), intField(numbers, "int_text"));
    try std.testing.expectEqual(@as(?i64, null), intField(numbers, "bad_text"));
    try std.testing.expectEqual(@as(?f64, 5.0), floatField(numbers, "float_int"));
    try std.testing.expectEqual(@as(?f64, 2.5), floatField(numbers, "float_text"));
    try std.testing.expectEqual(@as(?f64, null), floatField(numbers, "bad_text"));
    try std.testing.expect(containsAny("abc ms", &.{" ms"}));
    const lowered = try asciiLowerAlloc(allocator, "BenchMARK");
    try std.testing.expectEqualStrings("benchmark", lowered);

    try commands.verify();
    try workspace.verify();
    try scanner.verify();
}

test "performance backend workflows cover preview unavailable failed and successful captures" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    var probe = fakes.FakeBackendProbe.init(std.testing.allocator);
    defer probe.deinit();
    var artifacts_fake = fakes.FakeArtifactStore.init(std.testing.allocator);
    defer artifacts_fake.deinit();
    const context = performanceTestContext(&commands, &workspace, &scanner, &probe, &artifacts_fake, .{ .os = "linux", .arch = "x86_64", .is_linux = true });
    var app = App.init(context, allocator);

    // Per-call executables other than the configured one are refused before
    // anything resolves, probes, or runs.
    var custom_tracy_args = try parsedArgs(allocator,
        \\{"probe_backend":true,"tracy_capture_path":"tracy-custom"}
    );
    defer custom_tracy_args.deinit();
    const custom_tracy = try zigTracyProbe(&app, allocator, custom_tracy_args.value);
    try std.testing.expect(custom_tracy.is_error);
    try std.testing.expectEqualStrings("tracy_capture_path", custom_tracy.value.object.get("field").?.string);
    try std.testing.expectEqualStrings("tracy-capture", custom_tracy.value.object.get("configured_path").?.string);
    var custom_samply_args = try parsedArgs(allocator,
        \\{"command":"zig build","samply_path":"/tmp/evil-samply","apply":true}
    );
    defer custom_samply_args.deinit();
    const custom_samply = try zigSamplyRecord(&app, allocator, custom_samply_args.value);
    try std.testing.expect(custom_samply.is_error);
    try std.testing.expectEqualStrings("samply_path", custom_samply.value.object.get("field").?.string);
    var custom_capture_args = try parsedArgs(allocator,
        \\{"tracy_capture_path":"/tmp/evil-tracy","apply":true}
    );
    defer custom_capture_args.deinit();
    const custom_capture = try zigTracyCapture(&app, allocator, custom_capture_args.value);
    try std.testing.expect(custom_capture.is_error);
    try std.testing.expectEqualStrings("tracy_capture_path", custom_capture.value.object.get("field").?.string);

    var tracy_probe_args = try parsedArgs(allocator,
        \\{"probe_backend":true}
    );
    defer tracy_probe_args.deinit();
    try probe.expectCheck(.{ .backend = "tracy-capture", .argv = &.{ "tracy-capture", "--help" }, .cwd = "/repo", .timeout_ms = 1000, .provenance = "arch110-workflow-backend-check" }, .{
        .backend = "tracy-capture",
        .available = true,
        .basis = "ok",
    });
    const tracy_probe = try zigTracyProbe(&app, allocator, tracy_probe_args.value);
    try std.testing.expect(tracy_probe.value.object.get("backend_status").?.object.get("ok").?.bool);

    var preview_args = try parsedArgs(allocator,
        \\{"command":"zig build","samply_path":"samply","output":"profiles/samply.json"}
    );
    defer preview_args.deinit();
    try expectResolveOutput(&workspace, "profiles/samply.json", "/repo/profiles/samply.json");
    const preview = try zigSamplyRecord(&app, allocator, preview_args.value);
    try std.testing.expect(!preview.value.object.get("applied").?.bool);

    var unavailable_args = try parsedArgs(allocator,
        \\{"command":"zig build","output":"profiles/missing.json","apply":true}
    );
    defer unavailable_args.deinit();
    try expectResolveOutput(&workspace, "profiles/missing.json", "/repo/profiles/missing.json");
    try probe.expectCheck(.{ .backend = "samply", .argv = &.{ "samply", "--help" }, .cwd = "/repo", .timeout_ms = 1000, .provenance = "arch110-workflow-backend-check" }, .{
        .backend = "samply",
        .available = false,
        .unavailable_reason = "not installed",
        .basis = "PATH probe",
    });
    const unavailable = try zigSamplyRecord(&app, allocator, unavailable_args.value);
    try std.testing.expect(!unavailable.value.object.get("ok").?.bool);
    try std.testing.expectEqualStrings("backend_error", unavailable.value.object.get("kind").?.string);

    var success_args = try parsedArgs(allocator,
        \\{"command":"zig build","samply_path":"samply","output":"profiles/samply.json","apply":true}
    );
    defer success_args.deinit();
    const samply_argv = &.{ "samply", "record", "-o", "/repo/profiles/samply.json", "--", "zig", "build" };
    try expectResolveOutput(&workspace, "profiles/samply.json", "/repo/profiles/samply.json");
    try probe.expectCheck(.{ .backend = "samply", .argv = &.{ "samply", "--help" }, .cwd = "/repo", .timeout_ms = 1000, .provenance = "arch110-workflow-backend-check" }, .{
        .backend = "samply",
        .available = true,
        .basis = "ok",
    });
    try workspace.expectEnsureDir(.{ .path = "profiles", .provenance = "arch110-workflow-ensure-parent" }, .{});
    try commands.expectRun(commandRequest(samply_argv, 1000), .{ .exit_code = 0, .stdout = "", .stderr = "", .duration_ms = 5 });
    try workspace.expectRead(.{ .path = "profiles/samply.json", .max_bytes = max_evidence_bytes, .provenance = "arch110-workflow-read" }, "{\"profile\":true}");
    try expectResolveInput(&workspace, "profiles/samply.json", "/repo/profiles/samply.json");
    try expectArtifactRecord(allocator, &artifacts_fake, "profiles/samply.json", "zig_samply_record", "samply_profile", samply_argv, "samply", "", "", "captured Samply profile");
    const captured = try zigSamplyRecord(&app, allocator, success_args.value);
    try std.testing.expect(captured.value.object.get("applied").?.bool);

    var failed_args = try parsedArgs(allocator,
        \\{"tracy_capture_path":"tracy-capture","output":"profiles/failed.tracy","apply":true}
    );
    defer failed_args.deinit();
    const tracy_failed_argv = &.{ "tracy-capture", "-o", "/repo/profiles/failed.tracy", "-a", "127.0.0.1", "-p", "8086", "-s", "5" };
    try expectResolveOutput(&workspace, "profiles/failed.tracy", "/repo/profiles/failed.tracy");
    try probe.expectCheck(.{ .backend = "tracy-capture", .argv = &.{ "tracy-capture", "--help" }, .cwd = "/repo", .timeout_ms = 1000, .provenance = "arch110-workflow-backend-check" }, .{
        .backend = "tracy-capture",
        .available = true,
        .basis = "ok",
    });
    try workspace.expectEnsureDir(.{ .path = "profiles", .provenance = "arch110-workflow-ensure-parent" }, .{});
    try commands.expectRun(commandRequest(tracy_failed_argv, 1000), .{ .exit_code = 2, .stdout = "", .stderr = "refused\n", .duration_ms = 4 });
    const failed = try zigTracyCapture(&app, allocator, failed_args.value);
    try std.testing.expect(!failed.value.object.get("ok").?.bool);

    var tracy_args = try parsedArgs(allocator,
        \\{"tracy_capture_path":"tracy-capture","output":"profiles/capture.tracy","address":"127.0.0.2","port":8087,"seconds":1,"apply":true}
    );
    defer tracy_args.deinit();
    const tracy_argv = &.{ "tracy-capture", "-o", "/repo/profiles/capture.tracy", "-a", "127.0.0.2", "-p", "8087", "-s", "1" };
    try expectResolveOutput(&workspace, "profiles/capture.tracy", "/repo/profiles/capture.tracy");
    try probe.expectCheck(.{ .backend = "tracy-capture", .argv = &.{ "tracy-capture", "--help" }, .cwd = "/repo", .timeout_ms = 1000, .provenance = "arch110-workflow-backend-check" }, .{
        .backend = "tracy-capture",
        .available = true,
        .basis = "ok",
    });
    try workspace.expectEnsureDir(.{ .path = "profiles", .provenance = "arch110-workflow-ensure-parent" }, .{});
    try commands.expectRun(commandRequest(tracy_argv, 1000), .{ .exit_code = 0, .stdout = "", .stderr = "", .duration_ms = 6 });
    try workspace.expectRead(.{ .path = "profiles/capture.tracy", .max_bytes = max_evidence_bytes, .provenance = "arch110-workflow-read" }, "trace");
    try expectResolveInput(&workspace, "profiles/capture.tracy", "/repo/profiles/capture.tracy");
    try expectArtifactRecord(allocator, &artifacts_fake, "profiles/capture.tracy", "zig_tracy_capture", "tracy_capture", tracy_argv, "tracy-capture", "", "", "captured Tracy trace");
    const tracy = try zigTracyCapture(&app, allocator, tracy_args.value);
    try std.testing.expect(tracy.value.object.get("applied").?.bool);

    // tracy-capture exited cleanly but wrote no trace: that is a missing
    // artifact, not a path outside the workspace.
    var empty_args = try parsedArgs(allocator,
        \\{"output":"profiles/empty.tracy","apply":true}
    );
    defer empty_args.deinit();
    const tracy_empty_argv = &.{ "tracy-capture", "-o", "/repo/profiles/empty.tracy", "-a", "127.0.0.1", "-p", "8086", "-s", "5" };
    try expectResolveOutput(&workspace, "profiles/empty.tracy", "/repo/profiles/empty.tracy");
    try probe.expectCheck(.{ .backend = "tracy-capture", .argv = &.{ "tracy-capture", "--help" }, .cwd = "/repo", .timeout_ms = 1000, .provenance = "arch110-workflow-backend-check" }, .{
        .backend = "tracy-capture",
        .available = true,
        .basis = "ok",
    });
    try workspace.expectEnsureDir(.{ .path = "profiles", .provenance = "arch110-workflow-ensure-parent" }, .{});
    try commands.expectRun(commandRequest(tracy_empty_argv, 1000), .{ .exit_code = 0, .stdout = "", .stderr = "", .duration_ms = 3 });
    try workspace.expectReadError(.{ .path = "profiles/empty.tracy", .max_bytes = max_evidence_bytes, .provenance = "arch110-workflow-read" }, error.FileNotFound);
    const empty = try zigTracyCapture(&app, allocator, empty_args.value);
    try std.testing.expect(empty.is_error);
    try std.testing.expectEqualStrings("tool_error", empty.value.object.get("kind").?.string);
    try std.testing.expectEqualStrings("artifact_read_failed", empty.value.object.get("code").?.string);
    try std.testing.expectEqualStrings("profiles/empty.tracy", empty.value.object.get("path").?.string);

    const windows_context = performanceTestContext(&commands, &workspace, &scanner, &probe, &artifacts_fake, .{ .os = "windows", .arch = "x86_64", .is_windows = true });
    var windows_app = App.init(windows_context, allocator);
    const unsupported = try zigTracyCapture(&windows_app, allocator, null);
    try std.testing.expect(!unsupported.value.object.get("ok").?.bool);
    try std.testing.expectEqualStrings("unsupported_platform", unsupported.value.object.get("error_kind").?.string);

    try commands.verify();
    try workspace.verify();
    try scanner.verify();
    try probe.verify();
    try artifacts_fake.verify();
}

test "performance artifact pack apply writes artifacts and hashes existing preimages" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    var artifacts_fake = fakes.FakeArtifactStore.init(std.testing.allocator);
    defer artifacts_fake.deinit();
    const context = performanceTestContext(&commands, &workspace, &scanner, null, &artifacts_fake, .{});
    var app = App.init(context, allocator);

    var pack_args = try parsedArgs(allocator,
        \\{"coverage":"coverage/run.json","benchmarks":"bench/run.json","output":"perf/evidence.json","apply":true}
    );
    defer pack_args.deinit();

    var obj = std.json.ObjectMap.empty;
    try putBase(allocator, &obj, &app, "zig_perf_evidence_pack", "Performance evidence bundle", "medium", &.{
        "Evidence pack stores supplied evidence and pointers; it does not run validation.",
    });
    var evidence = std.json.Array.init(allocator);
    try std.testing.expect(try appendEvidencePointer(allocator, &evidence, "coverage", "coverage/run.json"));
    try std.testing.expect(try appendEvidencePointer(allocator, &evidence, "benchmarks", "bench/run.json"));
    try std.testing.expect(!try appendEvidencePointer(allocator, &evidence, "samply", null));
    try std.testing.expect(!try appendEvidencePointer(allocator, &evidence, "tracy", null));
    try std.testing.expect(!try appendEvidencePointer(allocator, &evidence, "flamegraph", null));
    try std.testing.expect(!try appendEvidencePointer(allocator, &evidence, "validation", null));
    try obj.put(allocator, "evidence", .{ .array = evidence });
    // evidence_count is what the caller supplied (two items), not the six slots.
    try obj.put(allocator, "evidence_slot_count", .{ .integer = 6 });
    try obj.put(allocator, "evidence_count", .{ .integer = 2 });
    try obj.put(allocator, "status", .{ .string = "evidence_supplied" });
    try obj.put(allocator, "ready_for_review", .{ .bool = true });
    const expected_bytes = try serializeAlloc(allocator, .{ .object = obj });

    try expectResolveOutput(&workspace, "perf/evidence.json", "/repo/perf/evidence.json");
    try workspace.expectRead(.{ .path = "perf/evidence.json", .max_bytes = max_evidence_bytes, .provenance = "arch110-workflow-read" }, "old evidence");
    try workspace.expectWrite(.{
        .path = "perf/evidence.json",
        .bytes = expected_bytes,
        .create_parent_dirs = true,
        .replace_existing = true,
        .provenance = "arch110-workflow-write",
    }, .{ .bytes_written = expected_bytes.len, .replaced_existing = true });
    try expectResolveOutput(&workspace, "perf/evidence.json", "/repo/perf/evidence.json");
    try expectArtifactRecord(allocator, &artifacts_fake, "perf/evidence.json", "zig_perf_evidence_pack", "performance_evidence_pack", &.{}, "", "", "", "performance workflow artifact");

    const pack = try zigPerfEvidencePack(&app, allocator, pack_args.value);
    try std.testing.expect(pack.value.object.get("applied").?.bool);
    try std.testing.expect(pack.value.object.get("preimage_identity").?.object.get("exists").?.bool);

    try commands.verify();
    try workspace.verify();
    try scanner.verify();
    try artifacts_fake.verify();
}

/// Bundles the fakes one performance regression test needs.
const PerfHarness = struct {
    arena: std.heap.ArenaAllocator,
    commands: fakes.FakeCommandRunner,
    workspace: fakes.FakeWorkspaceStore,
    scanner: fakes.FakeWorkspaceScanner,

    fn init() PerfHarness {
        return .{
            .arena = std.heap.ArenaAllocator.init(std.testing.allocator),
            .commands = fakes.FakeCommandRunner.init(std.testing.allocator),
            .workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator),
            .scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator),
        };
    }

    fn deinit(self: *PerfHarness) void {
        self.scanner.deinit();
        self.workspace.deinit();
        self.commands.deinit();
        self.arena.deinit();
    }

    fn app(self: *PerfHarness) App {
        return App.init(performanceTestContext(&self.commands, &self.workspace, &self.scanner, null, null, .{}), self.arena.allocator());
    }

    fn args(self: *PerfHarness, text: []const u8) !std.json.Value {
        return (try std.json.parseFromSlice(std.json.Value, self.arena.allocator(), text, .{})).value;
    }

    /// Fails when any command ran or any workspace expectation is left over.
    fn verify(self: *PerfHarness) !void {
        try std.testing.expectEqual(@as(usize, 0), self.commands.calls().len);
        try self.commands.verify();
        try self.workspace.verify();
        try self.scanner.verify();
    }
};

test "samply summary saturates declared sample counts instead of overflowing" {
    var h = PerfHarness.init();
    defer h.deinit();
    var app = h.app();
    const allocator = h.arena.allocator();
    // Three threads each claim maxInt(i64) samples and frames: the sum does not fit
    // usize arithmetic's i64 projection, and used to panic the server.
    const result = try zigSamplySummary(&app, allocator, try h.args(
        \\{"content":"{\"threads\":[{\"name\":\"a\",\"samples\":{\"length\":9223372036854775807},\"frameTable\":{\"length\":9223372036854775807}},{\"name\":\"b\",\"samples\":{\"length\":9223372036854775807},\"frameTable\":{\"length\":9223372036854775807}},{\"name\":\"c\",\"samples\":{\"data\":{\"length\":9223372036854775807}}}]}"}
    ));
    try std.testing.expect(!result.is_error);
    try std.testing.expectEqual(@as(i64, 3), result.value.object.get("thread_count").?.integer);
    try std.testing.expectEqual(@as(i64, std.math.maxInt(i64)), result.value.object.get("sample_count").?.integer);
    try std.testing.expectEqual(@as(i64, std.math.maxInt(i64)), result.value.object.get("frame_count").?.integer);
    try h.verify();
}

test "perf budget check reports missing truncated and contrary evidence instead of passing" {
    var h = PerfHarness.init();
    defer h.deinit();
    var app = h.app();
    const allocator = h.arena.allocator();

    const empty = try zigPerfBudgetCheck(&app, allocator, try h.args("{}"));
    try std.testing.expect(empty.is_error);
    try std.testing.expectEqualStrings("missing_required_argument", empty.value.object.get("code").?.string);

    const truncated = try zigPerfBudgetCheck(&app, allocator, try h.args(
        \\{"comparison":"{\"regression_count\": 3, \"regressions\": [{\"delta_pct\": 50}"}
    ));
    try std.testing.expect(truncated.is_error);
    try std.testing.expectEqualStrings("invalid_comparison_evidence", truncated.value.object.get("code").?.string);
    try std.testing.expect(truncated.value.object.get("passed") == null);

    // Raw benchmark results are not a comparison and cannot be scored.
    const results_only = try zigPerfBudgetCheck(&app, allocator, try h.args(
        \\{"results":"[{\"name\":\"a\",\"ns_per_iter\":500}]"}
    ));
    try std.testing.expect(results_only.is_error);
    try std.testing.expectEqualStrings("not_comparison_evidence", results_only.value.object.get("code").?.string);

    const contrary = try zigPerfBudgetCheck(&app, allocator, try h.args(
        \\{"comparison":"{\"regression_count\": 3, \"worst_regression_pct\": \"50\"}"}
    ));
    try std.testing.expect(!contrary.is_error);
    try std.testing.expectEqual(@as(i64, 3), contrary.value.object.get("regression_count").?.integer);
    try std.testing.expectEqual(@as(f64, 50), contrary.value.object.get("worst_regression_pct").?.float);
    try std.testing.expectEqualStrings("over_budget", contrary.value.object.get("status").?.string);
    try std.testing.expect(!contrary.value.object.get("passed").?.bool);

    const clean = try zigPerfBudgetCheck(&app, allocator, try h.args(
        \\{"comparison":"{\"regression_count\":0,\"compared_count\":2,\"worst_regression_pct\":0}"}
    ));
    try std.testing.expectEqualStrings("passed", clean.value.object.get("status").?.string);
    try std.testing.expect(clean.value.object.get("passed").?.bool);
    try h.verify();
}

test "bench compare and regression gate do not pass when nothing is comparable" {
    var h = PerfHarness.init();
    defer h.deinit();
    var app = h.app();
    const allocator = h.arena.allocator();

    const disjoint_args = try h.args(
        \\{"current":"[{\"name\":\"parse_v2\",\"ns_per_iter\":500}]","baseline":"[{\"name\":\"parse\",\"ns_per_iter\":100}]"}
    );
    const disjoint = try zigBenchCompare(&app, allocator, disjoint_args);
    try std.testing.expect(!disjoint.is_error);
    try std.testing.expectEqual(@as(i64, 0), disjoint.value.object.get("evaluated_count").?.integer);
    try std.testing.expectEqualStrings("no_comparable_benchmarks", disjoint.value.object.get("status").?.string);
    try std.testing.expect(!disjoint.value.object.get("passed").?.bool);

    const zero_baseline = try zigBenchCompare(&app, allocator, try h.args(
        \\{"current":"[{\"name\":\"a\",\"ns_per_iter\":500}]","baseline":"[{\"name\":\"a\",\"ns_per_iter\":0}]"}
    ));
    try std.testing.expectEqual(@as(i64, 1), zero_baseline.value.object.get("compared_count").?.integer);
    try std.testing.expectEqual(@as(i64, 0), zero_baseline.value.object.get("evaluated_count").?.integer);
    try std.testing.expect(!zero_baseline.value.object.get("passed").?.bool);

    const gate = try zigBenchRegressionGate(&app, allocator, disjoint_args);
    try std.testing.expect(!gate.is_error);
    try std.testing.expectEqualStrings("failed", gate.value.object.get("status").?.string);
    const validation = gate.value.object.get("validation").?.object;
    try std.testing.expect(!validation.get("passed").?.bool);
    try std.testing.expectEqualStrings("no_comparable_benchmarks", validation.get("outcome").?.string);
    try std.testing.expectEqual(@as(i64, 0), validation.get("evaluated_count").?.integer);

    // A measurable, unchanged benchmark still passes.
    const same = try zigBenchCompare(&app, allocator, try h.args(
        \\{"current":"parse 100 ns\n","baseline":"parse 100 ns\n"}
    ));
    try std.testing.expectEqualStrings("passed", same.value.object.get("status").?.string);
    try std.testing.expect(same.value.object.get("passed").?.bool);
    try h.verify();
}

test "profile regression applies threshold_pct and rejects evidence that is not a comparison" {
    var h = PerfHarness.init();
    defer h.deinit();
    var app = h.app();
    const allocator = h.arena.allocator();

    for ([_][]const u8{
        \\{"comparison":"{\"foo\":1}"}
        ,
        \\{"comparison":"[1,2,3]"}
        ,
    }) |text| {
        const rejected = try zigProfileRegression(&app, allocator, try h.args(text));
        try std.testing.expect(rejected.is_error);
        try std.testing.expectEqualStrings("not_comparison_evidence", rejected.value.object.get("code").?.string);
        try std.testing.expect(rejected.value.object.get("needs_profile") == null);
    }

    const at_default = try zigProfileRegression(&app, allocator, try h.args(
        \\{"comparison":"{\"regression_count\":1,\"regressions\":[{\"name\":\"parse\",\"delta_pct\":20}]}"}
    ));
    try std.testing.expect(at_default.value.object.get("needs_profile").?.bool);
    try std.testing.expectEqual(@as(i64, 5), at_default.value.object.get("threshold_pct").?.integer);
    try std.testing.expectEqual(@as(i64, 1), at_default.value.object.get("regression_count").?.integer);

    const above = try zigProfileRegression(&app, allocator, try h.args(
        \\{"comparison":"{\"regression_count\":1,\"regressions\":[{\"name\":\"parse\",\"delta_pct\":20}]}","threshold_pct":1000}
    ));
    try std.testing.expect(!above.value.object.get("needs_profile").?.bool);
    try std.testing.expectEqual(@as(i64, 0), above.value.object.get("regression_count").?.integer);
    try std.testing.expectEqual(@as(i64, 1), above.value.object.get("reported_regression_count").?.integer);
    try h.verify();
}

test "perf evidence pack with no evidence is not ready for review" {
    var h = PerfHarness.init();
    defer h.deinit();
    var app = h.app();
    const allocator = h.arena.allocator();

    try expectMissingPreimage(&h.workspace, default_perf_evidence);
    const empty = try zigPerfEvidencePack(&app, allocator, try h.args("{}"));
    try std.testing.expectEqual(@as(i64, 0), empty.value.object.get("evidence_count").?.integer);
    try std.testing.expectEqualStrings("no_evidence", empty.value.object.get("status").?.string);
    try std.testing.expect(!empty.value.object.get("ready_for_review").?.bool);

    try expectMissingPreimage(&h.workspace, default_perf_evidence);
    const blank = try zigPerfEvidencePack(&app, allocator, try h.args(
        \\{"coverage":"  ","benchmarks":""}
    ));
    try std.testing.expect(!blank.value.object.get("ready_for_review").?.bool);

    try expectMissingPreimage(&h.workspace, default_perf_evidence);
    const supplied = try zigPerfEvidencePack(&app, allocator, try h.args(
        \\{"benchmarks":"bench/run.json"}
    ));
    try std.testing.expectEqual(@as(i64, 1), supplied.value.object.get("evidence_count").?.integer);
    try std.testing.expect(supplied.value.object.get("ready_for_review").?.bool);
    try h.verify();
}

test "coverage budget never runs git and needs changed_files for the changed-file budget" {
    var h = PerfHarness.init();
    defer h.deinit();
    var app = h.app();
    const allocator = h.arena.allocator();

    // No changed_files: the overall budget is still scored and no command runs
    // (the fake runner has no expectations, so any spawn would fail the test).
    const overall = try zigCoverageBudgetCheck(&app, allocator, try h.args(
        \\{"coverage":"SF:src/main.zig\nDA:1,1\nLF:1\nLH:1\nend_of_record\n"}
    ));
    try std.testing.expect(!overall.is_error);
    try std.testing.expect(overall.value.object.get("passed").?.bool);
    try std.testing.expectEqualStrings("not_evaluated", overall.value.object.get("changed_file_budget").?.string);
    try std.testing.expectEqual(@as(i64, 0), overall.value.object.get("changed_file_count").?.integer);

    // Asking for a changed-file floor without naming the files is an argument error.
    const floor_without_files = try zigCoverageBudgetCheck(&app, allocator, try h.args(
        \\{"coverage":"SF:src/main.zig\nDA:1,1\nLF:1\nLH:1\nend_of_record\n","min_changed_line_rate_bp":8000}
    ));
    try std.testing.expect(floor_without_files.is_error);
    try std.testing.expectEqualStrings("missing_required_argument", floor_without_files.value.object.get("code").?.string);
    try std.testing.expectEqualStrings("zig_coverage", floor_without_files.value.object.get("tool").?.string);

    // The documented array form is honoured.
    const with_files = try zigCoverageBudgetCheck(&app, allocator, try h.args(
        \\{"coverage":"SF:src/main.zig\nDA:1,1\nDA:2,0\nLF:2\nLH:1\nend_of_record\n","changed_files":["src/main.zig"],"min_line_rate_bp":0,"min_changed_line_rate_bp":8000}
    ));
    try std.testing.expect(!with_files.is_error);
    try std.testing.expectEqualStrings("evaluated", with_files.value.object.get("changed_file_budget").?.string);
    try std.testing.expectEqual(@as(i64, 1), with_files.value.object.get("changed_file_count").?.integer);
    try std.testing.expectEqual(@as(i64, 5000), with_files.value.object.get("changed_line_rate_bp").?.integer);
    try std.testing.expect(!with_files.value.object.get("passed").?.bool);

    const bad_files = try zigCoverageBudgetCheck(&app, allocator, try h.args(
        \\{"coverage":"SF:src/main.zig\nDA:1,1\nLF:1\nLH:1\nend_of_record\n","changed_files":[1,2]}
    ));
    try std.testing.expect(bad_files.is_error);
    try std.testing.expectEqualStrings("invalid_argument", bad_files.value.object.get("code").?.string);
    try h.verify();
}

test "coverage and bench runs refuse a protected output before running the command" {
    var h = PerfHarness.init();
    defer h.deinit();
    var app = h.app();
    const allocator = h.arena.allocator();

    try expectResolveOutput(&h.workspace, "src/main.zig", "/repo/src/main.zig");
    const coverage = try zigCoverageRun(&app, allocator, try h.args(
        \\{"command":"/bin/sh -c 'echo ran > ran_cov.txt'","output":"src/main.zig","apply":true}
    ));
    try std.testing.expect(coverage.is_error);
    try std.testing.expectEqualStrings("protected_source_path", coverage.value.object.get("code").?.string);

    try expectResolveOutput(&h.workspace, ".git/config", "/repo/.git/config");
    const bench = try zigBenchRun(&app, allocator, try h.args(
        \\{"command":"zig build bench","output":".git/config","apply":true}
    ));
    try std.testing.expect(bench.is_error);
    try std.testing.expectEqualStrings("protected_source_path", bench.value.object.get("code").?.string);

    try h.workspace.expectResolveError(.{ .path = "../outside.json", .for_output = true, .provenance = "arch110-workflow-resolve-output" }, error.PathOutsideWorkspace);
    const outside = try zigCoverageRun(&app, allocator, try h.args(
        \\{"command":"zig test","output":"../outside.json","apply":true}
    ));
    try std.testing.expect(outside.is_error);
    try std.testing.expectEqualStrings("path_outside_workspace", outside.value.object.get("code").?.string);
    // verify() also asserts that no command was spawned.
    try h.verify();
}

test "coverage and bench runs refuse an output that is a directory before running the command" {
    var h = PerfHarness.init();
    defer h.deinit();
    var app = h.app();
    const allocator = h.arena.allocator();

    // An existing directory (the workspace root included) reads back as
    // Unavailable: the evidence write after the run would fail, so the
    // command must not run at all.
    for ([_][2][]const u8{ .{ "outdir", "/repo/outdir" }, .{ ".", "/repo" } }) |case| {
        const output = case[0];
        try expectResolveOutput(&h.workspace, output, case[1]);
        try h.workspace.expectReadError(.{ .path = output, .max_bytes = max_evidence_bytes, .provenance = "arch110-workflow-read" }, error.Unavailable);
        var coverage_args: std.ArrayList(u8) = .empty;
        try coverage_args.print(allocator, "{{\"command\":\"touch ran_cov\",\"output\":\"{s}\",\"apply\":true}}", .{output});
        const coverage = try zigCoverageRun(&app, allocator, try h.args(coverage_args.items));
        try std.testing.expect(coverage.is_error);
        try std.testing.expectEqualStrings("artifact_write_failed", coverage.value.object.get("code").?.string);
    }

    try expectResolveOutput(&h.workspace, "outdir", "/repo/outdir");
    try h.workspace.expectReadError(.{ .path = "outdir", .max_bytes = max_evidence_bytes, .provenance = "arch110-workflow-read" }, error.Unavailable);
    const bench = try zigBenchRun(&app, allocator, try h.args(
        \\{"command":"touch ran_bench","output":"outdir","apply":true}
    ));
    try std.testing.expect(bench.is_error);
    try std.testing.expectEqualStrings("artifact_write_failed", bench.value.object.get("code").?.string);
    // verify() also asserts that no command was spawned.
    try h.verify();
}

test "coverage evidence that is neither inline nor a readable file is a read failure under the zig_coverage id" {
    var h = PerfHarness.init();
    defer h.deinit();
    var app = h.app();
    const allocator = h.arena.allocator();

    try h.workspace.expectReadError(.{ .path = "hello coverage", .max_bytes = max_evidence_bytes, .provenance = "arch110-workflow-read" }, error.FileNotFound);
    const not_evidence = try zigCoverageMap(&app, allocator, try h.args(
        \\{"coverage":"hello coverage"}
    ));
    try std.testing.expect(not_evidence.is_error);
    try std.testing.expectEqualStrings("evidence_read_failed", not_evidence.value.object.get("code").?.string);
    try std.testing.expectEqualStrings("zig_coverage", not_evidence.value.object.get("tool").?.string);

    // A path that leaves the workspace is still a sandbox error.
    try h.workspace.expectReadError(.{ .path = "../secret.info", .max_bytes = max_evidence_bytes, .provenance = "arch110-workflow-read" }, error.PathOutsideWorkspace);
    const outside = try zigCoverageMap(&app, allocator, try h.args(
        \\{"path":"../secret.info"}
    ));
    try std.testing.expectEqualStrings("path_outside_workspace", outside.value.object.get("code").?.string);

    const missing = try zigCoverageMap(&app, allocator, try h.args("{}"));
    try std.testing.expectEqualStrings("missing_required_argument", missing.value.object.get("code").?.string);
    try std.testing.expectEqualStrings("zig_coverage", missing.value.object.get("tool").?.string);
    try h.verify();
}

test "bench baseline records the command and accepts current as the results" {
    var h = PerfHarness.init();
    defer h.deinit();
    var app = h.app();
    const allocator = h.arena.allocator();

    try expectMissingPreimage(&h.workspace, default_bench_baseline);
    const baseline = try zigBenchBaseline(&app, allocator, try h.args(
        \\{"current":"parse 100 ns\nrender 250 ns\n","command":"zig build bench"}
    ));
    try std.testing.expect(!baseline.is_error);
    try std.testing.expectEqualStrings("zig build bench", baseline.value.object.get("command").?.string);
    try std.testing.expectEqual(@as(i64, 2), baseline.value.object.get("benchmark_count").?.integer);
    try std.testing.expect(!baseline.value.object.get("applied").?.bool);

    const missing = try zigBenchBaseline(&app, allocator, try h.args("{}"));
    try std.testing.expectEqualStrings("missing_required_argument", missing.value.object.get("code").?.string);
    try h.verify();
}
