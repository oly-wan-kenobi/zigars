//! Internals of the performance workflows: evidence input reading, coverage
//! and benchmark value projections, benchmark discovery, profile summaries
//! and imports, Tracy plans, apply-gated artifact writes and registration
//! with their identities, backend previews, structured performance errors,
//! and the small JSON and argv helpers those use. Extracted from
//! workflows.zig so the use-case module stays focused on the tool
//! entrypoints. Leaf layer: it never calls the entrypoints.
const std = @import("std");

const app_context = @import("../../../context.zig");
const support = @import("../../usecase_support.zig");
const zig_analysis = @import("../../../../domain/zig/analysis.zig");
const benchmark_model = @import("../../../../domain/performance/benchmark_model.zig");
const coverage_model = @import("../../../../domain/performance/coverage_model.zig");
const artifact_paths = @import("../../../../domain/artifact_paths.zig");
const benchmark_usecase = @import("../benchmark.zig");
const coverage_usecase = @import("../coverage.zig");

/// Aliases the app context wrapper used by this workflow module.
const App = support.UsecaseApp(app_context.PerformanceContext);
/// Aliases the structured result type returned by workflow entrypoints.
const Result = support.Result;
const CommandRunResult = support.CommandRunResult;
const artifacts = support.artifacts;
const argBool = support.argBool;
const argString = support.argString;
const argvValue = support.argvValue;
const cloneValue = support.cloneValue;
/// Aliases the shared command-result serializer for structured payloads.
const commandResultValue = support.commandResultValue;
const missingArgumentResult = support.missingArgumentResult;
const recordArtifact = support.recordArtifact;
const serializeAlloc = support.serializeAlloc;
const structured = support.structured;
const toolErrorFromError = support.toolErrorFromError;
const unixMs = support.unixMs;
const workspacePathErrorResult = support.workspacePathErrorResult;

/// Schema version written into this module's structured payloads.
pub const schema_version = 1;
pub const max_evidence_bytes = 16 * 1024 * 1024;

/// Carries input data across use case and port boundaries.
const Input = struct {
    bytes: []const u8,
    source_kind: []const u8,
    path: ?[]const u8 = null,
    owned: ?[]u8 = null,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: Input, allocator: std.mem.Allocator) void {
        if (self.owned) |owned| allocator.free(owned);
    }
};

const CoverageSet = coverage_model.CoverageSet;
pub const BenchSet = benchmark_model.BenchSet;

/// Resolves an evidence argument to bytes, accepting inline content or a workspace path.
///
/// Precedence: explicit `content_field` (inline), then explicit `path_field` (workspace
/// file), then `primary` which is sniffed by `looksInlineEvidence` to decide inline vs.
/// path. File reads go through the workspace sandbox and are capped at `max_evidence_bytes`;
/// the returned `Input.owned` (set only for file reads) must be freed via `Input.deinit`.
/// When not `required` and nothing is supplied, returns empty-object bytes; otherwise
/// `error.MissingArgument`.
pub fn readEvidenceInput(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value, tool_name: []const u8, primary: []const u8, path_field: ?[]const u8, content_field: ?[]const u8, required: bool) !Input {
    // Keep this logic centralized so callers observe one consistent behavior path.
    _ = allocator;
    _ = tool_name;
    if (content_field) |field| {
        if (argString(args, field)) |content| return .{ .bytes = content, .source_kind = field };
    }
    if (path_field) |field| {
        if (argString(args, field)) |path| {
            const bytes = try a.workspace.readFileAlloc(a.io, path, max_evidence_bytes);
            return .{ .bytes = bytes, .source_kind = "workspace_file", .path = path, .owned = bytes };
        }
    }
    if (argString(args, primary)) |value| {
        if (looksInlineEvidence(value)) return .{ .bytes = value, .source_kind = primary };
        const bytes = try a.workspace.readFileAlloc(a.io, value, max_evidence_bytes);
        return .{ .bytes = bytes, .source_kind = "workspace_file", .path = value, .owned = bytes };
    }
    if (!required) return .{ .bytes = "{}", .source_kind = "missing" };
    return error.MissingArgument;
}

/// Maps an evidence-read failure to a structured error: a missing argument, a
/// sandbox refusal for the offending path, or `evidence_read_failed` when the
/// value was taken for a workspace path that could not be read (which is also
/// what inline text that does not look like evidence ends up as).
pub fn evidenceInputError(a: *App, allocator: std.mem.Allocator, tool_name: []const u8, args: ?std.json.Value, field: []const u8, err: anyerror) !Result {
    if (err == error.MissingArgument) return missingArgumentResult(allocator, tool_name, field, "inline evidence content or workspace artifact path");
    if (err == error.OutOfMemory) return error.OutOfMemory;
    const path = argString(args, field) orelse argString(args, "path") orelse field;
    if (isUnreadableFileError(err)) return toolErrorFromError(allocator, .{
        .tool = tool_name,
        .operation = "read_evidence",
        .phase = "workspace_read",
        .code = "evidence_read_failed",
        .category = "filesystem",
        .resolution = "Pass inline evidence (JSON, LCOV, or timing text) or a readable workspace-relative path to a file holding it, then retry.",
        .details = &.{.{ .key = "path", .value = .{ .string = path } }},
    }, err);
    return workspacePathErrorResult(a, allocator, tool_name, path, err);
}

/// True for failures of reading an in-workspace file, as opposed to the
/// workspace boundary refusing the path.
pub fn isUnreadableFileError(err: anyerror) bool {
    return switch (err) {
        error.FileNotFound, error.IsDir, error.NotDir, error.AccessDenied, error.PermissionDenied, error.FileTooBig, error.StreamTooLong, error.NameTooLong, error.BadPathName, error.Unavailable, error.ReadFailed, error.InputOutput, error.NoSpaceLeft => true,
        else => false,
    };
}

/// Resolves an artifact output path and applies the artifact output policy
/// without writing anything, so a run-mode tool can refuse a bad `output`
/// (outside the workspace, or protected source) before it executes a command
/// or lets a backend write there. The caller frees the returned absolute path
/// with `a.workspace.allocator`.
pub fn resolveArtifactOutput(a: *App, path: []const u8) ![]u8 {
    const resolved = try a.workspace.resolveOutput(path);
    errdefer a.workspace.allocator.free(resolved);
    if (artifact_paths.checkResolvedOutput(a.workspace.root, resolved, "", true) == .protected_source) return error.ProtectedSourcePath;
    return resolved;
}

/// Error result for an artifact that could not be read back for registration
/// (a backend that exited cleanly without writing its output, or a path that
/// names a directory): sandbox refusals keep their workspace-path shape, a
/// missing or unreadable file is reported as such instead of as a path outside
/// the workspace.
pub fn artifactReadErrorResult(a: *App, allocator: std.mem.Allocator, tool_name: []const u8, path: []const u8, err: anyerror) !Result {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (isUnreadableFileError(err)) return toolErrorFromError(allocator, .{
        .tool = tool_name,
        .operation = "read_artifact",
        .phase = "workspace_read",
        .code = "artifact_read_failed",
        .category = "filesystem",
        .resolution = "Check that a readable artifact file exists at this workspace-relative path (a backend run must have written it), then retry.",
        .details = &.{.{ .key = "path", .value = .{ .string = path } }},
    }, err);
    return workspacePathErrorResult(a, allocator, tool_name, path, err);
}

/// Error result for an artifact write or registration that failed: sandbox
/// refusals keep their workspace-path shape, anything else is reported as the
/// filesystem failure it is.
pub fn artifactWriteErrorResult(a: *App, allocator: std.mem.Allocator, tool_name: []const u8, path: []const u8, err: anyerror) !Result {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (isUnreadableFileError(err)) return toolErrorFromError(allocator, .{
        .tool = tool_name,
        .operation = "write_artifact",
        .phase = "workspace_write",
        .code = "artifact_write_failed",
        .category = "filesystem",
        .resolution = "Choose an output path that is a writable file location inside the workspace, then retry.",
        .details = &.{.{ .key = "path", .value = .{ .string = path } }},
    }, err);
    return workspacePathErrorResult(a, allocator, tool_name, path, err);
}

/// Heuristic: is `value` inline evidence rather than a workspace path to read? True for
/// empty/JSON-looking input, multi-line text, LCOV ("SF:"), or text carrying a time unit.
/// Deliberately permissive so plausible content is never misread as a path (and rejected).
fn looksInlineEvidence(value: []const u8) bool {
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    return trimmed.len == 0 or trimmed[0] == '{' or trimmed[0] == '[' or std.mem.indexOfScalar(u8, trimmed, '\n') != null or std.mem.startsWith(u8, trimmed, "SF:") or containsAny(trimmed, &.{ " ns", " us", " ms", " s" });
}

/// Serializes coverage map fields into an allocator-owned JSON value; allocation failures propagate.
pub fn coverageMapValue(allocator: std.mem.Allocator, a: *App, kind: []const u8, set: CoverageSet, basis: []const u8, confidence: []const u8) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try putBase(allocator, &obj, a, kind, basis, confidence, &.{
        "Line-rate coverage reflects supplied evidence only; branch and condition coverage are not inferred.",
    });
    try obj.put(allocator, "coverage", try coverageSummaryValue(allocator, set));
    try obj.put(allocator, "files", try coverageFilesValue(allocator, set));
    return .{ .object = obj };
}

/// Clamps an accumulated coverage line count to the `i64` JSON range.
///
/// Coverage totals accumulate with saturating adds (`+|`) in `coverage_model`,
/// so a multi-file payload with near-`usize` line counts can push `set.total`
/// or `file.total` above `maxInt(i64)` while staying below `maxInt(usize)`. A
/// plain `@intCast(i64, x)` would then trap ("integer does not fit") under
/// ReleaseSafe and crash the read-only coverage tools. Saturating to
/// `maxInt(i64)` keeps the projection lossless for every realistic count and
/// finite for the saturated extreme.
fn coverageCountI64(count: usize) i64 {
    return std.math.cast(i64, count) orelse std.math.maxInt(i64);
}

/// Serializes coverage summary fields into an allocator-owned JSON value; allocation failures propagate.
pub fn coverageSummaryValue(allocator: std.mem.Allocator, set: CoverageSet) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "total_lines", .{ .integer = coverageCountI64(set.total) });
    try obj.put(allocator, "covered_lines", .{ .integer = coverageCountI64(set.covered) });
    try obj.put(allocator, "line_rate_bp", .{ .integer = @intCast(coverage_model.rateBp(set.covered, set.total)) });
    try obj.put(allocator, "file_count", .{ .integer = @intCast(set.files.items.len) });
    try obj.put(allocator, "source_kind", .{ .string = set.source_kind });
    return .{ .object = obj };
}

/// Serializes coverage files fields into an allocator-owned JSON value; allocation failures propagate.
pub fn coverageFilesValue(allocator: std.mem.Allocator, set: CoverageSet) !std.json.Value {
    var files = std.json.Array.init(allocator);
    for (set.files.items) |file| {
        var obj = std.json.ObjectMap.empty;
        try obj.put(allocator, "path", .{ .string = file.path });
        try obj.put(allocator, "total_lines", .{ .integer = coverageCountI64(file.total) });
        try obj.put(allocator, "covered_lines", .{ .integer = coverageCountI64(file.covered) });
        try obj.put(allocator, "line_rate_bp", .{ .integer = @intCast(coverage_model.rateBp(file.covered, file.total)) });
        try files.append(.{ .object = obj });
    }
    return .{ .array = files };
}

/// Serializes coverage diff fields into an allocator-owned JSON value; allocation failures propagate.
pub fn coverageDiffValue(allocator: std.mem.Allocator, a: *App, diff: coverage_usecase.CoverageDiff) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try putBase(allocator, &obj, a, "zig_coverage_diff", "Coverage baseline comparison", "high", &.{
        "Only file paths present in supplied evidence can be compared.",
    });
    try obj.put(allocator, "current", try coverageSummaryValue(allocator, diff.current));
    try obj.put(allocator, "baseline", try coverageSummaryValue(allocator, diff.baseline));
    try obj.put(allocator, "line_rate_delta_bp", .{ .integer = diff.line_rate_delta_bp });
    var files = std.json.Array.init(allocator);
    for (diff.current.files.items) |file| {
        const before = coverage_model.findFile(diff.baseline, file.path) orelse continue;
        var item = std.json.ObjectMap.empty;
        try item.put(allocator, "path", .{ .string = file.path });
        try item.put(allocator, "current_line_rate_bp", .{ .integer = @intCast(coverage_model.rateBp(file.covered, file.total)) });
        try item.put(allocator, "baseline_line_rate_bp", .{ .integer = @intCast(coverage_model.rateBp(before.covered, before.total)) });
        try item.put(allocator, "delta_bp", .{ .integer = @as(i64, @intCast(coverage_model.rateBp(file.covered, file.total))) - @as(i64, @intCast(coverage_model.rateBp(before.covered, before.total))) });
        try files.append(.{ .object = item });
    }
    try obj.put(allocator, "file_deltas", .{ .array = files });
    return .{ .object = obj };
}

/// Serializes coverage budget fields into an allocator-owned JSON value; allocation failures propagate.
pub fn coverageBudgetValue(allocator: std.mem.Allocator, a: *App, budget: coverage_usecase.CoverageBudget) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try putBase(allocator, &obj, a, "zig_coverage_budget_check", "Coverage budget check", "high", &.{
        "Changed-file coverage is computed only for changed paths present in supplied coverage evidence.",
    });
    try obj.put(allocator, "line_rate_bp", .{ .integer = @intCast(budget.line_rate_bp) });
    try obj.put(allocator, "min_line_rate_bp", .{ .integer = @intCast(budget.min_line_rate_bp) });
    try obj.put(allocator, "changed_line_rate_bp", .{ .integer = @intCast(budget.changed_line_rate_bp) });
    try obj.put(allocator, "min_changed_line_rate_bp", .{ .integer = @intCast(budget.min_changed_line_rate_bp) });
    try obj.put(allocator, "changed_file_count", .{ .integer = @intCast(budget.changed.count) });
    try obj.put(allocator, "passed", .{ .bool = budget.passed() });
    return .{ .object = obj };
}

/// Serializes bench samples fields into an allocator-owned JSON value; allocation failures propagate.
pub fn benchSamplesValue(allocator: std.mem.Allocator, set: BenchSet) !std.json.Value {
    var items = std.json.Array.init(allocator);
    for (set.samples.items) |sample| {
        var obj = std.json.ObjectMap.empty;
        try obj.put(allocator, "name", .{ .string = sample.name });
        try obj.put(allocator, "ns_per_iter", .{ .float = sample.ns_per_iter });
        try items.append(.{ .object = obj });
    }
    return .{ .array = items };
}

/// Serializes bench compare fields into an allocator-owned JSON value; allocation failures propagate.
pub fn benchCompareValue(allocator: std.mem.Allocator, a: *App, outcome: benchmark_usecase.CompareOutcome) !std.json.Value {
    const comparison = outcome.comparison;
    var obj = std.json.ObjectMap.empty;
    try putBase(allocator, &obj, a, "zig_bench_compare", "Benchmark baseline comparison", "medium", &.{
        "Benchmark comparisons are sensitive to machine load, CPU governor, thermal state, and benchmark harness variance.",
        "Only benchmarks named in both sets with a positive baseline timing are evaluated; when none is, the status is no_comparable_benchmarks and passed is false.",
    });
    try obj.put(allocator, "status", .{ .string = outcome.status() });
    try obj.put(allocator, "threshold_pct", .{ .integer = comparison.threshold_pct });
    try obj.put(allocator, "compared_count", .{ .integer = @intCast(comparison.compared_count) });
    try obj.put(allocator, "evaluated_count", .{ .integer = coverageCountI64(outcome.evaluated_count) });
    try obj.put(allocator, "regressions", try benchDeltasValue(allocator, comparison.regressions.items));
    try obj.put(allocator, "regression_count", .{ .integer = @intCast(comparison.regressions.items.len) });
    try obj.put(allocator, "improvements", try benchDeltasValue(allocator, comparison.improvements.items));
    try obj.put(allocator, "improvement_count", .{ .integer = @intCast(comparison.improvements.items.len) });
    try obj.put(allocator, "worst_regression_pct", .{ .float = comparison.worst_regression_pct });
    try obj.put(allocator, "passed", .{ .bool = outcome.passed() });
    return .{ .object = obj };
}

/// Serializes bench deltas fields into an allocator-owned JSON value; allocation failures propagate.
fn benchDeltasValue(allocator: std.mem.Allocator, deltas: []benchmark_model.BenchDelta) !std.json.Value {
    var items = std.json.Array.init(allocator);
    for (deltas) |delta| {
        var obj = std.json.ObjectMap.empty;
        try obj.put(allocator, "name", .{ .string = delta.name });
        try obj.put(allocator, "baseline_ns_per_iter", .{ .float = delta.baseline_ns_per_iter });
        try obj.put(allocator, "current_ns_per_iter", .{ .float = delta.current_ns_per_iter });
        try obj.put(allocator, "delta_pct", .{ .float = delta.delta_pct });
        try items.append(.{ .object = obj });
    }
    return .{ .array = items };
}

/// Serializes bench run artifact fields into an allocator-owned JSON value; allocation failures propagate.
pub fn benchRunArtifactValue(allocator: std.mem.Allocator, a: *App, argv: []const []const u8, timeout_ms: i64, result: CommandRunResult, parsed: BenchSet) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try putBase(allocator, &obj, a, "zig_bench_run", "Executed caller-supplied benchmark command", "medium", &.{
        "Timing parser recognizes simple textual ns/us/ms/s lines; keep raw command output for audit.",
    });
    try obj.put(allocator, "command_argv", try argvValue(allocator, argv));
    try obj.put(allocator, "timeout_ms", .{ .integer = timeout_ms });
    try obj.put(allocator, "command_result", try commandResultValue(allocator, "benchmark command", argv, a.workspace.root, timeout_ms, result));
    try obj.put(allocator, "benchmarks", try benchSamplesValue(allocator, parsed));
    try obj.put(allocator, "benchmark_count", .{ .integer = @intCast(parsed.samples.items.len) });
    return .{ .object = obj };
}

/// Serializes bench discover fields into an allocator-owned JSON value; allocation failures propagate.
pub fn benchDiscoverValue(allocator: std.mem.Allocator, a: *App, limit: usize) !std.json.Value {
    var suites = std.json.Array.init(allocator);
    const scan = try a.workspace.scanDirectory(allocator, ".", null);
    defer scan.deinit(allocator);
    var seen: usize = 0;
    for (scan.entries) |entry| {
        if (seen >= limit) break;
        if (zig_analysis.skipWorkspacePath(entry.path)) continue;
        if (!std.mem.endsWith(u8, entry.path, ".zig") and std.mem.indexOf(u8, entry.path, "bench") == null) continue;
        const bytes = a.workspace.readFileAlloc(a.io, entry.path, 128 * 1024) catch continue;
        defer allocator.free(bytes);
        const lower = try asciiLowerAlloc(allocator, bytes);
        defer allocator.free(lower);
        if (!containsAny(lower, &.{ "benchmark", "zbench", "bench" })) continue;
        seen += 1;
        var obj = std.json.ObjectMap.empty;
        try obj.put(allocator, "path", .{ .string = try allocator.dupe(u8, entry.path) });
        try obj.put(allocator, "confidence", .{ .string = if (containsAny(lower, &.{"zbench"})) "high" else "medium" });
        try obj.put(allocator, "suggested_command", .{ .string = if (std.mem.eql(u8, entry.path, "build.zig")) "zig build bench" else "zig build bench" });
        try suites.append(.{ .object = obj });
    }
    var obj = std.json.ObjectMap.empty;
    try putBase(allocator, &obj, a, "zig_bench_discover", "Workspace benchmark discovery", "medium", &.{
        "Discovery is heuristic; projects may use custom build steps or external benchmark harnesses.",
    });
    try obj.put(allocator, "suites", .{ .array = suites });
    try obj.put(allocator, "suite_count", .{ .integer = @intCast(suites.items.len) });
    return .{ .object = obj };
}

/// Serializes coverage run artifact fields into an allocator-owned JSON value; allocation failures propagate.
pub fn coverageRunArtifactValue(allocator: std.mem.Allocator, a: *App, args: ?std.json.Value, command_result: std.json.Value) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try putBase(allocator, &obj, a, "zig_coverage_run_artifact", "Coverage command run evidence", "medium", &.{
        "Coverage artifacts named by the command are not parsed automatically by this run artifact.",
    });
    try obj.put(allocator, "target", stringOrNull(argString(args, "target")));
    try obj.put(allocator, "coverage_backend", .{ .string = argString(args, "coverage_backend") orelse "caller_command" });
    try obj.put(allocator, "coverage_artifacts", stringOrNull(argString(args, "coverage_artifacts")));
    try obj.put(allocator, "command_result", command_result);
    return .{ .object = obj };
}

/// Serializes profile summary fields into an allocator-owned JSON value; allocation failures propagate.
pub fn profileSummaryValue(allocator: std.mem.Allocator, a: *App, kind: []const u8, bytes: []const u8, basis: []const u8, limit: usize) !std.json.Value {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
    defer parsed.deinit();
    var thread_names = std.json.Array.init(allocator);
    var sample_count: usize = 0;
    var frame_count: usize = 0;
    if (parsed.value == .object) {
        if (parsed.value.object.get("threads")) |threads| if (threads == .array) {
            for (threads.array.items[0..@min(limit, threads.array.items.len)]) |thread| {
                if (thread != .object) continue;
                if (stringField(thread.object, "name")) |name| try thread_names.append(.{ .string = try allocator.dupe(u8, name) });
                // Declared lengths are caller data: three threads claiming
                // maxInt(i64) samples must saturate, not trap the server.
                if (thread.object.get("samples")) |samples| sample_count +|= profileSamplesCount(samples);
                if (thread.object.get("frameTable")) |frames| frame_count +|= profileArrayLikeLength(frames);
            }
        };
    }
    var obj = std.json.ObjectMap.empty;
    try putBase(allocator, &obj, a, kind, basis, "medium", &.{
        "Profile summary extracts common Firefox/Samply JSON fields and does not symbolize native stacks.",
    });
    try obj.put(allocator, "thread_names", .{ .array = thread_names });
    try obj.put(allocator, "thread_count", .{ .integer = @intCast(thread_names.items.len) });
    try obj.put(allocator, "sample_count", .{ .integer = coverageCountI64(sample_count) });
    try obj.put(allocator, "frame_count", .{ .integer = coverageCountI64(frame_count) });
    return .{ .object = obj };
}

/// Serializes profile import fields into an allocator-owned JSON value; allocation failures propagate.
pub fn profileImportValue(allocator: std.mem.Allocator, a: *App, bytes: []const u8, source_kind: []const u8) !std.json.Value {
    const summary = try profileSummaryValue(allocator, a, "zig_samply_import", bytes, "Imported profile evidence", 20);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
    defer parsed.deinit();
    const profile = try cloneValue(allocator, parsed.value);
    var obj = std.json.ObjectMap.empty;
    try putBase(allocator, &obj, a, "zig_samply_import", "Normalized imported profile artifact", "medium", &.{
        "Import preserves the source profile JSON and adds zigars summary metadata.",
    });
    try obj.put(allocator, "source_kind", .{ .string = source_kind });
    try obj.put(allocator, "summary", summary);
    try obj.put(allocator, "profile", profile);
    return .{ .object = obj };
}

/// Serializes tracy plan fields into an allocator-owned JSON value; allocation failures propagate.
pub fn tracyPlanValue(allocator: std.mem.Allocator, a: *App, limit: usize) !std.json.Value {
    var signals = std.json.Array.init(allocator);
    const scan = try a.workspace.scanDirectory(allocator, ".", null);
    defer scan.deinit(allocator);
    var seen: usize = 0;
    for (scan.entries) |entry| {
        if (seen >= limit) break;
        if (!std.mem.endsWith(u8, entry.path, ".zig") or zig_analysis.skipWorkspacePath(entry.path)) continue;
        const bytes = a.workspace.readFileAlloc(a.io, entry.path, 128 * 1024) catch continue;
        defer allocator.free(bytes);
        if (!containsAny(bytes, &.{ "Tracy", "tracy", "ZoneScoped", "TracyCZone", "TracyFrameMark", "enable_tracy" })) continue;
        seen += 1;
        var signal = std.json.ObjectMap.empty;
        try signal.put(allocator, "path", .{ .string = try allocator.dupe(u8, entry.path) });
        try signal.put(allocator, "line", .{ .integer = @intCast(firstSignalLine(bytes)) });
        try signals.append(.{ .object = signal });
    }
    var steps = std.json.Array.init(allocator);
    try steps.append(.{ .string = "Confirm the application is built with Tracy instrumentation enabled." });
    try steps.append(.{ .string = "Start the workload, then use zig_tracy_capture with an explicit tracy_capture_path when Tracy tooling is installed." });
    var obj = std.json.ObjectMap.empty;
    try putBase(allocator, &obj, a, "zig_tracy_plan", "Tracy instrumentation and capture plan", "medium", &.{
        "Static detection is heuristic; build options and linked Tracy libraries may be project-specific.",
    });
    try obj.put(allocator, "signals", .{ .array = signals });
    try obj.put(allocator, "signal_count", .{ .integer = @intCast(signals.items.len) });
    try obj.put(allocator, "steps", .{ .array = steps });
    try obj.put(allocator, "instrumentation_status", .{ .string = if (signals.items.len > 0) "signals_found" else "no_static_signals" });
    return .{ .object = obj };
}

/// Implements maybe write artifact workflow logic using caller-owned inputs.
pub fn maybeWriteArtifact(a: *App, result_allocator: std.mem.Allocator, scratch: std.mem.Allocator, args: ?std.json.Value, tool_name: []const u8, value: std.json.Value, output: []const u8, artifact_kind: []const u8, argv: []const []const u8) !Result {
    const bytes = serializeAlloc(scratch, value) catch return error.OutOfMemory;
    const apply = argBool(args, "apply", false);
    var obj = value.object;
    try obj.put(scratch, "output", .{ .string = output });
    try obj.put(scratch, "artifact_identity", artifactIdentityValue(scratch, a, output, bytes) catch .null);
    try obj.put(scratch, "preimage_identity", preimageIdentityForPath(a, scratch, output) catch .null);
    try obj.put(scratch, "applied", .{ .bool = apply });
    try obj.put(scratch, "requires_apply", .{ .bool = !apply });
    if (apply) {
        writeAndRegisterArtifact(a, scratch, output, bytes, tool_name, artifact_kind, argv, "", "", "", "performance workflow artifact") catch |err| return artifactWriteErrorResult(a, result_allocator, tool_name, output, err);
    }
    return structured(result_allocator, .{ .object = obj });
}

/// Implements register existing artifact result workflow logic using caller-owned inputs.
pub fn registerExistingArtifactResult(a: *App, result_allocator: std.mem.Allocator, scratch: std.mem.Allocator, tool_name: []const u8, path: []const u8, artifact_kind: []const u8, argv: []const []const u8, backend: []const u8, notes: []const u8, apply: bool) !Result {
    const bytes = a.workspace.readFileAlloc(a.io, path, max_evidence_bytes) catch |err| return artifactReadErrorResult(a, result_allocator, tool_name, path, err);
    defer result_allocator.free(bytes);
    const resolved_abs = a.workspace.resolve(path) catch |err| return workspacePathErrorResult(a, result_allocator, tool_name, path, err);
    defer a.workspace.allocator.free(resolved_abs);
    const abs_path = scratch.dupe(u8, resolved_abs) catch return error.OutOfMemory;
    const identity = artifacts.identityFromBytes(scratch, path, abs_path, bytes) catch return error.OutOfMemory;
    if (apply) {
        registerArtifact(a, scratch, .{
            .identity = identity,
            .provenance = .{
                .producer = tool_name,
                .artifact_kind = artifact_kind,
                .command_argv = argv,
                .backend_name = backend,
                .notes = notes,
                .toolchain = toolchainProvenance(a),
            },
            .indexed_at_unix_ms = unixMs(a),
        }) catch |err| return workspacePathErrorResult(a, result_allocator, tool_name, path, err);
    }
    var obj = std.json.ObjectMap.empty;
    try putBase(scratch, &obj, a, tool_name, "Profile artifact identity and registry handling", "high", &.{
        "Artifact registration records file identity and provenance; it does not validate profiler-specific semantics.",
    });
    try obj.put(scratch, "artifact_identity", artifacts.entryValue(scratch, .{ .identity = identity, .provenance = .{ .producer = tool_name, .artifact_kind = artifact_kind, .command_argv = argv, .backend_name = backend, .notes = notes, .toolchain = toolchainProvenance(a) }, .indexed_at_unix_ms = unixMs(a) }) catch .null);
    try obj.put(scratch, "applied", .{ .bool = apply });
    try obj.put(scratch, "requires_apply", .{ .bool = !apply });
    return structured(result_allocator, .{ .object = obj });
}

/// Writes and register artifact fields to the provided JSON stream and propagates writer failures.
pub fn writeAndRegisterArtifact(a: *App, allocator: std.mem.Allocator, path: []const u8, bytes: []const u8, producer: []const u8, artifact_kind: []const u8, argv: []const []const u8, backend: []const u8, backend_version: []const u8, target: []const u8, notes: []const u8) !void {
    try a.workspace.putFile(path, bytes);
    const resolved_abs = try a.workspace.resolveOutput(path);
    defer a.workspace.allocator.free(resolved_abs);
    const abs_path = try allocator.dupe(u8, resolved_abs);
    const identity = try artifacts.identityFromBytes(allocator, path, abs_path, bytes);
    try registerArtifact(a, allocator, .{
        .identity = identity,
        .provenance = .{
            .producer = producer,
            .artifact_kind = artifact_kind,
            .command_argv = argv,
            .backend_name = backend,
            .backend_version = backend_version,
            .target = target,
            .notes = notes,
            .toolchain = toolchainProvenance(a),
        },
        .indexed_at_unix_ms = unixMs(a),
    });
}

/// Implements register artifact workflow logic using caller-owned inputs.
fn registerArtifact(a: *App, allocator: std.mem.Allocator, entry: artifacts.RegistryEntry) !void {
    try recordArtifact(a, allocator, entry);
}

/// Serializes artifact identity fields into an allocator-owned JSON value; allocation failures propagate.
pub fn artifactIdentityValue(allocator: std.mem.Allocator, a: *App, path: []const u8, bytes: []const u8) !std.json.Value {
    const resolved_abs = try a.workspace.resolveOutput(path);
    defer a.workspace.allocator.free(resolved_abs);
    const abs_path = try allocator.dupe(u8, resolved_abs);
    const identity = try artifacts.identityFromBytes(allocator, path, abs_path, bytes);
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "path", .{ .string = path });
    try obj.put(allocator, "abs_path", .{ .string = abs_path });
    try obj.put(allocator, "bytes", .{ .integer = @intCast(bytes.len) });
    try obj.put(allocator, "sha256", .{ .string = identity.sha256 });
    return .{ .object = obj };
}

/// Builds preimage identity metadata for the requested workspace path.
pub fn preimageIdentityForPath(a: *App, allocator: std.mem.Allocator, path: []const u8) !std.json.Value {
    const bytes = a.workspace.readFileAlloc(a.io, path, max_evidence_bytes) catch |err| switch (err) {
        error.FileNotFound => return preimageValue(allocator, false, 0, ""),
        else => return err,
    };
    defer allocator.free(bytes);
    const hash = try artifacts.sha256Hex(allocator, bytes);
    return preimageValue(allocator, true, bytes.len, hash);
}

/// Reads what is at a run-mode tool's `output` before its command runs. A
/// missing file is a normal (absent) preimage. error.Unavailable is what the
/// workspace port reports for a path that exists but cannot be read as a
/// file (a directory, or a path through a file), so the artifact write would
/// fail after the command ran: the caller refuses the run instead. Other read
/// failures leave the preimage unknown (null) for the write to report.
pub fn outputPreimage(a: *App, allocator: std.mem.Allocator, path: []const u8) !std.json.Value {
    return preimageIdentityForPath(a, allocator, path) catch |err| switch (err) {
        error.OutOfMemory, error.Unavailable => return err,
        else => .null,
    };
}

/// Serializes preimage fields into an allocator-owned JSON value; allocation failures propagate.
fn preimageValue(allocator: std.mem.Allocator, exists: bool, bytes: usize, sha256: []const u8) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "exists", .{ .bool = exists });
    try obj.put(allocator, "bytes", .{ .integer = @intCast(bytes) });
    try obj.put(allocator, "sha256", if (exists) .{ .string = sha256 } else .null);
    return .{ .object = obj };
}

/// Implements put base workflow logic using caller-owned inputs.
pub fn putBase(allocator: std.mem.Allocator, obj: *std.json.ObjectMap, a: *App, kind: []const u8, evidence_basis: []const u8, confidence: []const u8, limitations: []const []const u8) !void {
    try obj.put(allocator, "kind", .{ .string = kind });
    try obj.put(allocator, "schema_version", .{ .integer = schema_version });
    try obj.put(allocator, "evidence_basis", .{ .string = evidence_basis });
    try obj.put(allocator, "backend_status", try backendStatusValue(allocator, "not_required", true, "not_used", "No external backend is required for this operation.", ""));
    try obj.put(allocator, "command_argv", try argvValue(allocator, &.{}));
    try obj.put(allocator, "toolchain", try toolchainValue(allocator, a));
    try obj.put(allocator, "target", .null);
    try obj.put(allocator, "artifact_identity", .null);
    try obj.put(allocator, "baseline_identity", .null);
    try obj.put(allocator, "confidence", .{ .string = confidence });
    try obj.put(allocator, "limitations", try stringArrayValue(allocator, limitations));
    try obj.put(allocator, "skipped_validation", try stringArrayValue(allocator, &.{}));
}

/// Serializes backend status fields into an allocator-owned JSON value; allocation failures propagate.
pub fn backendStatusValue(allocator: std.mem.Allocator, backend: []const u8, ok: bool, status: []const u8, resolution: []const u8, configured_path: []const u8) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "backend", .{ .string = backend });
    try obj.put(allocator, "ok", .{ .bool = ok });
    try obj.put(allocator, "status", .{ .string = status });
    try obj.put(allocator, "resolution", .{ .string = resolution });
    try obj.put(allocator, "configured_path", .{ .string = configured_path });
    return .{ .object = obj };
}

/// Serializes toolchain fields into an allocator-owned JSON value; allocation failures propagate.
fn toolchainValue(allocator: std.mem.Allocator, a: *App) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "zig_path", .{ .string = a.config.zig_path });
    try obj.put(allocator, "zls_path", .{ .string = a.config.zls_path });
    try obj.put(allocator, "zflame_path", .{ .string = a.config.zflame_path });
    try obj.put(allocator, "diff_folded_path", .{ .string = a.config.diff_folded_path });
    return .{ .object = obj };
}

/// Implements toolchain provenance workflow logic using caller-owned inputs.
fn toolchainProvenance(a: *App) artifacts.Toolchain {
    return .{
        .zig_path = a.config.zig_path,
        .zls_path = a.config.zls_path,
        .zflame_path = a.config.zflame_path,
        .diff_folded_path = a.config.diff_folded_path,
    };
}

/// Serializes string array fields into an allocator-owned JSON value; allocation failures propagate.
pub fn stringArrayValue(allocator: std.mem.Allocator, values: []const []const u8) !std.json.Value {
    var array = std.json.Array.init(allocator);
    for (values) |value| try array.append(.{ .string = value });
    return .{ .array = array };
}

/// Extracts string or null data from JSON input without taking ownership of borrowed values.
pub fn stringOrNull(value: ?[]const u8) std.json.Value {
    return if (value) |text| .{ .string = text } else .null;
}

/// Implements int field workflow logic using caller-owned inputs.
pub fn intField(obj: std.json.ObjectMap, name: []const u8) ?i64 {
    const value = obj.get(name) orelse return null;
    return switch (value) {
        .integer => |i| i,
        .float => |f| floatToInt(f),
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch null,
        else => null,
    };
}

/// Safely narrows a JSON float to i64, returning null for NaN/inf or out-of-range values
/// so a malformed number never traps under ReleaseSafe.
fn floatToInt(value: f64) ?i64 {
    if (!std.math.isFinite(value)) return null;
    const max: f64 = @floatFromInt(std.math.maxInt(i64));
    const min: f64 = @floatFromInt(std.math.minInt(i64));
    if (value >= max or value < min) return null;
    return @intFromFloat(value);
}

/// Implements float field workflow logic using caller-owned inputs.
pub fn floatField(obj: std.json.ObjectMap, name: []const u8) ?f64 {
    const value = obj.get(name) orelse return null;
    return switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

/// Extracts string field data from JSON input without taking ownership of borrowed values.
pub fn stringField(obj: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = obj.get(name) orelse return null;
    return switch (value) {
        .string => |s| s,
        else => null,
    };
}

/// Implements elapsed ms workflow logic using caller-owned inputs.
fn elapsedMs(io: std.Io, started_ns: anytype) i64 {
    const duration_ns = std.Io.Clock.now(.real, io).nanoseconds - started_ns;
    if (duration_ns <= 0) return 0;
    return @intCast(@divTrunc(duration_ns, std.time.ns_per_ms));
}

/// Releases argv allocations; callers must not reuse freed items.
pub fn freeArgv(allocator: std.mem.Allocator, argv: []const []const u8) void {
    for (argv) |arg| allocator.free(arg);
    allocator.free(argv);
}

/// Extracts json array length data from JSON input without taking ownership of borrowed values.
pub fn jsonArrayLength(value: std.json.Value) usize {
    return switch (value) {
        .array => |array| array.items.len,
        else => 0,
    };
}

/// Implements profile samples count workflow logic using caller-owned inputs.
pub fn profileSamplesCount(value: std.json.Value) usize {
    if (value == .object) {
        if (value.object.get("data")) |data| return profileArrayLikeLength(data);
    }
    return profileArrayLikeLength(value);
}

/// Implements profile array like length workflow logic using caller-owned inputs.
fn profileArrayLikeLength(value: std.json.Value) usize {
    return switch (value) {
        .array => |array| array.items.len,
        .object => |obj| if (obj.get("length")) |len| std.math.cast(usize, @max(0, switch (len) {
            .integer => |i| i,
            else => 0,
        })) orelse std.math.maxInt(usize) else 0,
        else => 0,
    };
}

/// Implements first signal line workflow logic using caller-owned inputs.
pub fn firstSignalLine(bytes: []const u8) usize {
    var line: usize = 1;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |text| : (line += 1) {
        if (containsAny(text, &.{ "Tracy", "tracy", "ZoneScoped", "TracyCZone", "TracyFrameMark", "enable_tracy" })) return line;
    }
    return 1;
}

/// Reports whether any matches the caller-provided data.
pub fn containsAny(haystack: []const u8, needles: []const []const u8) bool {
    for (needles) |needle| if (std.mem.indexOf(u8, haystack, needle) != null) return true;
    return false;
}

/// Implements ascii lower alloc workflow logic using caller-owned inputs.
pub fn asciiLowerAlloc(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    const out = try allocator.dupe(u8, input);
    for (out) |*ch| ch.* = std.ascii.toLower(ch.*);
    return out;
}

/// Appends one evidence slot and reports whether the caller actually supplied
/// it: an absent or blank value is recorded as not provided.
pub fn appendEvidencePointer(allocator: std.mem.Allocator, evidence: *std.json.Array, name: []const u8, value: ?[]const u8) !bool {
    const provided = if (value) |text| std.mem.trim(u8, text, " \t\r\n").len > 0 else false;
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "name", .{ .string = name });
    try obj.put(allocator, "provided", .{ .bool = provided });
    try obj.put(allocator, "value", stringOrNull(value));
    try evidence.append(.{ .object = obj });
    return provided;
}

/// Serializes hint fields into an allocator-owned JSON value; allocation failures propagate.
pub fn hintValue(allocator: std.mem.Allocator, kind: []const u8, text: []const u8) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = kind });
    try obj.put(allocator, "text", .{ .string = text });
    return .{ .object = obj };
}

/// Implements samply record argv workflow logic using caller-owned inputs.
pub fn samplyRecordArgv(allocator: std.mem.Allocator, samply_path: []const u8, output_abs: []const u8, command_argv: []const []const u8) ![]const []const u8 {
    var argv = std.ArrayList([]const u8).empty;
    try argv.appendSlice(allocator, &.{ samply_path, "record", "-o", output_abs, "--" });
    try argv.appendSlice(allocator, command_argv);
    return argv.toOwnedSlice(allocator);
}

/// Implements tracy capture argv workflow logic using caller-owned inputs.
pub fn tracyCaptureArgv(allocator: std.mem.Allocator, tracy_path: []const u8, output_abs: []const u8, address: []const u8, port: i64, seconds: i64) ![]const []const u8 {
    const port_text = try std.fmt.allocPrint(allocator, "{d}", .{port});
    const seconds_text = try std.fmt.allocPrint(allocator, "{d}", .{seconds});
    var argv = std.ArrayList([]const u8).empty;
    try argv.appendSlice(allocator, &.{ tracy_path, "-o", output_abs, "-a", address, "-p", port_text, "-s", seconds_text });
    return argv.toOwnedSlice(allocator);
}

/// Implements backend preview result workflow logic using caller-owned inputs.
pub fn backendPreviewResult(a: *App, result_allocator: std.mem.Allocator, scratch: std.mem.Allocator, tool_name: []const u8, backend: []const u8, operation: []const u8, argv: []const []const u8, output: []const u8, basis: []const u8) !Result {
    var obj = std.json.ObjectMap.empty;
    try putBase(scratch, &obj, a, tool_name, basis, "medium", &.{
        "The external backend is not executed until apply=true.",
    });
    try obj.put(scratch, "backend_status", try backendStatusValue(scratch, backend, false, "not_probed", "Preview mode does not probe or execute the backend.", argv[0]));
    try obj.put(scratch, "operation", .{ .string = operation });
    try obj.put(scratch, "command_argv", try argvValue(scratch, argv));
    try obj.put(scratch, "output", .{ .string = output });
    try obj.put(scratch, "preimage_identity", preimageIdentityForPath(a, scratch, output) catch .null);
    try obj.put(scratch, "applied", .{ .bool = false });
    try obj.put(scratch, "requires_apply", .{ .bool = true });
    return structured(result_allocator, .{ .object = obj });
}

/// Implements ensure parent dir workflow logic using caller-owned inputs.
pub fn ensureParentDir(a: *App, abs_path: []const u8) !void {
    try a.workspace.ensureParentForAbsoluteOutput(abs_path);
}

/// Implements command result failure workflow logic using caller-owned inputs.
pub fn commandResultFailure(result_allocator: std.mem.Allocator, scratch: std.mem.Allocator, a: *App, tool_name: []const u8, argv: []const []const u8, timeout_ms: i64, run: CommandRunResult) !Result {
    var obj = std.json.ObjectMap.empty;
    try putBase(scratch, &obj, a, tool_name, "External backend command failed", "high", &.{
        "Inspect stdout and stderr from the backend command before trusting any partial artifact.",
    });
    try obj.put(scratch, "ok", .{ .bool = false });
    try obj.put(scratch, "command_result", try commandResultValue(scratch, tool_name, argv, a.workspace.root, timeout_ms, run));
    return structured(result_allocator, .{ .object = obj });
}

/// Implements unsupported backend result workflow logic using caller-owned inputs.
pub fn unsupportedBackendResult(a: *App, allocator: std.mem.Allocator, backend: []const u8, operation: []const u8, resolution: []const u8) !Result {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "backend_error" });
    try obj.put(allocator, "ok", .{ .bool = false });
    try obj.put(allocator, "backend", .{ .string = backend });
    try obj.put(allocator, "operation", .{ .string = operation });
    try obj.put(allocator, "error", .{ .string = "UnsupportedPlatform" });
    try obj.put(allocator, "error_kind", .{ .string = "unsupported_platform" });
    try obj.put(allocator, "platform", .{ .string = a.context.platform.os });
    try obj.put(allocator, "resolution", .{ .string = resolution });
    return structured(allocator, .{ .object = obj });
}

/// Implements performance tool error workflow logic using caller-owned inputs.
pub fn performanceToolError(allocator: std.mem.Allocator, tool_name: []const u8, operation: []const u8, err: anyerror) !Result {
    return toolErrorFromError(allocator, .{
        .tool = tool_name,
        .operation = operation,
        .phase = "performance_workflow",
        .code = "performance_evidence_failed",
        .category = "analysis",
        .resolution = "Provide readable LCOV, zigars coverage JSON, benchmark JSON, or simple textual benchmark timing evidence and retry.",
    }, err);
}

/// Error result for comparison evidence that is unreadable or is not a
/// comparison at all; such evidence is reported, never scored as a pass.
pub fn comparisonEvidenceError(allocator: std.mem.Allocator, tool_name: []const u8, err: anyerror) !Result {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return toolErrorFromError(allocator, .{
        .tool = tool_name,
        .operation = "parse_comparison",
        .phase = "performance_workflow",
        .code = if (err == error.NotComparisonEvidence) "not_comparison_evidence" else "invalid_comparison_evidence",
        .category = "analysis",
        .resolution = "Pass complete benchmark comparison JSON, such as a zig_bench_compare result with regression_count or a regressions list, then retry.",
    }, err);
}
