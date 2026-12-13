//! Performance benchmark use-case adapters for parse/compare/budget/profile planning flows.
const std = @import("std");

const benchmark_model = @import("../../../domain/performance/benchmark_model.zig");

/// Carries evidence request data across use case and port boundaries.
pub const EvidenceRequest = struct {
    bytes: []const u8,
    source_kind: []const u8,
};

/// Carries compare request data across use case and port boundaries.
pub const CompareRequest = struct {
    current: EvidenceRequest,
    baseline: EvidenceRequest,
    /// Per-benchmark regression tolerance, in percent of baseline ns/iter; a sample
    /// counts as a regression only once it slows down by more than this much.
    threshold_pct: i64 = 5,
};

/// Carries budget request data across use case and port boundaries.
pub const BudgetRequest = struct {
    /// Pre-computed benchmark comparison JSON (output of `compare`), parsed for a summary.
    comparison: []const u8,
    /// Gate ceiling: a budget passes only if the worst regression is within this percent.
    max_regression_pct: f64 = 5,
};

/// Carries profile regression request data across use case and port boundaries.
pub const ProfileRegressionRequest = struct {
    comparison: []const u8,
    backend: []const u8 = "samply",
    /// A reported regression counts toward the plan only when it is slower than its
    /// baseline by more than this percent.
    threshold_pct: f64 = 5,
};

/// Why comparison evidence could not be turned into a verdict.
pub const ComparisonEvidenceError = error{
    /// The evidence is empty, truncated, or otherwise not parseable JSON, or a
    /// field that carries the verdict has a value that is not a usable number.
    InvalidComparisonEvidence,
    /// The evidence is valid JSON but does not describe a benchmark comparison
    /// (no `regression_count` and no `regressions` list).
    NotComparisonEvidence,
    OutOfMemory,
};

/// What a benchmark comparison says, read from its structured fields only.
pub const ComparisonSummary = struct {
    /// Regressions the evidence reports, by its own classification.
    regression_count: usize,
    /// Largest reported regression in percent; null when the evidence names
    /// regressions without any usable magnitude.
    worst_regression_pct: ?f64,
    /// Benchmarks the comparison could measure, when the evidence says so
    /// (`evaluated_count`, else `compared_count`).
    evaluated_count: ?usize,
    /// How many of the reported regressions exceed `ProfileRegressionRequest.threshold_pct`;
    /// regressions without a magnitude are counted, since they cannot be ruled out.
    over_threshold_count: usize = 0,

    /// True when the evidence states that nothing could be compared, so it
    /// cannot support a pass verdict.
    pub fn nothingCompared(self: ComparisonSummary) bool {
        return if (self.evaluated_count) |count| count == 0 else false;
    }
};

/// Outcome labels shared by the comparison, gate, and budget results.
pub const status_passed = "passed";
pub const status_regressed = "regressed";
pub const status_over_budget = "over_budget";
pub const status_no_comparable_benchmarks = "no_comparable_benchmarks";

/// Carries budget result data across use case and port boundaries.
pub const BudgetResult = struct {
    summary: ComparisonSummary,
    max_regression_pct: f64,

    /// `passed` only when the evidence compared something and either reports no
    /// regression or proves every regression stays within `max_regression_pct`.
    /// Regressions without a usable magnitude are over budget: they cannot be
    /// shown to fit.
    pub fn status(self: BudgetResult) []const u8 {
        if (self.summary.nothingCompared()) return status_no_comparable_benchmarks;
        if (self.summary.regression_count == 0) return status_passed;
        const worst = self.summary.worst_regression_pct orelse return status_over_budget;
        return if (worst > 0 and worst <= self.max_regression_pct) status_passed else status_over_budget;
    }

    /// True when `status` is `passed`.
    pub fn passed(self: BudgetResult) bool {
        return std.mem.eql(u8, self.status(), status_passed);
    }
};

/// A comparison together with how much of it could actually be measured.
pub const CompareOutcome = struct {
    comparison: benchmark_model.BenchComparison,
    /// Benchmarks named in both sets whose baseline timing is positive; only
    /// these can show a regression or an improvement.
    evaluated_count: usize,

    /// Releases the owned comparison.
    pub fn deinit(self: *CompareOutcome, allocator: std.mem.Allocator) void {
        self.comparison.deinit(allocator);
    }

    /// `no_comparable_benchmarks` when nothing could be measured (disjoint
    /// names or zero baselines), otherwise `regressed` or `passed`.
    pub fn status(self: CompareOutcome) []const u8 {
        if (self.evaluated_count == 0) return status_no_comparable_benchmarks;
        return if (self.comparison.passed()) status_passed else status_regressed;
    }

    /// True only when at least one benchmark was measured and none regressed.
    pub fn passed(self: CompareOutcome) bool {
        return self.evaluated_count > 0 and self.comparison.passed();
    }
};

/// Carries profile regression plan data across use case and port boundaries.
pub const ProfileRegressionPlan = struct {
    summary: ComparisonSummary,
    backend: []const u8,
    threshold_pct: f64 = 5,

    /// True when at least one benchmark regressed beyond the threshold, i.e.
    /// focused profiling is worthwhile.
    pub fn needsProfile(self: ProfileRegressionPlan) bool {
        return self.summary.over_threshold_count > 0;
    }

    /// Ordered zigars tool ids to drive the follow-up profiling, selected by backend
    /// (Tracy vs. the default samply/perf path). Returns a static slice; no allocation.
    pub fn recommendedTools(self: ProfileRegressionPlan) []const []const u8 {
        if (std.mem.eql(u8, self.backend, "tracy")) {
            return &.{ "zig_tracy_plan", "zig_tracy_capture", "zig_tracy_hints" };
        }
        return &.{ "zig_samply_record", "zig_samply_summary", "zig_perf_evidence_pack" };
    }
};

/// Parses benchmark input using caller-provided storage; malformed input and allocation failures propagate.
pub fn parse(allocator: std.mem.Allocator, request: EvidenceRequest) !benchmark_model.BenchSet {
    return benchmark_model.parseEvidence(allocator, request.bytes, request.source_kind);
}

/// Parses both evidence blobs and classifies each shared benchmark as regression or
/// improvement against `threshold_pct`. The two parsed sets are scratch and freed here.
pub fn compare(allocator: std.mem.Allocator, request: CompareRequest) !benchmark_model.BenchComparison {
    // Returned comparison owns allocated slices; caller deinitializes it.
    var current = try parse(allocator, request.current);
    defer current.deinit(allocator);
    var baseline = try parse(allocator, request.baseline);
    defer baseline.deinit(allocator);
    return benchmark_model.compare(allocator, current, baseline, request.threshold_pct);
}

/// Like `compare`, and also counts how many benchmarks could be measured, so a
/// caller can tell "no regression" from "nothing was compared".
pub fn compareEvaluated(allocator: std.mem.Allocator, request: CompareRequest) !CompareOutcome {
    var current = try parse(allocator, request.current);
    defer current.deinit(allocator);
    var baseline = try parse(allocator, request.baseline);
    defer baseline.deinit(allocator);
    var evaluated: usize = 0;
    for (current.samples.items) |sample| {
        const before = benchmark_model.findSample(baseline, sample.name) orelse continue;
        if (before.ns_per_iter > 0) evaluated += 1;
    }
    return .{
        .comparison = try benchmark_model.compare(allocator, current, baseline, request.threshold_pct),
        .evaluated_count = evaluated,
    };
}

/// Summarizes a prior comparison JSON into pass/fail against `max_regression_pct`.
/// Evidence that is missing, truncated, or not a comparison is an error, never a pass.
pub fn budget(allocator: std.mem.Allocator, request: BudgetRequest) ComparisonEvidenceError!BudgetResult {
    return .{
        .summary = try comparisonSummary(allocator, request.comparison, request.max_regression_pct),
        .max_regression_pct = request.max_regression_pct,
    };
}

/// Builds a profiling plan from comparison evidence; only regressions beyond
/// `threshold_pct` call for a profile. Unusable evidence is an error.
pub fn planProfileRegression(allocator: std.mem.Allocator, request: ProfileRegressionRequest) ComparisonEvidenceError!ProfileRegressionPlan {
    return .{
        .summary = try comparisonSummary(allocator, request.comparison, request.threshold_pct),
        .backend = request.backend,
        .threshold_pct = request.threshold_pct,
    };
}

/// Reads a comparison summary from JSON evidence: a `zig_bench_compare` result,
/// a `zig_bench_regression_gate` session (its `comparison` or `validation`
/// object), or any object with `regression_count` or a `regressions` list.
/// `threshold_pct` only feeds `over_threshold_count`.
pub fn comparisonSummary(allocator: std.mem.Allocator, bytes: []const u8, threshold_pct: f64) ComparisonEvidenceError!ComparisonSummary {
    const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidComparisonEvidence;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidComparisonEvidence,
    };
    defer parsed.deinit();
    const root = comparisonObject(parsed.value) orelse return error.NotComparisonEvidence;

    var listed: usize = 0;
    var listed_with_delta: usize = 0;
    var listed_over_threshold: usize = 0;
    var listed_worst: ?f64 = null;
    if (root.get("regressions")) |regressions| {
        if (regressions != .array) return error.InvalidComparisonEvidence;
        listed = regressions.array.items.len;
        for (regressions.array.items) |item| {
            if (item != .object) continue;
            const delta = numberValue(item.object.get("delta_pct") orelse continue) orelse continue;
            listed_with_delta += 1;
            if (delta > threshold_pct) listed_over_threshold += 1;
            listed_worst = if (listed_worst) |worst| @max(worst, delta) else delta;
        }
    }
    // A stated count and a listed count that disagree are contrary evidence:
    // keep the larger so a regression is never dropped.
    const stated = if (root.get("regression_count")) |value| try countValue(value) else listed;
    const count = @max(stated, listed);

    var worst = listed_worst;
    if (root.get("worst_regression_pct")) |value| {
        const stated_worst = numberValue(value) orelse return error.InvalidComparisonEvidence;
        worst = if (worst) |known| @max(known, stated_worst) else stated_worst;
    }
    if (count == 0) worst = worst orelse 0;

    // Regressions with no magnitude of their own fall back to the stated worst
    // case, and count as over the threshold when even that is unknown.
    const without_delta = count - listed_with_delta;
    const over_threshold = listed_over_threshold + if (without_delta == 0)
        @as(usize, 0)
    else if (listed_with_delta == 0 and worst != null)
        (if (worst.? > threshold_pct) without_delta else 0)
    else
        without_delta;

    return .{
        .regression_count = count,
        .worst_regression_pct = worst,
        .evaluated_count = if (root.get("evaluated_count") orelse root.get("compared_count")) |value| try countValue(value) else null,
        .over_threshold_count = over_threshold,
    };
}

/// Picks the object that carries the comparison fields, looking one level into
/// the `comparison` and `validation` wrappers the gate session uses.
fn comparisonObject(value: std.json.Value) ?std.json.ObjectMap {
    if (value != .object) return null;
    if (isComparisonObject(value.object)) return value.object;
    for ([_][]const u8{ "comparison", "validation" }) |name| {
        const nested = value.object.get(name) orelse continue;
        if (nested == .object and isComparisonObject(nested.object)) return nested.object;
    }
    return null;
}

fn isComparisonObject(obj: std.json.ObjectMap) bool {
    return obj.get("regression_count") != null or obj.get("regressions") != null;
}

/// Reads a non-negative whole number; anything else makes the evidence invalid.
fn countValue(value: std.json.Value) ComparisonEvidenceError!usize {
    const number = numberValue(value) orelse return error.InvalidComparisonEvidence;
    if (number < 0 or number != @floor(number) or number > 1e15) return error.InvalidComparisonEvidence;
    return @intFromFloat(number);
}

/// Reads a finite number from a JSON number or a numeric string such as "50".
fn numberValue(value: std.json.Value) ?f64 {
    const number: f64 = switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string, .string => |s| std.fmt.parseFloat(f64, std.mem.trim(u8, s, " \t\r\n")) catch return null,
        else => return null,
    };
    return if (std.math.isFinite(number)) number else null;
}
