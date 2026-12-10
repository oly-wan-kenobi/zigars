//! Zig test output grammar: what the terminal test runner (`zig test`) and the
//! build runner (`zig build test`) print, as of Zig 0.16/0.17.
//!
//! Terminal runner (`lib/compiler/test_runner.zig`, `mainTerminal`), stderr:
//!
//!     1/6 mixed.test.passes...OK
//!     2/6 mixed.test.mismatch...expected 3, found 4
//!     FAIL (TestExpectedEqual)
//!     3/6 mixed.test.returns error...FAIL (Boom)
//!     4/6 mixed.test.skipped...SKIP
//!     3 passed; 1 skipped; 2 failed.        (or: All 6 tests passed.)
//!     1 errors were logged.
//!     1 tests leaked memory.
//!
//! The status follows the `...` unless the test wrote to stderr first; then it
//! is on a later line of its own. A test that panics never gets a status.
//!
//! Build runner (`lib/compiler/Maker.zig`, `Maker/Step/Run.zig`), stderr:
//!
//!     error: 'mixed.test.mismatch' failed:
//!     error: 'mixed.test.leaks' leaked 1 allocations:
//!     error: 'panic.test.oob panic' terminated with signal ABRT with stderr:
//!     Build Summary: 1/3 steps succeeded (1 failed); 3/6 tests passed (1 skipped, 2 failed)
//!
//! Everything here matches those shapes from the start of a line. A test may be
//! named "FAIL token is parsed" and a build may print `failed command:`; a
//! substring match counts both as failures, the grammar counts neither.
//! All functions borrow from the input line and allocate nothing.
const std = @import("std");

const compiler_output = @import("compiler_output.zig");

/// How one test ended.
pub const Status = enum {
    pass,
    skip,
    fail,
    /// The test process died (panic, signal, non-zero exit) while this test ran.
    crash,
    timeout,
};

/// `3/6 mixed.test.returns error...FAIL (Boom)`.
pub const ResultLine = struct {
    index: usize,
    total: usize,
    name: []const u8,
    /// Null when the status is not on this line.
    status: ?Status = null,
    /// The error name in `FAIL (Name)`.
    error_name: ?[]const u8 = null,
    /// What follows the `...` when it is not a status: the test's own output.
    trailing: []const u8 = "",
};

/// Parses a terminal-runner result line. Returns null unless the line starts
/// with `<index>/<total> ` and has the `...` separator.
pub fn parseResultLine(line: []const u8) ?ResultLine {
    var pos: usize = 0;
    const index = takeUnsigned(line, &pos) orelse return null;
    if (pos >= line.len or line[pos] != '/') return null;
    pos += 1;
    const total = takeUnsigned(line, &pos) orelse return null;
    if (pos >= line.len or line[pos] != ' ') return null;
    pos += 1;
    if (index == 0 or index > total) return null;
    const rest = line[pos..];

    // A test name may contain `...` itself (`trailing...OK...FAIL (X)`), so the
    // status is whatever follows the last `...` that is followed by one.
    // Only the last few separators are tried, so a line of dots stays cheap.
    var search_end = rest.len;
    var attempts: usize = 0;
    while (attempts < 16) : (attempts += 1) {
        const sep = std.mem.lastIndexOf(u8, rest[0..search_end], "...") orelse break;
        if (parseStatusText(rest[sep + 3 ..])) |parsed| {
            if (sep == 0) return null;
            return .{ .index = index, .total = total, .name = rest[0..sep], .status = parsed.status, .error_name = parsed.error_name };
        }
        if (sep == 0) break;
        search_end = sep + 2;
    }
    const first = std.mem.indexOf(u8, rest, "...") orelse return null;
    if (first == 0) return null;
    return .{ .index = index, .total = total, .name = rest[0..first], .trailing = rest[first + 3 ..] };
}

/// A status with its optional error name.
pub const StatusText = struct {
    status: Status,
    error_name: ?[]const u8 = null,
};

/// Parses `OK`, `SKIP`, `FAIL`, or `FAIL (Name)`, optionally followed by a
/// space and more text.
pub fn parseStatusText(text: []const u8) ?StatusText {
    if (wordPrefix(text, "OK")) return .{ .status = .pass };
    if (wordPrefix(text, "SKIP")) return .{ .status = .skip };
    if (!wordPrefix(text, "FAIL")) return null;
    const after = text["FAIL".len..];
    if (std.mem.startsWith(u8, after, " (")) {
        if (std.mem.indexOfScalarPos(u8, after, 2, ')')) |close| {
            const name = after[2..close];
            if (isErrorName(name)) return .{ .status = .fail, .error_name = name };
        }
    }
    return .{ .status = .fail };
}

/// Parses a status that stands on a line of its own: `OK`, `SKIP`, or
/// `FAIL (Name)`. The terminal runner prints these when a test wrote to stderr
/// before finishing. `OK` and `SKIP` mean something only after an open result
/// line; `FAIL (Name)` is unambiguous.
pub fn parseBareStatus(line: []const u8) ?StatusText {
    if (std.mem.eql(u8, line, "OK")) return .{ .status = .pass };
    if (std.mem.eql(u8, line, "SKIP")) return .{ .status = .skip };
    if (!std.mem.startsWith(u8, line, "FAIL (") or line[line.len - 1] != ')') return null;
    const name = line["FAIL (".len .. line.len - 1];
    if (!isErrorName(name)) return null;
    return .{ .status = .fail, .error_name = name };
}

/// Test totals as a runner states them.
pub const Counts = struct {
    passed: usize = 0,
    skipped: usize = 0,
    failed: usize = 0,
    crashed: usize = 0,
    timed_out: usize = 0,
    /// Null when the runner did not state a total.
    total: ?usize = null,

    /// Tests that did not pass and were not skipped.
    pub fn notPassed(self: Counts) usize {
        return self.failed + self.crashed + self.timed_out;
    }

    fn add(self: *Counts, other: Counts) void {
        self.passed += other.passed;
        self.skipped += other.skipped;
        self.failed += other.failed;
        self.crashed += other.crashed;
        self.timed_out += other.timed_out;
        if (other.total) |n| self.total = (self.total orelse 0) + n;
    }
};

/// Parses the terminal runner's closing line: `All 4 tests passed.` or
/// `3 passed; 1 skipped; 2 failed.`.
pub fn parseRunnerSummary(line: []const u8) ?Counts {
    if (std.mem.startsWith(u8, line, "All ")) {
        var pos: usize = "All ".len;
        const count = takeUnsigned(line, &pos) orelse return null;
        if (!std.mem.eql(u8, line[pos..], " tests passed.")) return null;
        return .{ .passed = count, .total = count };
    }
    var pos: usize = 0;
    const passed = takeUnsigned(line, &pos) orelse return null;
    if (!takeLiteral(line, &pos, " passed; ")) return null;
    const skipped = takeUnsigned(line, &pos) orelse return null;
    if (!takeLiteral(line, &pos, " skipped; ")) return null;
    const failed = takeUnsigned(line, &pos) orelse return null;
    if (!std.mem.eql(u8, line[pos..], " failed.")) return null;
    return .{ .passed = passed, .skipped = skipped, .failed = failed, .total = passed + skipped + failed };
}

/// Parses `<N> tests leaked memory.`.
pub fn parseLeakSummary(line: []const u8) ?usize {
    return parseCountLine(line, " tests leaked memory.");
}

/// Parses `<N> errors were logged.`.
pub fn parseLoggedErrorSummary(line: []const u8) ?usize {
    return parseCountLine(line, " errors were logged.");
}

/// What the build runner reports about one test.
pub const BuildTestReport = struct {
    pub const Kind = enum { failed, crashed, timed_out, leaked, logged_errors };

    name: []const u8,
    kind: Kind,
    /// Allocations leaked or errors logged, for those kinds.
    count: ?usize = null,
};

/// Parses the build runner's per-test line: `error: '<name>' failed:`,
/// `... failed without output`, `... errored`, `... leaked <N> allocations:`,
/// `... logged <N> errors:`, `... terminated with signal ABRT ...`,
/// `... exited with ...`, `... timed out after ...`. The name may contain `'`.
pub fn parseBuildTestReport(line: []const u8) ?BuildTestReport {
    const prefix = "error: '";
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    const body = line[prefix.len..];
    const Verb = struct { text: []const u8, kind: BuildTestReport.Kind };
    const verbs = [_]Verb{
        .{ .text = "' failed:", .kind = .failed },
        .{ .text = "' failed without output", .kind = .failed },
        .{ .text = "' errored", .kind = .failed },
        .{ .text = "' leaked ", .kind = .leaked },
        .{ .text = "' logged ", .kind = .logged_errors },
        .{ .text = "' terminated with ", .kind = .crashed },
        .{ .text = "' exited with ", .kind = .crashed },
        .{ .text = "' stopped with ", .kind = .crashed },
        .{ .text = "' timed out", .kind = .timed_out },
    };
    var best: ?usize = null;
    var best_verb: Verb = undefined;
    for (verbs) |verb| {
        const at = std.mem.lastIndexOf(u8, body, verb.text) orelse continue;
        if (best == null or at > best.?) {
            best = at;
            best_verb = verb;
        }
    }
    const at = best orelse return null;
    if (at == 0) return null;
    var report: BuildTestReport = .{ .name = body[0..at], .kind = best_verb.kind };
    if (best_verb.kind == .leaked or best_verb.kind == .logged_errors) {
        var pos = at + best_verb.text.len;
        report.count = takeUnsigned(body, &pos) orelse return null;
    }
    return report;
}

/// `Build Summary: 1/3 steps succeeded (1 failed); 3/6 tests passed (1 skipped, 2 failed)`.
pub const BuildSummary = struct {
    steps_succeeded: usize,
    steps_total: usize,
    /// Null when the build ran no tests.
    tests: ?Counts = null,
};

/// Parses the build runner's `Build Summary:` line.
pub fn parseBuildSummary(line: []const u8) ?BuildSummary {
    const prefix = "Build Summary: ";
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    var pos: usize = prefix.len;
    const succeeded = takeUnsigned(line, &pos) orelse return null;
    if (!takeLiteral(line, &pos, "/")) return null;
    const steps_total = takeUnsigned(line, &pos) orelse return null;
    if (!takeLiteral(line, &pos, " steps succeeded")) return null;
    var summary: BuildSummary = .{ .steps_succeeded = succeeded, .steps_total = steps_total };

    const tests_at = std.mem.indexOfPos(u8, line, pos, "; ") orelse return summary;
    pos = tests_at + 2;
    const passed = takeUnsigned(line, &pos) orelse return summary;
    if (!takeLiteral(line, &pos, "/")) return summary;
    const tests_total = takeUnsigned(line, &pos) orelse return summary;
    if (!takeLiteral(line, &pos, " tests passed")) return summary;
    var counts: Counts = .{ .passed = passed, .total = tests_total };
    if (takeLiteral(line, &pos, " (")) {
        while (true) {
            const count = takeUnsigned(line, &pos) orelse break;
            if (takeLiteral(line, &pos, " skipped")) {
                counts.skipped = count;
            } else if (takeLiteral(line, &pos, " failed")) {
                counts.failed = count;
            } else if (takeLiteral(line, &pos, " crashed")) {
                counts.crashed = count;
            } else if (takeLiteral(line, &pos, " timed out")) {
                counts.timed_out = count;
            } else break;
            if (!takeLiteral(line, &pos, ", ")) break;
        }
    }
    summary.tests = counts;
    return summary;
}

/// Returns the message of a panic line: `thread 1910 panic: <message>`, with
/// any indentation (the build runner indents a test's stderr). Returns null
/// for anything else, including a test named "panic handler".
pub fn parsePanic(line: []const u8) ?[]const u8 {
    const text = std.mem.trimStart(u8, line, " \t");
    if (std.mem.startsWith(u8, text, "panic: ")) return text["panic: ".len..];
    if (!std.mem.startsWith(u8, text, "thread ")) return null;
    var pos: usize = "thread ".len;
    _ = takeUnsigned(text, &pos) orelse return null;
    if (!takeLiteral(text, &pos, " panic: ")) return null;
    return text[pos..];
}

/// True for the lines `std.testing` prints to show an expectation and what it
/// got: `expected 3, found 4`, and the banners around mismatched strings.
pub fn isExpectationLine(line: []const u8) bool {
    const text = std.mem.trim(u8, line, " \t=");
    if (std.mem.startsWith(u8, text, "expected ") and std.mem.indexOf(u8, text, ", found ") != null) return true;
    if (std.mem.startsWith(u8, text, "expected this output:")) return true;
    if (std.mem.startsWith(u8, text, "instead found this:")) return true;
    return false;
}

/// A test that finished, as far as one line says.
pub const Outcome = struct {
    /// Null for a bare `FAIL (Name)` with no result line before it.
    name: ?[]const u8,
    status: Status,
    error_name: ?[]const u8 = null,
};

/// A test that leaked, as the build runner reports it.
pub const Leak = struct {
    name: []const u8,
    allocations: usize,
};

/// What one line contributes. Several fields can be set at once: a result
/// line whose test wrote `expected 3, found 4` before its status is both a
/// started test and an expectation line.
pub const LineInfo = struct {
    outcome: ?Outcome = null,
    leak: ?Leak = null,
    /// The message of a panic line.
    panic: ?[]const u8 = null,
    expectation: bool = false,
    /// True when the line is part of the test grammar at all.
    grammar: bool = false,
};

/// Where a `Report`'s counts come from, most trustworthy first.
pub const CountSource = enum {
    /// The build runner's `Build Summary:` line.
    build_summary,
    /// The terminal runner's closing line.
    runner_summary,
    /// Individual result lines only; the run ended without a summary.
    result_lines,
    /// No test grammar in the output.
    none,
};

/// Totals for a whole captured output.
pub const Report = struct {
    counts: Counts = .{},
    source: CountSource = .none,
    /// Tests that leaked memory.
    leaked: usize = 0,
    /// Errors logged by tests (`std.log.err`), which fail the run.
    logged_errors: usize = 0,
    /// Result lines whose test never got a status (the run was cut short).
    unfinished: usize = 0,

    /// True when the output states that something went wrong with the tests.
    pub fn hasFailure(self: Report) bool {
        return self.counts.notPassed() > 0 or self.leaked > 0 or self.logged_errors > 0;
    }
};

/// Folds the lines of one or more streams into a `Report`. Feed every line in
/// order; call `endStream` between streams so a test left open on one does
/// not take a status from the other.
pub const Scanner = struct {
    open: ?[]const u8 = null,
    observed: Counts = .{},
    result_lines: usize = 0,
    unfinished: usize = 0,
    runner_summary: ?Counts = null,
    build_summary: ?Counts = null,
    runner_leaks: usize = 0,
    reported_leaks: usize = 0,
    runner_logged: usize = 0,
    reported_logged: usize = 0,

    /// Classifies one line (without its line ending) and updates the totals.
    pub fn feed(self: *Scanner, line: []const u8) LineInfo {
        var info: LineInfo = .{};

        if (parseResultLine(line)) |result| {
            info.grammar = true;
            self.closeOpen();
            self.result_lines += 1;
            if (result.status) |status| {
                info.outcome = .{ .name = result.name, .status = status, .error_name = result.error_name };
                self.tally(status);
                return info;
            }
            if (parsePanic(result.trailing)) |message| {
                info.panic = message;
                info.outcome = .{ .name = result.name, .status = .crash };
                self.tally(.crash);
                return info;
            }
            info.expectation = isExpectationLine(result.trailing);
            self.open = result.name;
            return info;
        }

        if (parseBareStatus(line)) |bare| {
            // `OK` and `SKIP` alone mean nothing without a test waiting for them.
            if (self.open != null or bare.status == .fail) {
                info.grammar = true;
                info.outcome = .{ .name = self.open, .status = bare.status, .error_name = bare.error_name };
                self.tally(bare.status);
                self.open = null;
                return info;
            }
        }

        if (parseBuildTestReport(line)) |test_report| {
            info.grammar = true;
            switch (test_report.kind) {
                .failed => info.outcome = .{ .name = test_report.name, .status = .fail },
                .crashed => info.outcome = .{ .name = test_report.name, .status = .crash },
                .timed_out => info.outcome = .{ .name = test_report.name, .status = .timeout },
                .leaked => {
                    info.leak = .{ .name = test_report.name, .allocations = test_report.count orelse 0 };
                    self.reported_leaks += 1;
                },
                .logged_errors => self.reported_logged += test_report.count orelse 0,
            }
            if (info.outcome) |outcome| self.tally(outcome.status);
            return info;
        }

        if (parseRunnerSummary(line)) |counts| {
            info.grammar = true;
            self.closeOpen();
            if (self.runner_summary) |*total| total.add(counts) else self.runner_summary = counts;
            return info;
        }
        if (parseBuildSummary(line)) |summary| {
            info.grammar = true;
            if (summary.tests) |counts| {
                if (self.build_summary) |*total| total.add(counts) else self.build_summary = counts;
            }
            return info;
        }
        if (parseLeakSummary(line)) |count| {
            info.grammar = true;
            self.runner_leaks += count;
            return info;
        }
        if (parseLoggedErrorSummary(line)) |count| {
            info.grammar = true;
            self.runner_logged += count;
            return info;
        }

        if (parsePanic(line)) |message| {
            info.panic = message;
            if (self.open) |name| {
                // The test that was running when the process panicked.
                info.grammar = true;
                info.outcome = .{ .name = name, .status = .crash };
                self.tally(.crash);
                self.open = null;
            }
            return info;
        }
        info.expectation = isExpectationLine(line);
        return info;
    }

    /// Marks the end of one stream.
    pub fn endStream(self: *Scanner) void {
        self.closeOpen();
    }

    /// The totals so far. Counts come from the runner's own summary when it
    /// printed one; a crash is only ever visible on a result line, so crashes
    /// are taken from there for the terminal runner.
    pub fn report(self: Scanner) Report {
        var out: Report = .{
            .leaked = @max(self.runner_leaks, self.reported_leaks),
            .logged_errors = @max(self.runner_logged, self.reported_logged),
            .unfinished = self.unfinished + @intFromBool(self.open != null),
        };
        if (self.build_summary) |counts| {
            out.counts = counts;
            out.source = .build_summary;
        } else if (self.runner_summary) |counts| {
            out.counts = counts;
            out.counts.crashed = self.observed.crashed;
            out.source = .runner_summary;
        } else if (self.result_lines > 0 or self.observed.notPassed() > 0) {
            out.counts = self.observed;
            out.source = .result_lines;
        }
        return out;
    }

    fn tally(self: *Scanner, status: Status) void {
        switch (status) {
            .pass => self.observed.passed += 1,
            .skip => self.observed.skipped += 1,
            .fail => self.observed.failed += 1,
            .crash => self.observed.crashed += 1,
            .timeout => self.observed.timed_out += 1,
        }
    }

    fn closeOpen(self: *Scanner) void {
        if (self.open != null) self.unfinished += 1;
        self.open = null;
    }
};

/// Scans whole streams and returns the totals.
pub fn scan(streams: []const []const u8) Report {
    var scanner: Scanner = .{};
    for (streams) |text| {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| _ = scanner.feed(std.mem.trimEnd(u8, raw, "\r"));
        scanner.endStream();
    }
    return scanner.report();
}

/// What kind of event one line of command output is, judged on its own.
pub const LineKind = enum {
    compiler_error,
    compiler_warning,
    test_failure,
    test_pass,
    test_skip,
    test_leak,
    test_summary,
    build_summary,
    build_step,
    output,

    /// The event name used in structured results.
    pub fn eventName(self: LineKind) []const u8 {
        return @tagName(self);
    }
};

/// Classifies one line without context. A line is a test failure only when it
/// has the shape of one: a result line with `FAIL`, a bare `FAIL (Name)`, or
/// a build-runner test report. `failed command:`, `Build Summary:`, and test
/// names that contain "FAIL" or "failed" are not failures.
pub fn classifyLine(raw_line: []const u8) LineKind {
    const line = std.mem.trimEnd(u8, raw_line, " \t\r");
    if (parseBuildTestReport(line)) |report| {
        return if (report.kind == .leaked) .test_leak else .test_failure;
    }
    if (compiler_output.parseCompilerLine(line)) |diagnostic| {
        if (std.mem.eql(u8, diagnostic.severity, "error")) return .compiler_error;
        if (std.mem.eql(u8, diagnostic.severity, "warning")) return .compiler_warning;
        return .output;
    }
    if (parseResultLine(line)) |result| {
        const status = result.status orelse return .output;
        return switch (status) {
            .pass => .test_pass,
            .skip => .test_skip,
            .fail, .crash, .timeout => .test_failure,
        };
    }
    if (parseBareStatus(line)) |bare| {
        if (bare.status == .fail) return .test_failure;
    }
    if (parseRunnerSummary(line) != null or parseLoggedErrorSummary(line) != null) return .test_summary;
    if (parseLeakSummary(line) != null) return .test_leak;
    if (parseBuildSummary(line) != null) return .build_summary;
    const text = std.mem.trimStart(u8, line, " \t");
    // The build runner's step tree, and the `Step ...` lines older captures use.
    if (std.mem.startsWith(u8, text, "+- ") or std.mem.startsWith(u8, text, "└─ ") or std.mem.startsWith(u8, text, "├─ ") or std.mem.startsWith(u8, text, "Step ")) return .build_step;
    return .output;
}

fn takeUnsigned(text: []const u8, pos: *usize) ?usize {
    const start = pos.*;
    var end = start;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    if (end == start) return null;
    const value = std.fmt.parseInt(usize, text[start..end], 10) catch return null;
    pos.* = end;
    return value;
}

fn takeLiteral(text: []const u8, pos: *usize, literal: []const u8) bool {
    if (!std.mem.startsWith(u8, text[pos.*..], literal)) return false;
    pos.* += literal.len;
    return true;
}

fn parseCountLine(line: []const u8, suffix: []const u8) ?usize {
    var pos: usize = 0;
    const count = takeUnsigned(line, &pos) orelse return null;
    if (!std.mem.eql(u8, line[pos..], suffix)) return null;
    return count;
}

/// True when `text` is `word` alone or `word` followed by a space.
fn wordPrefix(text: []const u8, word: []const u8) bool {
    if (!std.mem.startsWith(u8, text, word)) return false;
    return text.len == word.len or text[word.len] == ' ';
}

fn isErrorName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_') return false;
    }
    return true;
}
