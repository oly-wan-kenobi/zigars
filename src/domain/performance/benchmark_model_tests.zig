//! Tests for benchmark_model: parsing (text and JSON), comparison classification,
//! summary evaluation, and allocation-failure cleanup contracts.

const std = @import("std");

const benchmark_model = @import("benchmark_model.zig");

test "benchmark parser reads simple timing lines" {
    const allocator = std.testing.allocator;
    var set = try benchmark_model.parseText(allocator,
        \\parse small: 12.5 ns
        \\encode big 2 us
        \\
    );
    defer set.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 2), set.samples.items.len);
    try std.testing.expectEqualStrings("parse small", set.samples.items[0].name);
    try std.testing.expectEqual(@as(f64, 2000), set.samples.items[1].ns_per_iter);
}

test "benchmark parser covers nested JSON and timing unit edges" {
    const allocator = std.testing.allocator;
    var json_set = try benchmark_model.parseEvidence(allocator,
        \\{"results":{"baseline":[{"benchmark":"parse","time_ns":42.5},{"name":"emit","mean_ns":7}]}}
    , "json-fixture");
    defer json_set.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 2), json_set.samples.items.len);
    try std.testing.expectEqualStrings("parse", json_set.samples.items[0].name);
    try std.testing.expectEqual(@as(f64, 42.5), json_set.samples.items[0].ns_per_iter);
    try std.testing.expectEqual(@as(f64, 7), json_set.samples.items[1].ns_per_iter);

    var text_set = try benchmark_model.parseText(allocator,
        \\build 3 ms
        \\e2e 1 s
    );
    defer text_set.deinit(allocator);
    try std.testing.expectEqual(@as(f64, 3_000_000), text_set.samples.items[0].ns_per_iter);
    try std.testing.expectEqual(@as(f64, 1_000_000_000), text_set.samples.items[1].ns_per_iter);
}

test "benchmark comparison classifies regressions and improvements" {
    const allocator = std.testing.allocator;
    var current = try benchmark_model.parseEvidence(allocator,
        \\{"benchmarks":[{"name":"parse","ns_per_iter":112.0},{"name":"emit","ns_per_iter":80.0}]}
    , "fixture");
    defer current.deinit(allocator);
    var baseline = try benchmark_model.parseEvidence(allocator,
        \\{"benchmarks":[{"name":"parse","ns_per_iter":100.0},{"name":"emit","ns_per_iter":100.0}]}
    , "fixture");
    defer baseline.deinit(allocator);
    var comparison = try benchmark_model.compare(allocator, current, baseline, 5);
    defer comparison.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 2), comparison.compared_count);
    try std.testing.expectEqual(@as(usize, 1), comparison.regressions.items.len);
    try std.testing.expectEqual(@as(usize, 1), comparison.improvements.items.len);
    try std.testing.expect(!comparison.passed());
}

test "benchmark comparison skips unmatched and zero baselines" {
    const allocator = std.testing.allocator;
    var current = try benchmark_model.parseEvidence(allocator,
        \\[{"name":"parse","ns_per_iter":100},{"name":"missing","ns_per_iter":100}]
    , "fixture");
    defer current.deinit(allocator);
    var baseline = try benchmark_model.parseEvidence(allocator,
        \\[{"name":"parse","ns_per_iter":0}]
    , "fixture");
    defer baseline.deinit(allocator);
    var comparison = try benchmark_model.compare(allocator, current, baseline, 5);
    defer comparison.deinit(allocator);

    try std.testing.expect(comparison.passed());
    try std.testing.expectEqual(@as(usize, 1), comparison.compared_count);
    try std.testing.expect(benchmark_model.findSample(current, "absent") == null);
}

test "benchmark comparison summaries detect regressions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const summary = try benchmark_model.compareSummaryFromJson(arena.allocator(),
        \\{"regressions":[{"name":"parse","delta_pct":12.5}],"worst_regression_pct":12.5}
    );
    try std.testing.expectEqual(@as(usize, 1), summary.regression_count);
    try std.testing.expectEqual(@as(f64, 12.5), summary.worst_regression_pct);
    try std.testing.expect(!benchmark_model.budgetPassed(summary, 5));
}

test "benchmark summary accepts scalar counts and invalid roots" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const summary = try benchmark_model.compareSummaryFromJson(arena.allocator(),
        \\{"regression_count":-2,"worst_regression_pct":4}
    );
    try std.testing.expectEqual(@as(usize, 0), summary.regression_count);
    try std.testing.expectEqual(@as(f64, 4), summary.worst_regression_pct);
    try std.testing.expectError(error.InvalidBenchmarkEvidence, benchmark_model.compareSummaryFromJson(arena.allocator(), "[]"));
}

test "benchmark JSON wrapped in very deep result objects does not recurse" {
    // One native stack frame per wrapper level overflowed the stack at tens of
    // thousands of levels; the unwrapping is a loop now.
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "{\"baseline\":", "{\"results\":" }) |wrapper| {
        for ([_]usize{ 60_000, 200_000 }) |depth| {
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(allocator);
            for (0..depth) |_| try text.appendSlice(allocator, wrapper);
            try text.appendSlice(allocator, "{\"benchmarks\":[{\"name\":\"deep\",\"ns_per_iter\":42}]}");
            try text.appendNTimes(allocator, '}', depth);

            var set = try benchmark_model.parseEvidence(allocator, text.items, "fixture");
            defer set.deinit(allocator);
            try std.testing.expectEqual(@as(usize, 1), set.samples.items.len);
            try std.testing.expectEqualStrings("deep", set.samples.items[0].name);
            try std.testing.expectEqual(@as(f64, 42), set.samples.items[0].ns_per_iter);
        }
    }
}

test "timing lines take the number in front of a time unit, not other counts" {
    const allocator = std.testing.allocator;
    var set = try benchmark_model.parseText(allocator,
        // A count of something that is not a time unit is not a timing.
        "parse 12 samples\n" ++
            "alpha 9000 ns 100 samples\n" ++
            "beta 1,500 ns/iter (+/- 5)\n" ++
            // GREEK SMALL LETTER MU and MICRO SIGN both spell microseconds.
            "gamma: 2.5\u{03bc}s\n" ++
            "delta: 2.5\u{00b5}s per iteration\n" ++
            "test_16kb ... bench:   1,234,567 ns/iter (+/- 12,345)\n" ++
            "epsilon 3 seconds\n" ++
            "zeta 7 msec\n" ++
            "eta 4 nsamples\n" ++
            "theta 12 steps 8 ms\n" ++
            "9 lives\n");
    defer set.deinit(allocator);

    const expected = [_]struct { name: []const u8, ns: f64 }{
        .{ .name = "alpha", .ns = 9000 },
        .{ .name = "beta", .ns = 1500 },
        .{ .name = "gamma", .ns = 2500 },
        .{ .name = "delta", .ns = 2500 },
        .{ .name = "test_16kb ... bench", .ns = 1_234_567 },
        .{ .name = "epsilon", .ns = 3_000_000_000 },
        .{ .name = "zeta", .ns = 7_000_000 },
        .{ .name = "theta 12 steps", .ns = 8_000_000 },
    };
    try std.testing.expectEqual(expected.len, set.samples.items.len);
    for (expected, set.samples.items) |want, sample| {
        try std.testing.expectEqualStrings(want.name, sample.name);
        try std.testing.expectEqual(want.ns, sample.ns_per_iter);
    }
}

test "benchmark model allocation failure cleanup is bounded" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, parseTextWithAllocator, .{});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, parseJsonWithAllocator, .{});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, compareBenchmarksWithAllocator, .{});
}

/// Exercises text benchmark parsing under allocation-failure testing.
fn parseTextWithAllocator(allocator: std.mem.Allocator) !void {
    var set = try benchmark_model.parseText(allocator,
        \\parse small: 12.5 ns
        \\encode big 2 us
    );
    defer set.deinit(allocator);
}

/// Exercises JSON benchmark parsing under allocation-failure testing.
fn parseJsonWithAllocator(allocator: std.mem.Allocator) !void {
    var set = try benchmark_model.parseEvidence(allocator,
        \\{"benchmarks":[{"name":"parse","ns_per_iter":112.0},{"name":"emit","ns_per_iter":80.0}]}
    , "fixture");
    defer set.deinit(allocator);
}

/// Exercises benchmark comparison under allocation-failure testing.
fn compareBenchmarksWithAllocator(allocator: std.mem.Allocator) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var current = try benchmark_model.parseEvidence(allocator,
        \\[{"name":"parse","ns_per_iter":112},{"name":"emit","ns_per_iter":80}]
    , "fixture");
    defer current.deinit(allocator);
    var baseline = try benchmark_model.parseEvidence(allocator,
        \\[{"name":"parse","ns_per_iter":100},{"name":"emit","ns_per_iter":100}]
    , "fixture");
    defer baseline.deinit(allocator);
    var comparison = try benchmark_model.compare(allocator, current, baseline, 5);
    defer comparison.deinit(allocator);
}
