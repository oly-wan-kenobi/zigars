//! Pins the benchmark use case: compare buckets samples into regressions/improvements
//! against the threshold, budget fails when the worst regression exceeds its ceiling,
//! and the profiling plan picks backend-aware tool ids only when a regression exists.
const std = @import("std");

const benchmark = @import("benchmark.zig");

test "benchmark compare returns typed regression and improvement buckets" {
    var result = try benchmark.compare(std.testing.allocator, .{
        .current = .{ .bytes = "parse: 120 ns\nemit: 75 ns\n", .source_kind = "current" },
        .baseline = .{ .bytes = "parse: 100 ns\nemit: 100 ns\n", .source_kind = "baseline" },
        .threshold_pct = 5,
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), result.compared_count);
    try std.testing.expectEqual(@as(usize, 1), result.regressions.items.len);
    try std.testing.expectEqual(@as(usize, 1), result.improvements.items.len);
    try std.testing.expect(!result.passed());
}

test "performance budget classifies worst regression against supplied threshold" {
    const result = try benchmark.budget(std.testing.allocator, .{
        .comparison =
        \\{"regression_count":1,"worst_regression_pct":6.25}
        ,
        .max_regression_pct = 5,
    });

    try std.testing.expectEqual(@as(usize, 1), result.summary.regression_count);
    try std.testing.expect(!result.passed());
}

test "performance budget never passes on missing truncated or non-comparison evidence" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "", "   ", "{\"regression_count\": 3, \"regressions\": [{\"delta_pct\": 50}", "not json" }) |bytes| {
        try std.testing.expectError(error.InvalidComparisonEvidence, benchmark.budget(allocator, .{ .comparison = bytes }));
    }
    // Valid JSON that says nothing about a comparison: an empty object and raw benchmark results.
    for ([_][]const u8{ "{}", "[1,2,3]", "{\"foo\":1}", "[{\"name\":\"a\",\"ns_per_iter\":500}]" }) |bytes| {
        try std.testing.expectError(error.NotComparisonEvidence, benchmark.budget(allocator, .{ .comparison = bytes }));
    }
    // A verdict field with an unusable value is invalid rather than read as zero.
    for ([_][]const u8{ "{\"regression_count\":\"many\"}", "{\"regression_count\":-1}", "{\"regression_count\":1,\"worst_regression_pct\":\"fast\"}", "{\"regressions\":3}" }) |bytes| {
        try std.testing.expectError(error.InvalidComparisonEvidence, benchmark.budget(allocator, .{ .comparison = bytes }));
    }
}

test "performance budget fails reported regressions unless they provably fit the budget" {
    const allocator = std.testing.allocator;
    // The worst regression arrives as a numeric string: still 50%, still over a 5% budget.
    const string_worst = try benchmark.budget(allocator, .{ .comparison = "{\"regression_count\": 3, \"worst_regression_pct\": \"50\"}" });
    try std.testing.expectEqual(@as(usize, 3), string_worst.summary.regression_count);
    try std.testing.expectEqual(@as(f64, 50), string_worst.summary.worst_regression_pct.?);
    try std.testing.expectEqualStrings("over_budget", string_worst.status());
    try std.testing.expect(!string_worst.passed());

    // Regressions with no magnitude at all cannot be shown to fit.
    const no_magnitude = try benchmark.budget(allocator, .{ .comparison = "{\"regression_count\": 3}" });
    try std.testing.expect(no_magnitude.summary.worst_regression_pct == null);
    try std.testing.expect(!no_magnitude.passed());
    const zero_worst = try benchmark.budget(allocator, .{ .comparison = "{\"regression_count\": 3, \"worst_regression_pct\": 0}" });
    try std.testing.expect(!zero_worst.passed());

    // A stated count of zero does not hide listed regressions.
    const contrary = try benchmark.budget(allocator, .{ .comparison = "{\"regression_count\":0,\"regressions\":[{\"name\":\"parse\",\"delta_pct\":40}]}" });
    try std.testing.expectEqual(@as(usize, 1), contrary.summary.regression_count);
    try std.testing.expect(!contrary.passed());

    // The documented budget still applies: a 3% regression fits a 5% budget.
    const within = try benchmark.budget(allocator, .{ .comparison = "{\"regression_count\":1,\"worst_regression_pct\":3}", .max_regression_pct = 5 });
    try std.testing.expectEqualStrings("passed", within.status());
    const clean = try benchmark.budget(allocator, .{ .comparison = "{\"regression_count\":0,\"compared_count\":4}" });
    try std.testing.expect(clean.passed());

    // A comparison that measured nothing is not a pass, also inside a gate session.
    const nothing = try benchmark.budget(allocator, .{ .comparison = "{\"compared_count\":0,\"regression_count\":0}" });
    try std.testing.expectEqualStrings("no_comparable_benchmarks", nothing.status());
    try std.testing.expect(!nothing.passed());
    const gate = try benchmark.budget(allocator, .{ .comparison = "{\"kind\":\"bench_regression_gate\",\"validation\":{\"passed\":false,\"compared_count\":1,\"evaluated_count\":0,\"regression_count\":0}}" });
    try std.testing.expect(!gate.passed());
}

test "benchmark compare reports when nothing could be measured" {
    const allocator = std.testing.allocator;
    var disjoint = try benchmark.compareEvaluated(allocator, .{
        .current = .{ .bytes = "[{\"name\":\"parse_v2\",\"ns_per_iter\":500}]", .source_kind = "current" },
        .baseline = .{ .bytes = "[{\"name\":\"parse\",\"ns_per_iter\":100}]", .source_kind = "baseline" },
    });
    defer disjoint.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), disjoint.evaluated_count);
    try std.testing.expectEqualStrings("no_comparable_benchmarks", disjoint.status());
    try std.testing.expect(!disjoint.passed());

    // A zero baseline matches by name but has no measurable delta.
    var zero_baseline = try benchmark.compareEvaluated(allocator, .{
        .current = .{ .bytes = "[{\"name\":\"a\",\"ns_per_iter\":500}]", .source_kind = "current" },
        .baseline = .{ .bytes = "[{\"name\":\"a\",\"ns_per_iter\":0}]", .source_kind = "baseline" },
    });
    defer zero_baseline.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), zero_baseline.evaluated_count);
    try std.testing.expect(!zero_baseline.passed());

    var measured = try benchmark.compareEvaluated(allocator, .{
        .current = .{ .bytes = "parse: 101 ns\n", .source_kind = "current" },
        .baseline = .{ .bytes = "parse: 100 ns\n", .source_kind = "baseline" },
    });
    defer measured.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), measured.evaluated_count);
    try std.testing.expectEqualStrings("passed", measured.status());
    try std.testing.expect(measured.passed());
}

test "profile regression plan applies the threshold and rejects non-comparison evidence" {
    const allocator = std.testing.allocator;
    const comparison = "{\"regressions\":[{\"name\":\"parse\",\"delta_pct\":20.0}],\"regression_count\":1,\"worst_regression_pct\":20.0}";
    const default_threshold = try benchmark.planProfileRegression(allocator, .{ .comparison = comparison });
    try std.testing.expect(default_threshold.needsProfile());
    const zero_threshold = try benchmark.planProfileRegression(allocator, .{ .comparison = comparison, .threshold_pct = 0 });
    try std.testing.expectEqual(@as(usize, 1), zero_threshold.summary.over_threshold_count);
    const high_threshold = try benchmark.planProfileRegression(allocator, .{ .comparison = comparison, .threshold_pct = 1000 });
    try std.testing.expectEqual(@as(usize, 0), high_threshold.summary.over_threshold_count);
    try std.testing.expect(!high_threshold.needsProfile());

    // Summary-only evidence falls back to the stated worst case; unknown magnitudes count.
    const summary_only = try benchmark.planProfileRegression(allocator, .{ .comparison = "{\"regression_count\":2,\"worst_regression_pct\":4}", .threshold_pct = 5 });
    try std.testing.expect(!summary_only.needsProfile());
    const unknown = try benchmark.planProfileRegression(allocator, .{ .comparison = "{\"regression_count\":2}", .threshold_pct = 5 });
    try std.testing.expectEqual(@as(usize, 2), unknown.summary.over_threshold_count);

    try std.testing.expectError(error.NotComparisonEvidence, benchmark.planProfileRegression(allocator, .{ .comparison = "{\"foo\":1}" }));
    try std.testing.expectError(error.NotComparisonEvidence, benchmark.planProfileRegression(allocator, .{ .comparison = "[1,2,3]" }));
}

test "profile regression plan selects backend-aware recommendation set" {
    const tracy = try benchmark.planProfileRegression(std.testing.allocator, .{
        .comparison =
        \\{"regressions":[{"name":"parse","delta_pct":9.0}]}
        ,
        .backend = "tracy",
    });
    try std.testing.expect(tracy.needsProfile());
    try std.testing.expectEqualStrings("zig_tracy_plan", tracy.recommendedTools()[0]);

    const samply = try benchmark.planProfileRegression(std.testing.allocator, .{
        .comparison =
        \\{"regression_count":0,"worst_regression_pct":0}
        ,
        .backend = "samply",
    });
    try std.testing.expect(!samply.needsProfile());
    try std.testing.expectEqualStrings("zig_samply_record", samply.recommendedTools()[0]);
}
