//! Release workflow adapter for collecting and projecting CI evidence into structured values.
const std = @import("std");
const app_context = @import("../../context.zig");
const backend_paths = @import("../../../domain/backend_paths.zig");
const build_flags = @import("../../../domain/zig/build_flags.zig");
const support = @import("../usecase_support.zig");

/// Aliases command execution helpers shared by workflow entrypoints.
const command = support.command;

/// Aliases the app context wrapper used by this workflow module.
pub const App = support.UsecaseApp(app_context.ReleaseWorkflowContext);
/// Aliases the structured result type returned by workflow entrypoints.
pub const Result = support.Result;
const structured = support.structured;
const argString = support.argString;
const missingArgumentResult = support.missingArgumentResult;
const workspacePathErrorResult = support.workspacePathErrorResult;
const toolTimeout = support.toolTimeout;
/// Aliases the shared command-result serializer for structured payloads.
const commandResultValue = support.commandResultValue;
/// Aliases the shared command-error serializer for structured payloads.
const commandErrorValue = support.commandErrorValue;
const compilerInsightsValue = support.compilerInsightsValue;
const failureSummaryValue = support.failureSummaryValue;
/// Aliases the shared command-error summary serializer for structured payloads.
const commandErrorSummaryValue = support.commandErrorSummaryValue;
/// Aliases the shared command-run error result builder.
const commandRunErrorResult = support.commandRunErrorResult;
const splitToolArgs = support.splitToolArgs;
const splitToolArgsErrorResult = support.splitToolArgsErrorResult;
const freeArgList = support.freeArgList;
const parseCompilerLine = support.parseCompilerLine;
const classifyDiagnosticMessage = support.classifyDiagnosticMessage;
/// Shared command string type used by this workflow module.
const commandString = support.commandString;
const argvValue = support.argvValue;

const ci_annotations_basis = "Zig compiler diagnostics parsed from stderr lines shaped as path:line:column: severity: message plus unlocated severity prefixes";
const ci_annotations_limitations = "Parses common Zig compiler diagnostic lines and attaches following source/caret lines as details; raw stderr remains the audit source.";
const junit_artifact_kind = "command_level_junit";
const junit_basis = "Zig command exit status with stdout/stderr preserved; no per-test event stream is inferred.";
const junit_limitations = "JUnit contains one command-level testcase because Zig output does not expose stable per-test records for every invocation.";
const matrix_basis = "Each matrix entry is the direct process result for one configured Zig toolchain.";
const matrix_limitations = "Matrix checks execute only the Zig toolchains configured at server startup (--zig-path and --extra-zig-path) that zig_paths selects; platform matrix discovery remains a CI concern.";

/// Carries annotation parse summary data across use case and port boundaries.
pub const AnnotationParseSummary = struct {
    input_lines: i64 = 0,
    annotation_count: i64 = 0,
    located_diagnostics: i64 = 0,
    unlocated_diagnostics: i64 = 0,
    detail_lines: i64 = 0,

    /// Reports parse confidence as the wire value high/medium/low: "high" only
    /// when every annotation carried a path:line:column location, "medium" when
    /// some did, "low" when none were parsed. Lets callers gate trust in the
    /// CI-derived evidence without re-deriving it.
    pub fn confidence(self: AnnotationParseSummary) []const u8 {
        if (self.annotation_count == 0) return "low";
        if (self.located_diagnostics == self.annotation_count) return "high";
        if (self.located_diagnostics > 0) return "medium";
        return "low";
    }
};

/// Executes the zig ci annotations workflow and returns an allocator-owned structured result.
pub fn zigCiAnnotations(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const file = argString(args, "file") orelse return missingArgumentResult(allocator, "zig_ci_annotations", "file", "workspace-relative Zig source path");
    const resolved = a.workspace.resolve(file) catch |err| return workspacePathErrorResult(a, allocator, "zig_ci_annotations", file, err);
    defer allocator.free(resolved);
    a.command_calls += 1;
    const timeout_ms = toolTimeout(a, args);
    const argv = &.{ a.config.zig_path, "ast-check", resolved };
    const result = support.runCommand(allocator, a, argv, timeout_ms) catch |err| return commandRunErrorResult(allocator, .{
        .tool = "zig_ci_annotations",
        .operation = "run_ast_check",
        .phase = "execute_backend",
        .code = "ast_check_command_failed",
        .backend = "zig",
        .argv = argv,
        .cwd = a.workspace.root,
        .timeout_ms = timeout_ms,
        .err = err,
        .resolution = "Confirm --zig-path points to an executable Zig binary and retry with a readable workspace file.",
    });
    defer result.deinit(allocator);
    var annotations = std.json.Array.init(allocator);
    const parse_summary = tryParseAnnotations(allocator, &annotations, file, result.stderr) catch return error.OutOfMemory;
    var obj = std.json.ObjectMap.empty;
    var obj_owned = true;
    defer if (obj_owned) obj.deinit(allocator);
    obj.put(allocator, "kind", .{ .string = "zig_ci_annotations" }) catch return error.OutOfMemory;
    obj.put(allocator, "ok", .{ .bool = result.succeeded() }) catch return error.OutOfMemory;
    obj.put(allocator, "artifact_kind", .{ .string = "ci_annotations" }) catch return error.OutOfMemory;
    obj.put(allocator, "parsing_basis", .{ .string = ci_annotations_basis }) catch return error.OutOfMemory;
    obj.put(allocator, "parser_confidence", .{ .string = parse_summary.confidence() }) catch return error.OutOfMemory;
    obj.put(allocator, "limitations", .{ .string = ci_annotations_limitations }) catch return error.OutOfMemory;
    obj.put(allocator, "raw_output_available", .{ .bool = true }) catch return error.OutOfMemory;
    obj.put(allocator, "annotation_count", .{ .integer = parse_summary.annotation_count }) catch return error.OutOfMemory;
    obj.put(allocator, "parse_summary", annotationParseSummaryValue(allocator, parse_summary) catch return error.OutOfMemory) catch return error.OutOfMemory;
    obj.put(allocator, "annotations", .{ .array = annotations }) catch return error.OutOfMemory;
    obj.put(allocator, "raw", commandResultValue(allocator, "zig ast-check", argv, a.workspace.root, timeout_ms, result) catch return error.OutOfMemory) catch return error.OutOfMemory;
    obj_owned = false;
    return structured(allocator, .{ .object = obj });
}

/// Parses Zig compiler stderr into the caller-owned `annotations` array and
/// returns count/location tallies. Lines matching `path:line:column: severity:
/// message` become annotations; a following non-matching line is attached as a
/// detail (source/caret excerpt) to the most recent annotation. `default_file`
/// labels diagnostics that parsed without an explicit path.
pub fn tryParseAnnotations(allocator: std.mem.Allocator, annotations: *std.json.Array, default_file: []const u8, stderr: []const u8) !AnnotationParseSummary {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var summary: AnnotationParseSummary = .{};
    var last_annotation: ?usize = null;
    var lines = std.mem.splitScalar(u8, stderr, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, "\r");
        if (line.len == 0) continue;
        summary.input_lines += 1;
        if (parseCompilerLine(line)) |parsed| {
            try annotations.append(try annotationValue(allocator, default_file, parsed));
            last_annotation = annotations.items.len - 1;
            summary.annotation_count += 1;
            if (parsed.path != null and parsed.line != null and parsed.column != null) {
                summary.located_diagnostics += 1;
            } else {
                summary.unlocated_diagnostics += 1;
            }
        } else if (last_annotation) |idx| {
            try appendAnnotationDetail(allocator, &annotations.items[idx], line);
            summary.detail_lines += 1;
        }
    }
    return summary;
}

/// Serializes annotation fields into an allocator-owned JSON value; allocation failures propagate.
fn annotationValue(allocator: std.mem.Allocator, default_file: []const u8, parsed: support.CompilerLine) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const located = parsed.path != null and parsed.line != null and parsed.column != null;
    const start_column = parsed.column orelse 1;
    const end_column = if (start_column == std.math.maxInt(i64)) start_column else start_column + 1;
    const details = std.json.Array.init(allocator);
    var obj = std.json.ObjectMap.empty;
    var obj_owned = true;
    defer if (obj_owned) obj.deinit(allocator);
    try obj.put(allocator, "path", .{ .string = parsed.path orelse default_file });
    try obj.put(allocator, "start_line", .{ .integer = parsed.line orelse 1 });
    try obj.put(allocator, "start_column", .{ .integer = start_column });
    try obj.put(allocator, "end_line", .{ .integer = parsed.line orelse 1 });
    try obj.put(allocator, "end_column", .{ .integer = end_column });
    try obj.put(allocator, "located", .{ .bool = located });
    try obj.put(allocator, "annotation_level", .{ .string = annotationLevel(parsed.severity) });
    try obj.put(allocator, "severity", .{ .string = parsed.severity });
    try obj.put(allocator, "diagnostic_class", .{ .string = classifyDiagnosticMessage(parsed.message) });
    try obj.put(allocator, "message", .{ .string = parsed.message });
    try obj.put(allocator, "raw", .{ .string = parsed.raw });
    try obj.put(allocator, "parser_confidence", .{ .string = if (located) "high" else "low" });
    try obj.put(allocator, "parsing_basis", .{ .string = if (located) "located Zig compiler diagnostic" else "unlocated Zig compiler diagnostic" });
    try obj.put(allocator, "details", .{ .array = details });
    obj_owned = false;
    return .{ .object = obj };
}

/// Appends annotation detail data into caller-provided storage, propagating allocation failures.
fn appendAnnotationDetail(allocator: std.mem.Allocator, annotation: *std.json.Value, detail: []const u8) !void {
    // Append in deterministic order so completion and snapshot output remain stable.
    switch (annotation.*) {
        .object => |*obj| {
            const details_value = obj.getPtr("details") orelse return;
            switch (details_value.*) {
                .array => |*details| try details.append(try support.ownedString(allocator, detail)),
                else => {},
            }
        },
        else => {},
    }
}

/// Maps a Zig diagnostic severity onto a GitHub-style annotation level: warning
/// stays "warning", note becomes "notice", and everything else (errors,
/// unknown) is treated as "failure" so CI never under-reports a problem.
fn annotationLevel(severity: []const u8) []const u8 {
    if (std.mem.eql(u8, severity, "warning")) return "warning";
    if (std.mem.eql(u8, severity, "note")) return "notice";
    return "failure";
}

/// Serializes annotation parse summary fields into an allocator-owned JSON value; allocation failures propagate.
fn annotationParseSummaryValue(allocator: std.mem.Allocator, summary: AnnotationParseSummary) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    var obj_owned = true;
    defer if (obj_owned) obj.deinit(allocator);
    try obj.put(allocator, "input_lines", .{ .integer = summary.input_lines });
    try obj.put(allocator, "annotation_count", .{ .integer = summary.annotation_count });
    try obj.put(allocator, "located_diagnostics", .{ .integer = summary.located_diagnostics });
    try obj.put(allocator, "unlocated_diagnostics", .{ .integer = summary.unlocated_diagnostics });
    try obj.put(allocator, "detail_lines", .{ .integer = summary.detail_lines });
    try obj.put(allocator, "parser_confidence", .{ .string = summary.confidence() });
    obj_owned = false;
    return .{ .object = obj };
}

/// Escapes text for inclusion in XML output.
pub fn xmlEscape(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var out: std.ArrayList(u8) = .empty;
    var out_owned = true;
    defer if (out_owned) out.deinit(allocator);
    for (input) |c| {
        switch (c) {
            '&' => try out.appendSlice(allocator, "&amp;"),
            '<' => try out.appendSlice(allocator, "&lt;"),
            '>' => try out.appendSlice(allocator, "&gt;"),
            '"' => try out.appendSlice(allocator, "&quot;"),
            '\'' => try out.appendSlice(allocator, "&apos;"),
            else => if (isXmlChar(c)) try out.append(allocator, c) else try out.appendSlice(allocator, "&#xFFFD;"),
        }
    }
    const bytes = try out.toOwnedSlice(allocator);
    out_owned = false;
    return bytes;
}

/// Reports whether a byte is allowed in XML 1.0 character data; disallowed
/// control bytes are replaced with U+FFFD by xmlEscape so JUnit output stays
/// well-formed for downstream CI parsers.
fn isXmlChar(c: u8) bool {
    return c == 0x09 or c == 0x0a or c == 0x0d or c >= 0x20;
}

/// Executes the zig junit workflow and returns an allocator-owned structured result.
pub fn zigJunit(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var list: std.ArrayList([]const u8) = .empty;
    defer list.deinit(allocator);
    var resolved_file: ?[]const u8 = null;
    defer if (resolved_file) |path| allocator.free(path);
    list.append(allocator, a.config.zig_path) catch return error.OutOfMemory;
    if (argString(args, "file")) |file| {
        resolved_file = a.workspace.resolve(file) catch |err| return workspacePathErrorResult(a, allocator, "zig_junit", file, err);
        list.append(allocator, "test") catch return error.OutOfMemory;
        list.append(allocator, resolved_file.?) catch return error.OutOfMemory;
        if (argString(args, "filter")) |filter| {
            list.append(allocator, "--test-filter") catch return error.OutOfMemory;
            list.append(allocator, filter) catch return error.OutOfMemory;
        }
    } else {
        list.append(allocator, "build") catch return error.OutOfMemory;
        list.append(allocator, "test") catch return error.OutOfMemory;
    }
    const raw_extra_args = argString(args, "args") orelse "";
    const extra = splitToolArgs(allocator, raw_extra_args) catch |err| return splitToolArgsErrorResult(allocator, "zig_junit", "args", raw_extra_args, err);
    defer freeArgList(allocator, extra);
    // `zig test <file>` parses compiler flags; `zig build test` parses build-runner flags.
    const arg_mode: build_flags.Mode = if (resolved_file != null) .compiler else .build;
    if (build_flags.check(arg_mode, extra)) |rejection| return support.zigArgumentRejectedResult(allocator, "zig_junit", rejection);
    list.appendSlice(allocator, extra) catch return error.OutOfMemory;
    a.command_calls += 1;
    const timeout_ms = toolTimeout(a, args);
    const result = support.runCommand(allocator, a, list.items, timeout_ms) catch |err| return commandRunErrorResult(allocator, .{
        .tool = "zig_junit",
        .operation = "run_tests",
        .phase = "execute_backend",
        .code = "test_command_failed",
        .backend = "zig",
        .argv = list.items,
        .cwd = a.workspace.root,
        .timeout_ms = timeout_ms,
        .err = err,
        .resolution = "Confirm --zig-path points to an executable Zig binary and retry with a valid test target.",
    });
    defer result.deinit(allocator);
    const xml = junitXmlForCommand(allocator, list.items, result) catch return error.OutOfMemory;
    defer allocator.free(xml);
    var obj = std.json.ObjectMap.empty;
    var obj_owned = true;
    defer if (obj_owned) obj.deinit(allocator);
    obj.put(allocator, "kind", .{ .string = "zig_junit" }) catch return error.OutOfMemory;
    obj.put(allocator, "ok", .{ .bool = result.succeeded() }) catch return error.OutOfMemory;
    obj.put(allocator, "artifact_kind", .{ .string = junit_artifact_kind }) catch return error.OutOfMemory;
    obj.put(allocator, "junit_kind", .{ .string = "command_level" }) catch return error.OutOfMemory;
    obj.put(allocator, "tests", .{ .integer = 1 }) catch return error.OutOfMemory;
    obj.put(allocator, "failures", .{ .integer = if (result.succeeded()) 0 else 1 }) catch return error.OutOfMemory;
    obj.put(allocator, "parsing_basis", .{ .string = junit_basis }) catch return error.OutOfMemory;
    obj.put(allocator, "limitations", .{ .string = junit_limitations }) catch return error.OutOfMemory;
    obj.put(allocator, "raw_output_available", .{ .bool = true }) catch return error.OutOfMemory;
    obj.put(allocator, "junit_xml", .{ .string = xml }) catch return error.OutOfMemory;
    obj.put(allocator, "command", commandResultValue(allocator, "zig test", list.items, a.workspace.root, timeout_ms, result) catch return error.OutOfMemory) catch return error.OutOfMemory;
    obj_owned = false;
    return structured(allocator, .{ .object = obj });
}

/// Implements junit xml for command workflow logic using caller-owned inputs.
pub fn junitXmlForCommand(allocator: std.mem.Allocator, argv: []const []const u8, result: command.RunResult) ![]u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const command_text = try commandString(allocator, argv);
    defer allocator.free(command_text);
    const command_xml = try xmlEscape(allocator, command_text);
    defer allocator.free(command_xml);
    const basis_xml = try xmlEscape(allocator, junit_basis);
    defer allocator.free(basis_xml);
    const limitations_xml = try xmlEscape(allocator, junit_limitations);
    defer allocator.free(limitations_xml);
    const stdout_xml = try xmlEscape(allocator, result.stdout);
    defer allocator.free(stdout_xml);
    const stderr_xml = try xmlEscape(allocator, result.stderr);
    defer allocator.free(stderr_xml);
    const failure_body = if (result.stderr.len > 0) result.stderr else result.stdout;
    const failure_body_xml = try xmlEscape(allocator, failure_body);
    defer allocator.free(failure_body_xml);
    const failure_xml = if (result.succeeded())
        try allocator.dupe(u8, "")
    else
        try std.fmt.allocPrint(allocator, "<failure message=\"zig command failed\" type=\"command_failure\">{s}</failure>", .{failure_body_xml});
    defer allocator.free(failure_xml);
    return std.fmt.allocPrint(allocator,
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<testsuite name="zigars.zig_junit" tests="1" failures="{d}" errors="0" skipped="0">
        \\  <properties>
        \\    <property name="zigars.artifact_kind" value="{s}"/>
        \\    <property name="zigars.junit_kind" value="command_level"/>
        \\    <property name="zigars.raw_output_available" value="true"/>
        \\    <property name="zigars.command" value="{s}"/>
        \\    <property name="zigars.parsing_basis" value="{s}"/>
        \\    <property name="zigars.limitations" value="{s}"/>
        \\  </properties>
        \\  <testcase classname="zigars.command" name="{s}">
        \\    {s}
        \\  </testcase>
        \\  <system-out>{s}</system-out>
        \\  <system-err>{s}</system-err>
        \\</testsuite>
        \\
    , .{ if (result.succeeded()) @as(i32, 0) else @as(i32, 1), junit_artifact_kind, command_xml, basis_xml, limitations_xml, command_xml, failure_xml, stdout_xml, stderr_xml });
}

/// Executes the zig matrix check workflow and returns an allocator-owned structured result.
pub fn zigMatrixCheck(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    // Only toolchains configured at startup run: --zig-path plus each
    // --extra-zig-path. zig_paths may select among them; anything else is
    // refused before any command starts. Omitted, every configured toolchain runs.
    const extra_zig = a.context.tool_paths.extra_zig;
    var toolchains: std.ArrayList([]const u8) = .empty;
    defer toolchains.deinit(allocator);
    if (argString(args, "zig_paths")) |paths_text| {
        var requested = std.mem.tokenizeAny(u8, paths_text, ", \t\r\n");
        while (requested.next()) |zig_path| {
            if (!backend_paths.isConfiguredToolchain(a.config.zig_path, extra_zig, zig_path)) return support.invalidArgumentResult(
                allocator,
                "zig_matrix_check",
                "zig_paths",
                "Zig executables configured at server startup (--zig-path or --extra-zig-path)",
                zig_path,
                "zigars runs only Zig toolchains configured at server startup. Omit zig_paths to check every configured toolchain, or restart zigars with --extra-zig-path <path>.",
            );
            toolchains.append(allocator, zig_path) catch return error.OutOfMemory;
        }
    } else {
        toolchains.append(allocator, a.config.zig_path) catch return error.OutOfMemory;
        toolchains.appendSlice(allocator, extra_zig) catch return error.OutOfMemory;
    }
    var results = std.json.Array.init(allocator);
    var ok = true;
    var passed: i64 = 0;
    var failed: i64 = 0;
    const timeout_ms = toolTimeout(a, args);
    const raw_extra_args = argString(args, "args") orelse "";
    const extra = splitToolArgs(allocator, raw_extra_args) catch |err| return splitToolArgsErrorResult(allocator, "zig_matrix_check", "args", raw_extra_args, err);
    defer freeArgList(allocator, extra);
    if (build_flags.check(.build, extra)) |rejection| return support.zigArgumentRejectedResult(allocator, "zig_matrix_check", rejection);
    for (toolchains.items) |zig_path| {
        const argv = command.joinArgv(allocator, &.{ zig_path, "build", "test" }, extra) catch return error.OutOfMemory;
        defer allocator.free(argv);
        a.command_calls += 1;
        const run = support.runCommand(allocator, a, argv, timeout_ms) catch |err| {
            ok = false;
            failed += 1;
            results.append(matrixCommandErrorEntryValue(allocator, zig_path, argv, a.workspace.root, timeout_ms, err) catch return error.OutOfMemory) catch return error.OutOfMemory;
            continue;
        };
        defer run.deinit(allocator);
        if (run.succeeded()) {
            passed += 1;
        } else {
            ok = false;
            failed += 1;
        }
        results.append(matrixRunEntryValue(allocator, zig_path, argv, a.workspace.root, timeout_ms, run) catch return error.OutOfMemory) catch return error.OutOfMemory;
    }
    var obj = std.json.ObjectMap.empty;
    var obj_owned = true;
    defer if (obj_owned) obj.deinit(allocator);
    obj.put(allocator, "kind", .{ .string = "zig_matrix_check" }) catch return error.OutOfMemory;
    obj.put(allocator, "ok", .{ .bool = ok }) catch return error.OutOfMemory;
    obj.put(allocator, "artifact_kind", .{ .string = "zig_matrix_results" }) catch return error.OutOfMemory;
    obj.put(allocator, "entry_count", .{ .integer = passed + failed }) catch return error.OutOfMemory;
    obj.put(allocator, "passed", .{ .integer = passed }) catch return error.OutOfMemory;
    obj.put(allocator, "failed", .{ .integer = failed }) catch return error.OutOfMemory;
    obj.put(allocator, "parsing_basis", .{ .string = matrix_basis }) catch return error.OutOfMemory;
    obj.put(allocator, "limitations", .{ .string = matrix_limitations }) catch return error.OutOfMemory;
    obj.put(allocator, "raw_output_available", .{ .bool = true }) catch return error.OutOfMemory;
    obj.put(allocator, "results", .{ .array = results }) catch return error.OutOfMemory;
    obj_owned = false;
    return structured(allocator, .{ .object = obj });
}

/// Serializes matrix run entry fields into an allocator-owned JSON value; allocation failures propagate.
pub fn matrixRunEntryValue(allocator: std.mem.Allocator, zig_path: []const u8, argv: []const []const u8, cwd: []const u8, timeout_ms: i64, result: command.RunResult) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const insights = try compilerInsightsValue(allocator, result.stdout, result.stderr, argv);
    var item = std.json.ObjectMap.empty;
    var item_owned = true;
    defer if (item_owned) item.deinit(allocator);
    try item.put(allocator, "kind", .{ .string = "zig_matrix_entry" });
    try item.put(allocator, "zig", .{ .string = zig_path });
    try item.put(allocator, "ok", .{ .bool = result.succeeded() });
    try item.put(allocator, "command", .{ .string = try commandString(allocator, argv) });
    try item.put(allocator, "argv", try argvValue(allocator, argv));
    try item.put(allocator, "failure_summary", try failureSummaryValue(allocator, insights, result.succeeded(), argv));
    try item.put(allocator, "result", try commandResultValue(allocator, "zig build test", argv, cwd, timeout_ms, result));
    item_owned = false;
    return .{ .object = item };
}

/// Serializes matrix command error entry fields into an allocator-owned JSON value; allocation failures propagate.
pub fn matrixCommandErrorEntryValue(allocator: std.mem.Allocator, zig_path: []const u8, argv: []const []const u8, cwd: []const u8, timeout_ms: i64, err: anyerror) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var item = std.json.ObjectMap.empty;
    var item_owned = true;
    defer if (item_owned) item.deinit(allocator);
    try item.put(allocator, "kind", .{ .string = "zig_matrix_entry" });
    try item.put(allocator, "zig", .{ .string = zig_path });
    try item.put(allocator, "ok", .{ .bool = false });
    try item.put(allocator, "command", .{ .string = try commandString(allocator, argv) });
    try item.put(allocator, "argv", try argvValue(allocator, argv));
    try item.put(allocator, "error", .{ .string = @errorName(err) });
    try item.put(allocator, "error_kind", .{ .string = command.errorKind(err) });
    try item.put(allocator, "failure_summary", try commandErrorSummaryValue(allocator, err, argv));
    try item.put(allocator, "result", try commandErrorValue(allocator, "zig build test", argv, cwd, timeout_ms, err));
    item_owned = false;
    return .{ .object = item };
}

test "CI annotation parsing captures located unlocated and detail lines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var annotations = std.json.Array.init(allocator);
    const summary = try tryParseAnnotations(allocator, &annotations, "src/default.zig",
        \\src/main.zig:2:3: warning: unused local constant
        \\    const x = 1;
        \\    ^~~~~
        \\error: build failed
        \\note: rerun with --summary all
        \\
    );
    try std.testing.expectEqual(@as(i64, 5), summary.input_lines);
    try std.testing.expectEqual(@as(i64, 3), summary.annotation_count);
    try std.testing.expectEqual(@as(i64, 1), summary.located_diagnostics);
    try std.testing.expectEqual(@as(i64, 2), summary.unlocated_diagnostics);
    try std.testing.expectEqual(@as(i64, 2), summary.detail_lines);
    try std.testing.expectEqualStrings("medium", summary.confidence());

    const first = annotations.items[0].object;
    try std.testing.expectEqualStrings("src/main.zig", first.get("path").?.string);
    try std.testing.expectEqualStrings("warning", first.get("annotation_level").?.string);
    try std.testing.expectEqual(@as(usize, 2), first.get("details").?.array.items.len);
    const summary_value = (try annotationParseSummaryValue(allocator, summary)).object;
    try std.testing.expectEqualStrings("medium", summary_value.get("parser_confidence").?.string);

    try std.testing.expectEqualStrings("low", (AnnotationParseSummary{}).confidence());
    try std.testing.expectEqualStrings("high", (AnnotationParseSummary{ .annotation_count = 1, .located_diagnostics = 1 }).confidence());
    try std.testing.expectEqualStrings("low", (AnnotationParseSummary{ .annotation_count = 1, .unlocated_diagnostics = 1 }).confidence());
    try std.testing.expectEqualStrings("notice", annotationLevel("note"));
    try std.testing.expectEqualStrings("failure", annotationLevel("error"));
}
