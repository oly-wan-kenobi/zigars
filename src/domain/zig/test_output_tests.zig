//! Tests for test_output.zig against output captured from Zig 0.17.1 (paths
//! shortened): `zig test` and `zig build test` over the same six-test file,
//! a file whose passing tests are named after failure words, and a panic.
const std = @import("std");

const test_output = @import("test_output.zig");

/// `zig test src/mixed.zig`, exit code 1.
const mixed_terminal =
    \\1/6 mixed.test.passes...OK
    \\2/6 mixed.test.mismatch...expected 3, found 4
    \\FAIL (TestExpectedEqual)
    \\/opt/zig/lib/std/testing.zig:93:17: 0x124f094 in expectEqualInner__func_962 (std.zig)
    \\                return error.TestExpectedEqual;
    \\                ^
    \\/work/src/mixed.zig:4:19: 0x124f14b in test.mismatch (mixed.zig)
    \\test "mismatch" { try std.testing.expectEqual(@as(u32, 3), @as(u32, 4)); }
    \\                  ^
    \\3/6 mixed.test.returns error...FAIL (Boom)
    \\/work/src/mixed.zig:2:19: 0x124efcc in boom (mixed.zig)
    \\fn boom() !void { return error.Boom; }
    \\                  ^
    \\4/6 mixed.test.skipped...SKIP
    \\5/6 mixed.test.leaks...OK
    \\[SafeAllocator] (err): leaked [addr: 7ff54d2a8010, len: 16 (0x10) align: 1] allocated at:
    \\/work/src/mixed.zig:8:46: 0x124ef16 in test.leaks (mixed.zig)
    \\    const p = try std.testing.allocator.alloc(u8, 16);
    \\                                             ^
    \\
    \\6/6 mixed.test.also passes...OK
    \\3 passed; 1 skipped; 2 failed.
    \\1 errors were logged.
    \\1 tests leaked memory.
    \\error: the following test command failed with exit code 1:
    \\.zig-cache/o/be0a3f9ffb38962b8abbf95132bacae0/test --seed=0x3992452a
    \\
;

/// `zig test src/passnames.zig`, exit code 0.
const passnames_terminal =
    \\1/4 passnames.test.handles failed login...OK
    \\2/4 passnames.test.FAIL token is parsed...OK
    \\3/4 passnames.test.panic handler thread is registered...OK
    \\4/4 passnames.test.expected output matches actual...OK
    \\All 4 tests passed.
    \\
;

/// `zig test src/panic.zig`, killed by SIGABRT.
const panic_terminal =
    \\1/3 panic.test.before...OK
    \\2/3 panic.test.oob panic...thread 1910 panic: index out of bounds: index 7, len 3
    \\/work/src/panic.zig:7:8: 0x124ef3c in test.oob panic (panic.zig)
    \\    arr[i] = 1;
    \\       ^
    \\error: the following test command terminated with signal ABRT:
    \\.zig-cache/o/80158f6158d3b264a20ff0274405f616/test --seed=0xc6298119
    \\
;

/// `zig build test` over mixed.zig, exit code 1.
const mixed_build =
    \\test
    \\+- run test 3 pass, 1 skip, 2 fail (6 total); 1 leaks
    \\error: 'mixed.test.mismatch' failed:
    \\       expected 3, found 4
    \\       /opt/zig/lib/std/testing.zig:93:17: 0x124f094 in expectEqualInner__func_962 (std.zig)
    \\                       return error.TestExpectedEqual;
    \\                       ^
    \\error: 'mixed.test.returns error' failed:
    \\       /work/src/mixed.zig:2:19: 0x124efcc in boom (mixed.zig)
    \\       fn boom() !void { return error.Boom; }
    \\                         ^
    \\error: 'mixed.test.leaks' leaked 1 allocations:
    \\       [SafeAllocator] (err): leaked [addr: 7f1e6eea8010, len: 16 (0x10) align: 1] allocated at:
    \\       /work/src/mixed.zig:8:46: 0x124ef16 in test.leaks (mixed.zig)
    \\failed command: ./.zig-cache/o/be0a3f9ffb38962b8abbf95132bacae0/test --cache-dir=./.zig-cache --seed=0x34f376c2 --listen=-
    \\
    \\Build Summary: 1/3 steps succeeded (1 failed); 3/6 tests passed (1 skipped, 2 failed)
    \\test transitive failure
    \\+- run test 3 pass, 1 skip, 2 fail (6 total); 1 leaks
    \\
;

/// `zig build test` over panic.zig, exit code 1.
const panic_build =
    \\test
    \\+- run test 2 pass, 1 crash (3 total)
    \\error: 'panic.test.oob panic' terminated with signal ABRT with stderr:
    \\       thread 1970 panic: index out of bounds: index 7, len 3
    \\       /work/src/panic.zig:7:8: 0x124ef3c in test.oob panic (panic.zig)
    \\failed command: ./.zig-cache/o/80158f6158d3b264a20ff0274405f616/test --cache-dir=./.zig-cache --seed=0x91bac36b --listen=-
    \\
    \\Build Summary: 1/3 steps succeeded (1 failed); 2/3 tests passed (1 crashed)
    \\test transitive failure
    \\+- run test 2 pass, 1 crash (3 total)
    \\
;

test "terminal runner totals come from the summary line and report the leak" {
    const report = test_output.scan(&.{mixed_terminal});
    try std.testing.expectEqual(test_output.CountSource.runner_summary, report.source);
    try std.testing.expectEqual(@as(usize, 3), report.counts.passed);
    try std.testing.expectEqual(@as(usize, 1), report.counts.skipped);
    try std.testing.expectEqual(@as(usize, 2), report.counts.failed);
    try std.testing.expectEqual(@as(usize, 6), report.counts.total.?);
    try std.testing.expectEqual(@as(usize, 1), report.leaked);
    try std.testing.expectEqual(@as(usize, 1), report.logged_errors);
    try std.testing.expectEqual(@as(usize, 0), report.unfinished);
    try std.testing.expect(report.hasFailure());
}

test "passing tests named after failure words are not failures" {
    const report = test_output.scan(&.{passnames_terminal});
    try std.testing.expectEqual(test_output.CountSource.runner_summary, report.source);
    try std.testing.expectEqual(@as(usize, 4), report.counts.passed);
    try std.testing.expectEqual(@as(usize, 0), report.counts.notPassed());
    try std.testing.expectEqual(@as(usize, 0), report.leaked);
    try std.testing.expect(!report.hasFailure());

    var scanner: test_output.Scanner = .{};
    var lines = std.mem.splitScalar(u8, passnames_terminal, '\n');
    while (lines.next()) |line| {
        const info = scanner.feed(line);
        try std.testing.expect(info.panic == null);
        try std.testing.expect(!info.expectation);
        if (info.outcome) |outcome| try std.testing.expectEqual(test_output.Status.pass, outcome.status);
        const kind = test_output.classifyLine(line);
        try std.testing.expect(kind == .test_pass or kind == .test_summary or kind == .output);
    }
}

test "a failure whose output precedes its status is attributed to its test" {
    var scanner: test_output.Scanner = .{};
    var names: [4][]const u8 = undefined;
    var errors: [4]?[]const u8 = undefined;
    var failed: usize = 0;
    var expectations: usize = 0;
    var lines = std.mem.splitScalar(u8, mixed_terminal, '\n');
    while (lines.next()) |line| {
        const info = scanner.feed(line);
        if (info.expectation) expectations += 1;
        const outcome = info.outcome orelse continue;
        if (outcome.status != .fail) continue;
        names[failed] = outcome.name.?;
        errors[failed] = outcome.error_name;
        failed += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), failed);
    try std.testing.expectEqualStrings("mixed.test.mismatch", names[0]);
    try std.testing.expectEqualStrings("TestExpectedEqual", errors[0].?);
    try std.testing.expectEqualStrings("mixed.test.returns error", names[1]);
    try std.testing.expectEqualStrings("Boom", errors[1].?);
    try std.testing.expectEqual(@as(usize, 1), expectations);
}

test "a panic ends the running test as a crash and leaves no summary" {
    var scanner: test_output.Scanner = .{};
    var crashed: ?[]const u8 = null;
    var message: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, panic_terminal, '\n');
    while (lines.next()) |line| {
        const info = scanner.feed(line);
        if (info.panic) |text| message = text;
        if (info.outcome) |outcome| {
            if (outcome.status == .crash) crashed = outcome.name;
        }
    }
    scanner.endStream();
    const report = scanner.report();
    try std.testing.expectEqualStrings("panic.test.oob panic", crashed.?);
    try std.testing.expectEqualStrings("index out of bounds: index 7, len 3", message.?);
    try std.testing.expectEqual(test_output.CountSource.result_lines, report.source);
    try std.testing.expectEqual(@as(usize, 1), report.counts.passed);
    try std.testing.expectEqual(@as(usize, 1), report.counts.crashed);
    try std.testing.expect(report.hasFailure());
}

test "build runner totals come from Build Summary and its lines are not failures" {
    const report = test_output.scan(&.{mixed_build});
    try std.testing.expectEqual(test_output.CountSource.build_summary, report.source);
    try std.testing.expectEqual(@as(usize, 3), report.counts.passed);
    try std.testing.expectEqual(@as(usize, 1), report.counts.skipped);
    try std.testing.expectEqual(@as(usize, 2), report.counts.failed);
    try std.testing.expectEqual(@as(usize, 6), report.counts.total.?);
    try std.testing.expectEqual(@as(usize, 1), report.leaked);

    var failures: usize = 0;
    var leaks: usize = 0;
    var lines = std.mem.splitScalar(u8, mixed_build, '\n');
    while (lines.next()) |line| {
        switch (test_output.classifyLine(line)) {
            .test_failure => failures += 1,
            .test_leak => leaks += 1,
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 2), failures);
    try std.testing.expectEqual(@as(usize, 1), leaks);
    try std.testing.expectEqual(test_output.LineKind.output, test_output.classifyLine("failed command: ./.zig-cache/o/be0a/test --listen=-"));
    try std.testing.expectEqual(test_output.LineKind.build_summary, test_output.classifyLine("Build Summary: 1/3 steps succeeded (1 failed); 3/6 tests passed (1 skipped, 2 failed)"));
    try std.testing.expectEqual(test_output.LineKind.output, test_output.classifyLine("test transitive failure"));
    try std.testing.expectEqual(test_output.LineKind.build_step, test_output.classifyLine("+- run test 3 pass, 1 skip, 2 fail (6 total); 1 leaks"));

    const crash = test_output.scan(&.{panic_build});
    try std.testing.expectEqual(@as(usize, 2), crash.counts.passed);
    try std.testing.expectEqual(@as(usize, 1), crash.counts.crashed);
    try std.testing.expectEqual(@as(usize, 1), crash.counts.notPassed());
}

test "result lines keep names that contain the separator or a quote" {
    const dotted = test_output.parseResultLine("4/8 names.test.trailing...OK...FAIL (TestUnexpectedResult)").?;
    try std.testing.expectEqualStrings("names.test.trailing...OK", dotted.name);
    try std.testing.expectEqual(test_output.Status.fail, dotted.status.?);
    try std.testing.expectEqualStrings("TestUnexpectedResult", dotted.error_name.?);

    const open = test_output.parseResultLine("2/6 mixed.test.mismatch...expected 3, found 4").?;
    try std.testing.expect(open.status == null);
    try std.testing.expectEqualStrings("mixed.test.mismatch", open.name);
    try std.testing.expectEqualStrings("expected 3, found 4", open.trailing);

    // Older captures and fixtures put text after the status.
    const timed = test_output.parseResultLine("1/1 test.foo...FAIL (TestExpectedEqual) 12ms").?;
    try std.testing.expectEqual(test_output.Status.fail, timed.status.?);
    try std.testing.expectEqualStrings("TestExpectedEqual", timed.error_name.?);

    const quoted = test_output.parseBuildTestReport("error: 'names.test.has \"quotes\" & <xml> 'single'' failed:").?;
    try std.testing.expectEqualStrings("names.test.has \"quotes\" & <xml> 'single'", quoted.name);
    try std.testing.expectEqual(test_output.BuildTestReport.Kind.failed, quoted.kind);
    const leaked = test_output.parseBuildTestReport("error: 'mixed.test.leaks' leaked 3 allocations:").?;
    try std.testing.expectEqual(@as(usize, 3), leaked.count.?);

    try std.testing.expect(test_output.parseResultLine("1/2 cups of flour") == null);
    try std.testing.expect(test_output.parseResultLine("3/2 a.test.b...OK") == null);
    try std.testing.expect(test_output.parseResultLine("0/2 a.test.b...OK") == null);
    try std.testing.expect(test_output.parseResultLine("FAIL test.case") == null);
    try std.testing.expect(test_output.parseBuildTestReport("error: unable to load 'missing.zig'") == null);
    try std.testing.expect(test_output.parseBuildTestReport("error: the following command failed with 1 compilation errors:") == null);
}

test "status, summary, panic, and expectation lines are matched whole" {
    try std.testing.expect(test_output.parseBareStatus("FAIL (Boom)").?.status == .fail);
    try std.testing.expect(test_output.parseBareStatus("FAIL test.case") == null);
    try std.testing.expect(test_output.parseBareStatus("FAIL") == null);
    try std.testing.expect(test_output.parseRunnerSummary("All 4 tests passed.").?.passed == 4);
    try std.testing.expect(test_output.parseRunnerSummary("All tests passed.") == null);
    try std.testing.expectEqual(@as(usize, 2), test_output.parseRunnerSummary("3 passed; 1 skipped; 2 failed.").?.failed);
    try std.testing.expect(test_output.parseRunnerSummary("3 passed; 1 skipped; 2 failed, sadly.") == null);
    try std.testing.expectEqual(@as(usize, 2), test_output.parseLeakSummary("2 tests leaked memory.").?);
    try std.testing.expect(test_output.parseLeakSummary("tests leaked memory.") == null);
    try std.testing.expect(test_output.parseBuildSummary("Build Summary: 3/3 steps succeeded").?.tests == null);
    const timed_out = test_output.parseBuildSummary("Build Summary: 2/4 steps succeeded (1 skipped, 1 failed); 5/9 tests passed (1 skipped, 1 failed, 1 crashed, 1 timed out)").?;
    try std.testing.expectEqual(@as(usize, 1), timed_out.tests.?.timed_out);
    try std.testing.expectEqual(@as(usize, 3), timed_out.tests.?.notPassed());

    try std.testing.expectEqualStrings("reached unreachable code", test_output.parsePanic("thread 12 panic: reached unreachable code").?);
    try std.testing.expect(test_output.parsePanic("       thread 1970 panic: index out of bounds") != null);
    try std.testing.expect(test_output.parsePanic("3/4 passnames.test.panic handler thread is registered...OK") == null);
    try std.testing.expect(test_output.parsePanic("thread pool started") == null);

    try std.testing.expect(test_output.isExpectationLine("       expected 3, found 4"));
    try std.testing.expect(test_output.isExpectationLine("====== expected this output: ========="));
    try std.testing.expect(!test_output.isExpectationLine("4/4 passnames.test.expected output matches actual...OK"));
    try std.testing.expect(!test_output.isExpectationLine("    const expected = 4;"));

    // A bare OK or SKIP is a status only for a test that is waiting for one.
    var scanner: test_output.Scanner = .{};
    try std.testing.expect(scanner.feed("OK").outcome == null);
    _ = scanner.feed("1/1 a.test.prints...hello");
    try std.testing.expectEqual(test_output.Status.pass, scanner.feed("OK").outcome.?.status);
    try std.testing.expectEqual(@as(usize, 1), scanner.report().counts.passed);
}

test "output without test grammar has no counts and no source" {
    const report = test_output.scan(&.{ "FAIL test.format\nPASS test.other\nthe upload failed\n", "handles failed login\n" });
    try std.testing.expectEqual(test_output.CountSource.none, report.source);
    try std.testing.expectEqual(@as(usize, 0), report.counts.notPassed());
    try std.testing.expect(!report.hasFailure());
    try std.testing.expectEqual(test_output.LineKind.output, test_output.classifyLine("FAIL test.format"));
    try std.testing.expectEqual(test_output.LineKind.output, test_output.classifyLine("the upload failed"));
    try std.testing.expectEqual(test_output.LineKind.compiler_error, test_output.classifyLine("src/main.zig:1:1: error: bad"));
    try std.testing.expectEqual(test_output.LineKind.compiler_warning, test_output.classifyLine("warning: slow"));
    try std.testing.expectEqual(test_output.LineKind.output, test_output.classifyLine("    const x: u8 = \"status: error: bad\";"));
    try std.testing.expectEqual(test_output.LineKind.build_step, test_output.classifyLine("Step 1/1 check"));
}

test "counts from untrusted output saturate instead of overflowing" {
    const max = std.math.maxInt(usize);
    // The terminal runner's summary: the total is a sum of three counts.
    const summary = test_output.parseRunnerSummary("18446744073709551615 passed; 1 skipped; 1 failed.").?;
    try std.testing.expectEqual(@as(usize, max), summary.passed);
    try std.testing.expectEqual(@as(usize, max), summary.total.?);

    // Two summaries (two streams) add up, and so do the leak, logged-error,
    // and per-test report counts.
    const text =
        \\18446744073709551615 passed; 18446744073709551615 skipped; 18446744073709551615 failed.
        \\18446744073709551615 tests leaked memory.
        \\18446744073709551615 errors were logged.
        \\error: 'a.test.x' logged 18446744073709551615 errors:
        \\error: 'a.test.y' logged 18446744073709551615 errors:
        \\
    ;
    const report = test_output.scan(&.{ text, text });
    try std.testing.expectEqual(test_output.CountSource.runner_summary, report.source);
    try std.testing.expectEqual(@as(usize, max), report.counts.passed);
    try std.testing.expectEqual(@as(usize, max), report.counts.failed);
    try std.testing.expectEqual(@as(usize, max), report.counts.total.?);
    try std.testing.expectEqual(@as(usize, max), report.counts.notPassed());
    try std.testing.expectEqual(@as(usize, max), report.leaked);
    try std.testing.expectEqual(@as(usize, max), report.logged_errors);
    try std.testing.expect(report.hasFailure());

    // The build runner's summary states each count; notPassed sums them.
    const build = test_output.scan(&.{
        "Build Summary: 1/3 steps succeeded (1 failed); 9223372036854775808/18446744073709551615 tests passed (18446744073709551615 failed, 18446744073709551615 crashed, 18446744073709551615 timed out)\n" ++
            "Build Summary: 1/3 steps succeeded (1 failed); 18446744073709551615/18446744073709551615 tests passed\n",
    });
    try std.testing.expectEqual(test_output.CountSource.build_summary, build.source);
    try std.testing.expectEqual(@as(usize, max), build.counts.passed);
    try std.testing.expectEqual(@as(usize, max), build.counts.total.?);
    try std.testing.expectEqual(@as(usize, max), build.counts.notPassed());

    // classifyLine parses the same lines on their own.
    try std.testing.expectEqual(test_output.LineKind.test_summary, test_output.classifyLine("18446744073709551615 passed; 1 skipped; 0 failed."));
}
