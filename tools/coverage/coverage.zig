//! Coverage orchestration for release evidence generation.
//!
//! Builds test binaries, runs them under kcov, merges per-suite reports, then
//! writes `coverage/summary.json`. Cobertura parsing lives in
//! `coverage_cobertura.zig` and summary rendering in `coverage_summary.zig`;
//! this file owns only the orchestration glue and argument parsing.
const std = @import("std");
const cobertura = @import("coverage_cobertura.zig");
const coverage_config = @import("coverage_config.zig");
const coverage_summary = @import("coverage_summary.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const CoverageStats = cobertura.CoverageStats;
const KcovInput = coverage_summary.KcovInput;
const TestResult = coverage_summary.TestResult;
const renderCoverageSummary = coverage_summary.renderCoverageSummary;

const percent_scale: u32 = 100;

/// Writes user-facing command output to stdout.
fn stdoutWrite(io: Io, bytes: []const u8) !void {
    try Io.File.stdout().writeStreamingAll(io, bytes);
}

/// Replaces or creates `path` with `bytes` relative to the current directory.
fn writeFile(io: Io, path: []const u8, bytes: []const u8) !void {
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
}

/// Returns the real-time clock in nanoseconds for summary metadata.
fn nowNs(io: Io) i96 {
    return Io.Clock.now(.real, io).nanoseconds;
}

/// Parsed command-line options for the coverage evidence generator.
/// Thresholds default to the centrally maintained floors in
/// `coverage_config.zig`; flags let CI override them for local runs.
const CoverageOptions = struct {
    out_dir: []const u8 = "coverage",
    zig: []const u8 = "zig",
    integration_binary: ?[]const u8 = null,
    min_tests: i64 = coverage_config.min_total_tests,
    no_build: bool = false,
    require_kcov: bool = false,
    allow_kcov_failure: bool = false,
    // Line coverage floors stored in basis points (1 bp = 0.01%).
    min_line_coverage: u32 = coverage_config.min_line_coverage_basis_points,
    min_src_line_coverage: u32 = coverage_config.min_src_line_coverage_basis_points,
    min_tools_line_coverage: u32 = coverage_config.min_tools_line_coverage_basis_points,
};

/// A named kcov invocation with heap-owned command arguments.
/// `name` selects the per-binary output directory under `<out_dir>/kcov/`;
/// call `deinit` to release the duplicated strings.
const KcovCommand = struct {
    name: []const u8,
    argv: []const []const u8,

    /// Duplicates the command name and argument vector for deferred execution.
    fn init(allocator: Allocator, name: []const u8, argv: []const []const u8) !KcovCommand {
        // Capture all required dependencies up front so later calls can stay predictable.
        var owned_argv = try allocator.alloc([]const u8, argv.len);
        errdefer allocator.free(owned_argv);
        var initialized: usize = 0;
        errdefer {
            for (owned_argv[0..initialized]) |arg| allocator.free(arg);
        }
        for (argv) |arg| {
            owned_argv[initialized] = try allocator.dupe(u8, arg);
            initialized += 1;
        }
        return .{
            .name = try allocator.dupe(u8, name),
            .argv = owned_argv,
        };
    }

    /// Frees the duplicated command name and argument vector.
    fn deinit(self: KcovCommand, allocator: Allocator) void {
        allocator.free(self.name);
        for (self.argv) |arg| allocator.free(arg);
        allocator.free(self.argv);
    }
};

/// Parses flags from `args`, builds test binaries (unless `--no-build`),
/// runs each under optional kcov instrumentation, merges per-suite reports,
/// enforces configured line-coverage floors, and writes
/// `<out_dir>/summary.json`. Returns `error.CoverageFailed` when any check
/// fails; detailed diagnostics are embedded in the summary JSON.
/// `self_path` is `args[0]` of the current process, used to invoke the
/// integration smoke commands for server-side kcov collection.
pub fn run(allocator: Allocator, io: Io, self_path: []const u8, args: []const []const u8) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var options: CoverageOptions = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--out-dir")) {
            i += 1;
            if (i >= args.len) return error.InvalidArguments;
            options.out_dir = args[i];
        } else if (std.mem.eql(u8, args[i], "--zig")) {
            i += 1;
            if (i >= args.len) return error.InvalidArguments;
            options.zig = args[i];
        } else if (std.mem.eql(u8, args[i], "--integration-binary")) {
            i += 1;
            if (i >= args.len) return error.InvalidArguments;
            options.integration_binary = args[i];
        } else if (std.mem.eql(u8, args[i], "--min-tests")) {
            i += 1;
            if (i >= args.len) return error.InvalidArguments;
            options.min_tests = try std.fmt.parseInt(i64, args[i], 10);
            if (options.min_tests < 0) return error.InvalidArguments;
        } else if (std.mem.eql(u8, args[i], "--no-build")) {
            options.no_build = true;
        } else if (std.mem.eql(u8, args[i], "--require-kcov")) {
            options.require_kcov = true;
        } else if (std.mem.eql(u8, args[i], "--allow-kcov-failure")) {
            options.allow_kcov_failure = true;
        } else {
            return error.InvalidArguments;
        }
    }

    try Io.Dir.cwd().createDirPath(io, options.out_dir);
    if (!options.no_build) {
        const build = try std.process.run(allocator, io, .{ .argv = &.{ options.zig, "build", "install-test-bins" } });
        defer allocator.free(build.stdout);
        defer allocator.free(build.stderr);
        if (!termOk(build.term)) return error.BuildFailed;
    }

    var test_results: std.ArrayList(TestResult) = .empty;
    defer {
        for (test_results.items) |result| freeTestResult(allocator, result);
        test_results.deinit(allocator);
    }
    var kcov_commands: std.ArrayList(KcovCommand) = .empty;
    defer {
        for (kcov_commands.items) |command| command.deinit(allocator);
        kcov_commands.deinit(allocator);
    }
    for (coverage_config.test_binaries) |binary| {
        const path = binary.path();
        try test_results.append(allocator, try runTestBinary(allocator, io, path, binary));
        try kcov_commands.append(allocator, try KcovCommand.init(allocator, binary.name, &.{path}));
    }
    const version_result = try std.process.run(allocator, io, .{ .argv = &.{ options.zig, "version" } });
    defer allocator.free(version_result.stdout);
    defer allocator.free(version_result.stderr);
    const zig_version = std.mem.trim(u8, version_result.stdout, " \t\r\n");

    const kcov_path = findExecutable(allocator, io, "kcov") catch null;
    defer if (kcov_path) |p| allocator.free(p);

    var ok = true;
    var total_tests: i64 = 0;
    var suite_tests_ok = true;
    for (test_results.items) |result| {
        ok = ok and result.ok;
        suite_tests_ok = suite_tests_ok and result.tests_ok;
        total_tests += result.tests orelse 0;
    }
    ok = ok and suite_tests_ok;
    const total_tests_ok = total_tests >= options.min_tests;
    ok = ok and total_tests_ok;

    var kcov_ran = false;
    var kcov_error: ?[]const u8 = null;
    var coverage_stats: ?CoverageStats = null;
    defer if (coverage_stats) |*stats| stats.deinit(allocator);
    if (kcov_path) |kcov| {
        kcov_ran = true;
        coverage_stats = runKcov(allocator, io, kcov, options.out_dir, kcov_commands.items, self_path, options.integration_binary, &kcov_error) catch |err| blk: {
            if (kcov_error == null) kcov_error = try std.fmt.allocPrint(allocator, "kcov exited with {s}", .{@errorName(err)});
            break :blk null;
        };
        if (coverage_stats == null and !options.allow_kcov_failure) {
            if (kcov_error == null) kcov_error = try allocator.dupe(u8, "kcov exited unsuccessfully");
            ok = false;
        }
    } else if (options.require_kcov) {
        kcov_error = try allocator.dupe(u8, "kcov was required but is not available on PATH");
        ok = false;
    }
    const coverage_ok = coverageMeetsFloors(coverage_stats, options);
    if (!coverage_ok) {
        ok = false;
        if (kcov_error == null) kcov_error = try coverageFailureMessage(allocator, coverage_stats, options);
    }
    defer if (kcov_error) |e| allocator.free(e);

    const summary_path = try std.fmt.allocPrint(allocator, "{s}/summary.json", .{options.out_dir});
    defer allocator.free(summary_path);
    const summary = try renderCoverageSummary(allocator, io, .{
        .ok = ok,
        .zig_version = zig_version,
        .total_tests = total_tests,
        .min_total_tests = options.min_tests,
        .total_tests_ok = total_tests_ok,
        .suite_tests_ok = suite_tests_ok,
        .tests = test_results.items,
        .kcov = .{
            .available = kcov_path != null,
            .path = kcov_path,
            .required = options.require_kcov,
            .ran = kcov_ran,
            .error_message = kcov_error,
            .stats = coverage_stats,
            .min_line_coverage = options.min_line_coverage,
            .min_src_line_coverage = options.min_src_line_coverage,
            .min_tools_line_coverage = options.min_tools_line_coverage,
            .floors_ok = coverage_ok,
        },
    });
    defer allocator.free(summary);
    try writeFile(io, summary_path, summary);
    const message = try std.fmt.allocPrint(allocator, "test and coverage summary written to {s}\n", .{summary_path});
    defer allocator.free(message);
    try stdoutWrite(io, message);
    if (!ok) {
        // CI logs show stderr but not the summary file; say why here too.
        const reason = try coverageFailureReason(allocator, kcov_error, suite_tests_ok, total_tests_ok, total_tests, options.min_tests);
        defer allocator.free(reason);
        Io.File.stderr().writeStreamingAll(io, reason) catch {};
        return error.CoverageFailed;
    }
}

/// One stderr line per reason the coverage gate failed.
fn coverageFailureReason(allocator: Allocator, kcov_error: ?[]const u8, suite_tests_ok: bool, total_tests_ok: bool, total_tests: i64, min_tests: i64) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const w = &out.writer;
    if (!suite_tests_ok) try w.writeAll("coverage failed: a test binary failed or reported fewer tests than its floor (see coverage/summary.json)\n");
    if (!total_tests_ok) try w.print("coverage failed: {d} tests in total, below the floor of {d}\n", .{ total_tests, min_tests });
    if (kcov_error) |text| try w.print("coverage failed: {s}\n", .{text});
    if (out.written().len == 0) try w.writeAll("coverage failed (see coverage/summary.json)\n");
    return out.toOwnedSlice();
}

/// Executes one installed test binary and converts its process result into
/// the stable summary schema.
fn runTestBinary(allocator: Allocator, io: Io, path: []const u8, binary: coverage_config.TestBinary) !TestResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const result = try std.process.run(allocator, io, .{ .argv = &.{path} });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    const combined = try std.mem.concat(allocator, u8, &.{ result.stdout, result.stderr });
    defer allocator.free(combined);
    const tests = parseTestCount(combined);
    return .{
        .name = try allocator.dupe(u8, binary.name),
        .path = try allocator.dupe(u8, path),
        .ok = termOk(result.term),
        .exit_code = termExitCode(result.term),
        .tests = tests,
        .min_tests = binary.min_tests,
        .tests_ok = if (tests) |count| count >= binary.min_tests else false,
        .stdout_bytes = result.stdout.len,
        .stderr_bytes = result.stderr.len,
    };
}

/// Releases heap-owned fields inside a `TestResult`.
fn freeTestResult(allocator: Allocator, result: TestResult) void {
    allocator.free(result.name);
    allocator.free(result.path);
}

/// Scans combined stdout and stderr for the Zig test runner summary line and
/// extracts the passed-test count, returning null when no recognized summary
/// exists. The runner prints `All N tests passed.` when every test passed and
/// `N passed; M skipped; K failed.` otherwise (for example when a test skips
/// itself as root or on an unsupported OS); skipped tests do not count.
fn parseTestCount(text: []const u8) ?i64 {
    // Normalize input here so downstream paths can rely on validated shape.
    const prefix = "All ";
    var start: usize = 0;
    while (std.mem.indexOfPos(u8, text, start, prefix)) |idx| {
        const n_start = idx + prefix.len;
        const n_end_rel = std.mem.indexOfScalar(u8, text[n_start..], ' ') orelse break;
        const n_end = n_start + n_end_rel;
        if (std.mem.startsWith(u8, text[n_end..], " tests passed.")) {
            return std.fmt.parseInt(i64, text[n_start..n_end], 10) catch null;
        }
        start = n_start;
    }
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (parseMixedTestSummary(line)) |count| return count;
    }
    return null;
}

/// Parses one `N passed; M skipped; K failed.` runner line and returns N.
fn parseMixedTestSummary(raw_line: []const u8) ?i64 {
    const line = if (std.mem.endsWith(u8, raw_line, "\r")) raw_line[0 .. raw_line.len - 1] else raw_line;
    var parts = std.mem.splitSequence(u8, line, "; ");
    const passed = summaryCount(parts.next() orelse return null, " passed") orelse return null;
    _ = summaryCount(parts.next() orelse return null, " skipped") orelse return null;
    _ = summaryCount(parts.next() orelse return null, " failed.") orelse return null;
    if (parts.next() != null) return null;
    return passed;
}

/// Parses `<digits><suffix>` and returns the number, or null on any mismatch.
fn summaryCount(part: []const u8, suffix: []const u8) ?i64 {
    if (!std.mem.endsWith(u8, part, suffix)) return null;
    const digits = part[0 .. part.len - suffix.len];
    if (digits.len == 0) return null;
    for (digits) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(i64, digits, 10) catch null;
}

/// Reports whether a child process exited successfully.
fn termOk(term: std.process.Child.Term) bool {
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}

/// Converts process termination into the integer code stored in summaries.
fn termExitCode(term: std.process.Child.Term) i64 {
    return switch (term) {
        .exited => |code| @intCast(code),
        .signal => -1,
        .stopped => -2,
        .unknown => -3,
    };
}

/// Probes PATH for `name` and returns a heap-owned executable label when the
/// backend is available; null means the executable could not be used.
fn findExecutable(allocator: Allocator, io: Io, name: []const u8) !?[]u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const result = std.process.run(allocator, io, .{ .argv = &.{ name, "--version" } }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (!termOk(result.term)) return null;
    return try allocator.dupe(u8, name);
}

/// Runs all configured kcov jobs, optionally captures server-side smoke
/// coverage, merges reports, and returns parsed coverage statistics.
fn runKcov(
    allocator: Allocator,
    io: Io,
    kcov: []const u8,
    out_dir: []const u8,
    commands: []const KcovCommand,
    self_path: []const u8,
    integration_binary: ?[]const u8,
    error_message: *?[]const u8,
) !CoverageStats {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const kcov_root = try std.fmt.allocPrint(allocator, "{s}/kcov", .{out_dir});
    defer allocator.free(kcov_root);
    if (dirExists(io, kcov_root)) try Io.Dir.cwd().deleteTree(io, kcov_root);
    try Io.Dir.cwd().createDirPath(io, kcov_root);

    var result_dirs: std.ArrayList([]const u8) = .empty;
    defer {
        for (result_dirs.items) |dir| allocator.free(dir);
        result_dirs.deinit(allocator);
    }

    for (commands) |command| {
        const target_dir = try std.fmt.allocPrint(allocator, "{s}/kcov/{s}", .{ out_dir, command.name });
        errdefer allocator.free(target_dir);
        const include_arg = "--include-path=" ++ coverage_config.kcov_include_path;
        const exclude_arg = "--exclude-path=" ++ coverage_config.kcov_exclude_path;
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(allocator);
        try argv.appendSlice(allocator, &.{ kcov, "--clean", include_arg, exclude_arg, coverage_config.kcov_exclude_line_arg, coverage_config.kcov_exclude_region_arg, target_dir });
        try argv.appendSlice(allocator, command.argv);
        const result = try std.process.run(allocator, io, .{
            .argv = argv.items,
        });
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        if (!termOk(result.term)) {
            saveFailureOutput(allocator, io, out_dir, command.name, result.stdout, result.stderr);
            try recordCommandFailure(allocator, error_message, command.name, result.stdout, result.stderr);
            return error.KcovFailed;
        }
        try result_dirs.append(allocator, target_dir);
    }
    if (integration_binary) |binary| {
        try runIntegrationKcov(allocator, io, kcov, out_dir, self_path, binary, &result_dirs, error_message);
    }

    const report_dir = if (result_dirs.items.len == 1) result_dirs.items[0] else blk: {
        const merged_dir = try std.fmt.allocPrint(allocator, "{s}/kcov/merged", .{out_dir});
        errdefer allocator.free(merged_dir);
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(allocator);
        try argv.appendSlice(allocator, &.{ kcov, "--merge", coverage_config.kcov_exclude_line_arg, coverage_config.kcov_exclude_region_arg, merged_dir });
        try argv.appendSlice(allocator, result_dirs.items);
        const result = try std.process.run(allocator, io, .{ .argv = argv.items });
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        if (!termOk(result.term)) {
            try recordCommandFailure(allocator, error_message, "kcov merge", result.stdout, result.stderr);
            return error.KcovMergeFailed;
        }
        try result_dirs.append(allocator, merged_dir);
        break :blk merged_dir;
    };

    const xml = try readCoberturaXml(allocator, io, report_dir);
    defer allocator.free(xml);
    var stats = try cobertura.parseCobertura(allocator, xml);
    errdefer stats.deinit(allocator);
    try cobertura.addMissingTrackedFiles(allocator, io, &stats);
    if (stats.total_lines == 0) return error.EmptyCoverageReport;
    return stats;
}

/// Runs HTTP and stdio smoke suites under kcov so server paths are included in
/// the merged coverage report.
fn runIntegrationKcov(
    allocator: Allocator,
    io: Io,
    kcov: []const u8,
    out_dir: []const u8,
    self_path: []const u8,
    binary: []const u8,
    result_dirs: *std.ArrayList([]const u8),
    error_message: *?[]const u8,
) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const http_dir = try std.fmt.allocPrint(allocator, "{s}/kcov/http-server", .{out_dir});
    errdefer allocator.free(http_dir);
    const http = try std.process.run(allocator, io, .{ .argv = &.{
        self_path,
        "http-smoke",
        "--binary",
        binary,
        "--workspace",
        ".",
        "--server-kcov-path",
        kcov,
        "--server-kcov-dir",
        http_dir,
    } });
    defer allocator.free(http.stdout);
    defer allocator.free(http.stderr);
    if (!termOk(http.term)) {
        try recordCommandFailure(allocator, error_message, "http-smoke server coverage", http.stdout, http.stderr);
        return error.KcovFailed;
    }
    try result_dirs.append(allocator, http_dir);

    const stdio_dir = try std.fmt.allocPrint(allocator, "{s}/kcov/stdio-server", .{out_dir});
    errdefer allocator.free(stdio_dir);
    const stdio = try std.process.run(allocator, io, .{ .argv = &.{
        self_path,
        "stdio-fixtures",
        "--binary",
        binary,
        "--server-kcov-path",
        kcov,
        "--server-kcov-dir",
        stdio_dir,
    } });
    defer allocator.free(stdio.stdout);
    defer allocator.free(stdio.stderr);
    if (!termOk(stdio.term)) {
        try recordCommandFailure(allocator, error_message, "stdio-fixtures server coverage", stdio.stdout, stdio.stderr);
        return error.KcovFailed;
    }
    try result_dirs.append(allocator, stdio_dir);
}

/// Finds and reads the Cobertura XML report produced by kcov.
fn readCoberturaXml(allocator: Allocator, io: Io, report_dir: []const u8) ![]u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const direct = try std.fmt.allocPrint(allocator, "{s}/cobertura.xml", .{report_dir});
    defer allocator.free(direct);
    if (Io.Dir.cwd().readFileAlloc(io, direct, allocator, .limited(32 * 1024 * 1024))) |xml| {
        return xml;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    var dir = try Io.Dir.cwd().openDir(io, report_dir, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.eql(u8, std.fs.path.basename(entry.path), "cobertura.xml")) continue;
        const report_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ report_dir, entry.path });
        defer allocator.free(report_path);
        return try Io.Dir.cwd().readFileAlloc(io, report_path, allocator, .limited(32 * 1024 * 1024));
    }
    return error.FileNotFound;
}

/// Captures the first failing command's compact diagnostic for the JSON
/// summary without overwriting an earlier failure.
fn recordCommandFailure(allocator: Allocator, error_message: *?[]const u8, phase: []const u8, stdout: []const u8, stderr: []const u8) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (error_message.* != null) return;
    const stderr_text = std.mem.trim(u8, stderr, " \t\r\n");
    const stdout_text = std.mem.trim(u8, stdout, " \t\r\n");
    const detail = if (stderr_text.len > 0) stderr_text else stdout_text;
    if (detail.len == 0) {
        error_message.* = try std.fmt.allocPrint(allocator, "{s} exited unsuccessfully without output", .{phase});
        return;
    }
    const kept = failureDetail(detail);
    const elided = @intFromPtr(kept.ptr) != @intFromPtr(detail.ptr);
    error_message.* = try std.fmt.allocPrint(allocator, "{s} exited unsuccessfully: {s}{s}", .{ phase, if (elided) "..." else "", kept });
}

/// Writes a failed command's whole stdout and stderr to
/// `<out_dir>/kcov/<name>.failure.log`, next to the summary that CI uploads,
/// since the summary keeps only an excerpt. Best effort.
fn saveFailureOutput(allocator: Allocator, io: Io, out_dir: []const u8, name: []const u8, stdout: []const u8, stderr: []const u8) void {
    const path = std.fmt.allocPrint(allocator, "{s}/kcov/{s}.failure.log", .{ out_dir, name }) catch return;
    defer allocator.free(path);
    const text = std.mem.concat(allocator, u8, &.{ "== stdout ==\n", stdout, "\n== stderr ==\n", stderr }) catch return;
    defer allocator.free(text);
    writeFile(io, path, text) catch {};
}

/// Most bytes of a failed command's output kept in the summary.
const failure_detail_limit: usize = 4096;

/// The part of `detail` that names what failed, at most
/// `failure_detail_limit` bytes: from the line of the first test the Zig
/// test runner marks `FAIL (` (its error and stack trace follow; a test that
/// printed output gets the mark on a line of its own), or else the end of
/// the output, where a crash or the pass/fail totals appear.
fn failureDetail(detail: []const u8) []const u8 {
    if (std.mem.indexOf(u8, detail, "FAIL (")) |mark| {
        const line_start = if (std.mem.lastIndexOfScalar(u8, detail[0..mark], '\n')) |nl| nl + 1 else 0;
        return detail[line_start..@min(detail.len, line_start + failure_detail_limit)];
    }
    return detail[detail.len - @min(detail.len, failure_detail_limit) ..];
}

/// Applies the coverage gates: total, src, and tools line-coverage floors.
/// Uncovered-line and missing-file counts stay in the summary as diagnostics
/// but do not gate: kcov cannot observe comptime-only Zig files (manifest
/// definition tables and similar), so zero-missing is not achievable. The
/// floor values follow a raise-only ratchet (see coverage_config.zig).
fn coverageMeetsFloors(stats: ?CoverageStats, options: CoverageOptions) bool {
    const measured = stats orelse return !options.require_kcov;
    return meetsFloor(measured.lineRateBasisPoints(), options.min_line_coverage) and
        meetsFloor(measured.srcLineRateBasisPoints(), options.min_src_line_coverage) and
        meetsFloor(measured.toolsLineRateBasisPoints(), options.min_tools_line_coverage);
}

/// Checks a basis-point measurement against a configured floor.
fn meetsFloor(actual: ?u32, minimum: u32) bool {
    return if (actual) |value| value >= minimum else false;
}

/// Builds the detailed failure string used when measured coverage misses a
/// floor or completeness gate.
fn coverageFailureMessage(allocator: Allocator, stats: ?CoverageStats, options: CoverageOptions) ![]u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const measured = stats orelse return coverageFloorMessage(allocator, options);
    return std.fmt.allocPrint(
        allocator,
        "line coverage did not meet configured floors: total >= {d}.{d:0>2}%, src >= {d}.{d:0>2}%, tools >= {d}.{d:0>2}%; uncovered_lines={d}, missing_files={d}",
        .{
            options.min_line_coverage / percent_scale,
            options.min_line_coverage % percent_scale,
            options.min_src_line_coverage / percent_scale,
            options.min_src_line_coverage % percent_scale,
            options.min_tools_line_coverage / percent_scale,
            options.min_tools_line_coverage % percent_scale,
            measured.uncoveredLineCount(),
            measured.missingFileCount(),
        },
    );
}

/// Builds the generic floor failure message used when no measured data exists.
fn coverageFloorMessage(allocator: Allocator, options: CoverageOptions) ![]u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return std.fmt.allocPrint(
        allocator,
        "line coverage did not meet configured floors: total >= {d}.{d:0>2}%, src >= {d}.{d:0>2}%, tools >= {d}.{d:0>2}%",
        .{
            options.min_line_coverage / percent_scale,
            options.min_line_coverage % percent_scale,
            options.min_src_line_coverage / percent_scale,
            options.min_src_line_coverage % percent_scale,
            options.min_tools_line_coverage / percent_scale,
            options.min_tools_line_coverage % percent_scale,
        },
    );
}

/// Returns whether `path` is an openable directory.
fn dirExists(io: Io, path: []const u8) bool {
    var dir = Io.Dir.cwd().openDir(io, path, .{}) catch return false;
    dir.close(io);
    return true;
}

test "parseTestCount extracts Zig test runner totals" {
    try std.testing.expectEqual(@as(?i64, 42), parseTestCount("All 42 tests passed.\n"));
    try std.testing.expectEqual(@as(?i64, 7), parseTestCount("noise\nAll 7 tests passed.\n"));
    try std.testing.expectEqual(@as(?i64, null), parseTestCount("1/1 test.foo...OK\n"));
    try std.testing.expectEqual(@as(?i64, null), parseTestCount("All tests passed.\n"));
}

test "parseTestCount counts passed tests when the runner reports skips" {
    try std.testing.expectEqual(@as(?i64, 961), parseTestCount("noise\n961 passed; 1 skipped; 0 failed.\n"));
    try std.testing.expectEqual(@as(?i64, 5), parseTestCount("5 passed; 0 skipped; 2 failed.\r\n"));
    // A trailing "All " fragment without a summary must not hide the mixed line.
    try std.testing.expectEqual(@as(?i64, 3), parseTestCount("3 passed; 4 skipped; 0 failed.\nAll x"));
    try std.testing.expectEqual(@as(?i64, 3), parseTestCount("All done\n3 passed; 4 skipped; 0 failed.\n"));
    try std.testing.expectEqual(@as(?i64, null), parseTestCount("x passed; 1 skipped; 0 failed.\n"));
    try std.testing.expectEqual(@as(?i64, null), parseTestCount("3 passed; 1 skipped\n"));
    try std.testing.expectEqual(@as(?i64, null), parseTestCount("3 passed; 1 skipped; 0 failed.; extra\n"));
    try std.testing.expectEqual(@as(?i64, null), parseTestCount(" passed; 1 skipped; 0 failed.\n"));
}

test "a failed command keeps the end of its output" {
    const allocator = std.testing.allocator;
    var short: ?[]const u8 = null;
    try recordCommandFailure(allocator, &short, "lib", "", "1/2 a...OK\n2/2 b...OK\n");
    allocator.free(short.?);
    short = null;
    try recordCommandFailure(allocator, &short, "lib", "", "1/2 a...OK\n2/2 b...FAIL (TestUnexpectedResult)\n");
    defer allocator.free(short.?);
    try std.testing.expectEqualStrings("lib exited unsuccessfully: ...2/2 b...FAIL (TestUnexpectedResult)", short.?);

    var progress: [failure_detail_limit * 2]u8 = @splat('.');
    const tail = "error: 'x.test.flaky' failed";
    @memcpy(progress[progress.len - tail.len ..], tail);
    var long: ?[]const u8 = null;
    try recordCommandFailure(allocator, &long, "lib", "", &progress);
    defer allocator.free(long.?);
    try std.testing.expect(std.mem.endsWith(u8, long.?, tail));
    try std.testing.expect(std.mem.startsWith(u8, long.?, "lib exited unsuccessfully: ..."));
    try std.testing.expect(long.?.len < failure_detail_limit + 64);

    // A FAIL line far before the end is kept, not the trailing progress.
    var mid: [failure_detail_limit * 3]u8 = @splat('.');
    const fail_line = "\n7/9 x.test.flaky...FAIL (TestUnexpectedResult)\n";
    @memcpy(mid[failure_detail_limit .. failure_detail_limit + fail_line.len], fail_line);
    var failed: ?[]const u8 = null;
    try recordCommandFailure(allocator, &failed, "lib", "", &mid);
    defer allocator.free(failed.?);
    try std.testing.expect(std.mem.startsWith(u8, failed.?, "lib exited unsuccessfully: ...7/9 x.test.flaky...FAIL"));
}

test "the coverage failure reason names each failed gate" {
    const allocator = std.testing.allocator;
    const reason = try coverageFailureReason(allocator, "kcov exited unsuccessfully", false, false, 10, 500);
    defer allocator.free(reason);
    try std.testing.expect(std.mem.indexOf(u8, reason, "a test binary failed") != null);
    try std.testing.expect(std.mem.indexOf(u8, reason, "10 tests in total, below the floor of 500") != null);
    try std.testing.expect(std.mem.indexOf(u8, reason, "kcov exited unsuccessfully") != null);
}

test "coverage floors require measured kcov data when configured" {
    try std.testing.expect(!coverageMeetsFloors(null, .{ .require_kcov = true }));
    try std.testing.expect(coverageMeetsFloors(null, .{}));
    try std.testing.expect(!coverageMeetsFloors(.{
        .covered_lines = 8,
        .total_lines = 10,
        .src_covered_lines = 8,
        .src_total_lines = 10,
        .tools_covered_lines = 8,
        .tools_total_lines = 10,
    }, .{}));
    // Missing files are diagnostics, not a gate: kcov cannot observe
    // comptime-only files, so full coverage with a missing entry still passes.
    try std.testing.expect(coverageMeetsFloors(.{
        .covered_lines = 10,
        .total_lines = 10,
        .src_covered_lines = 5,
        .src_total_lines = 5,
        .tools_covered_lines = 5,
        .tools_total_lines = 5,
        .missing_files = @constCast(&[_][]const u8{"src/missing.zig"}),
    }, .{}));
}
