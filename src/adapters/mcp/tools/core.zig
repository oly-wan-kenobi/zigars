//! Adapter layer for core Zig command tools (version, env, build, test, check,
//! translate-c, error explanation). Each handler projects MCP arguments onto an
//! app use case, then shapes the owned result or failure into a structured MCP
//! result. Logic lives in the app layer; this file stays a thin projection.
//! Command output is captured under a byte limit and surfaced with truncation
//! flags rather than rejected, so a result stays inspectable even when large.
const std = @import("std");
const shell_words = @import("../../../domain/shell_words.zig");
const command_timeouts = @import("../../../domain/command_timeouts.zig");
const mcp = @import("mcp");

const app_context = @import("../../../app/context.zig");
const app_errors = @import("../../../app/errors.zig");
const ports = @import("../../../app/ports.zig");
const compiler_output = @import("../../../domain/zig/compiler_output.zig");
const core_usecase = @import("../../../app/usecases/core/zig_commands.zig");
const mcp_errors = @import("../errors.zig");
const mcp_result = @import("../result.zig");

/// Protocol metadata value used when command output is shortened instead of rejected.
const output_limit_mode = "truncate_on_limit";

/// Handles MCP `zig_version` requests by delegating to app logic and shaping owned results/errors.
pub fn zigVersion(
    allocator: std.mem.Allocator,
    context: app_context.CoreCommandContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var outcome = core_usecase.version(allocator, context, .{
        .timeout_ms = toolTimeout(context, args),
    }) catch return error.OutOfMemory;
    defer outcome.deinit(allocator);

    return switch (outcome) {
        .ok => |*version_result| versionResult(allocator, version_result.*),
        .err => |failure| versionFailureResult(allocator, failure),
    };
}

/// Handles MCP `zig_env` requests by delegating to app logic and shaping owned results/errors.
pub fn zigEnv(
    allocator: std.mem.Allocator,
    context: app_context.CoreCommandContext,
    _: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var outcome = core_usecase.env(allocator, context, .{}) catch return error.OutOfMemory;
    defer outcome.deinit(allocator);
    return commandOutcomeResult(allocator, context, "zig_env", outcome);
}

/// Handles MCP `zig_targets` requests by delegating to app logic and shaping owned results/errors.
pub fn zigTargets(
    allocator: std.mem.Allocator,
    context: app_context.CoreCommandContext,
    _: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var outcome = core_usecase.targets(allocator, context, .{}) catch return error.OutOfMemory;
    defer outcome.deinit(allocator);
    return commandOutcomeResult(allocator, context, "zig_targets", outcome);
}

/// Handles MCP `zig_build` requests by delegating to app logic and shaping owned results/errors.
pub fn zigBuild(
    allocator: std.mem.Allocator,
    context: app_context.CoreCommandContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const raw_extra_args = argString(args, "args") orelse "";
    const extra = splitArgs(allocator, raw_extra_args) catch |err| return splitToolArgsError(allocator, "zig_build", "args", raw_extra_args, err);
    defer freeArgList(allocator, extra);
    var outcome = core_usecase.build(allocator, context, .{
        .extra_args = extra,
        .timeout_ms = toolTimeout(context, args),
    }) catch return error.OutOfMemory;
    defer outcome.deinit(allocator);
    return commandOutcomeResult(allocator, context, "zig_build", outcome);
}

/// Handles MCP `zig_test` requests by delegating to app logic and shaping owned results/errors.
pub fn zigTest(
    allocator: std.mem.Allocator,
    context: app_context.CoreCommandContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const raw_extra_args = argString(args, "args") orelse "";
    const extra = splitArgs(allocator, raw_extra_args) catch |err| return splitToolArgsError(allocator, "zig_test", "args", raw_extra_args, err);
    defer freeArgList(allocator, extra);
    var outcome = core_usecase.testCommand(allocator, context, .{
        .file = argString(args, "file"),
        .filter = argString(args, "filter"),
        .extra_args = extra,
        .timeout_ms = toolTimeout(context, args),
    }) catch return error.OutOfMemory;
    defer outcome.deinit(allocator);
    return commandOutcomeResult(allocator, context, "zig_test", outcome);
}

/// Handles MCP `zig_check` requests by delegating to app logic and shaping owned results/errors.
pub fn zigCheck(
    allocator: std.mem.Allocator,
    context: app_context.CoreCommandContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    return zigCheckWithFields(allocator, context, args, &.{});
}

/// A field added to a completed command's structured result.
pub const ExtraField = struct { name: []const u8, value: std.json.Value };

/// `zig_check` run on another tool's behalf: the same `zig ast-check` run and
/// result, with `extra` added to the result of a run that completed (whether
/// or not it found errors). Argument, sandbox and spawn failures are the plain
/// `zig_check` errors.
pub fn zigCheckWithFields(
    allocator: std.mem.Allocator,
    context: app_context.CoreCommandContext,
    args: ?std.json.Value,
    extra: []const ExtraField,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const file = argString(args, "file") orelse return mcp_errors.missingArgument(allocator, "zig_check", "file", "workspace-relative Zig source path");
    var outcome = core_usecase.check(allocator, context, .{
        .file = file,
        .timeout_ms = toolTimeout(context, args),
    }) catch return error.OutOfMemory;
    defer outcome.deinit(allocator);
    return commandOutcomeResultWithFields(allocator, context, "zig_check", outcome, extra);
}

/// Handles MCP `zig_compile_error_index` requests by delegating to app logic and shaping owned results/errors.
pub fn zigCompileErrorIndex(
    allocator: std.mem.Allocator,
    context: app_context.CoreCommandContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    if (argString(args, "text")) |raw_text| {
        // Explicit text input bypasses command execution and indexes the
        // caller-provided compiler output directly.
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const value = compilerErrorIndexValue(arena.allocator(), raw_text, "", &.{context.tool_paths.zig}) catch return error.OutOfMemory;
        return mcp_result.structured(allocator, value);
    }
    const raw_extra_args = argString(args, "args") orelse "";
    const extra = splitArgs(allocator, raw_extra_args) catch |err| return splitToolArgsError(allocator, "zig_compile_error_index", "args", raw_extra_args, err);
    defer freeArgList(allocator, extra);
    var outcome = core_usecase.explainCommand(allocator, context, .{
        .command = argString(args, "command"),
        .file = argString(args, "file"),
        .extra_args = extra,
        .timeout_ms = toolTimeout(context, args),
    }, "zig compile error index") catch return error.OutOfMemory;
    defer outcome.deinit(allocator);

    const explain = switch (outcome) {
        .ok => |*value| value,
        .err => |failure| return explainFailureResult(allocator, context, "zig_compile_error_index", failure, "compile_error_index", "confirm --zig-path is executable or pass captured compiler output as text"),
    };
    const run = &explain.command;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var obj = std.json.ObjectMap.empty;
    try obj.put(scratch, "ok", .{ .bool = commandOk(run.result) });
    try obj.put(scratch, "command", try commandResultValue(scratch, run.*));
    try obj.put(scratch, "index", try compilerErrorIndexValue(scratch, run.result.stderr, run.result.stdout, run.argv.items));
    return mcp_result.structured(allocator, .{ .object = obj });
}

/// Parses compiler stderr/stdout into diagnostics, then regroups findings by
/// source path so consumers can render file-local error summaries without
/// reparsing the full finding list. `argv` only seeds rerun-command hints.
/// Returns a JSON value owned by `allocator` (callers pass a scratch arena).
pub fn compilerErrorIndexValue(allocator: std.mem.Allocator, stderr: []const u8, stdout: []const u8, argv: []const []const u8) !std.json.Value {
    const insights = try compilerInsightsValue(allocator, stdout, stderr, argv);
    const insights_obj = switch (insights) {
        .object => |o| o,
        else => return insights,
    };
    var files = std.json.Array.init(allocator);
    const findings = switch (insights_obj.get("findings") orelse .null) {
        .array => |a| a,
        else => std.json.Array.init(allocator),
    };
    for (findings.items) |finding| {
        const finding_obj = switch (finding) {
            .object => |o| o,
            else => continue,
        };
        const path = switch (finding_obj.get("path") orelse .null) {
            .string => |s| s,
            else => "(unlocated)",
        };
        var found_index: ?usize = null;
        for (files.items, 0..) |file_value, index| {
            const file_obj = switch (file_value) {
                .object => |o| o,
                else => continue,
            };
            const existing = switch (file_obj.get("path") orelse .null) {
                .string => |s| s,
                else => continue,
            };
            if (std.mem.eql(u8, existing, path)) {
                found_index = index;
                break;
            }
        }
        if (found_index) |index| {
            // Rebuild the object map entry after mutating nested findings.
            var file_obj = files.items[index].object;
            var file_findings = file_obj.get("findings").?.array;
            try file_findings.append(finding);
            try file_obj.put(allocator, "findings", .{ .array = file_findings });
            try file_obj.put(allocator, "count", .{ .integer = @intCast(file_findings.items.len) });
            files.items[index] = .{ .object = file_obj };
        } else {
            var file_findings = std.json.Array.init(allocator);
            try file_findings.append(finding);
            var file_obj = std.json.ObjectMap.empty;
            try file_obj.put(allocator, "path", try ownedString(allocator, path));
            try file_obj.put(allocator, "count", .{ .integer = 1 });
            try file_obj.put(allocator, "findings", .{ .array = file_findings });
            try files.append(.{ .object = file_obj });
        }
    }

    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zig_compile_error_index" });
    try obj.put(allocator, "summary", insights);
    try obj.put(allocator, "files", .{ .array = files });
    try obj.put(allocator, "file_count", .{ .integer = @intCast(files.items.len) });
    return .{ .object = obj };
}

/// Handles MCP `zig_explain_errors` requests by delegating to app logic and shaping owned results/errors.
pub fn zigExplainErrors(
    allocator: std.mem.Allocator,
    context: app_context.CoreCommandContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const raw_extra_args = argString(args, "args") orelse "";
    const extra = splitArgs(allocator, raw_extra_args) catch |err| return splitToolArgsError(allocator, "zig_explain_errors", "args", raw_extra_args, err);
    defer freeArgList(allocator, extra);
    var outcome = core_usecase.explainCommand(allocator, context, .{
        .command = argString(args, "command"),
        .file = argString(args, "file"),
        .extra_args = extra,
        .timeout_ms = toolTimeout(context, args),
    }, "zig explain errors") catch return error.OutOfMemory;
    defer outcome.deinit(allocator);
    const explain = switch (outcome) {
        .ok => |*value| value,
        .err => |failure| return explainFailureResult(allocator, context, "zig_explain_errors", failure, "explain_errors", "confirm --zig-path is executable or narrow the command arguments"),
    };
    const run = &explain.command;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const command_value = commandResultValue(scratch, run.*) catch return error.OutOfMemory;
    var obj = std.json.ObjectMap.empty;
    try obj.put(scratch, "mode", .{ .string = explain.mode });
    try obj.put(scratch, "ok", .{ .bool = commandOk(run.result) });
    if (command_value == .object) {
        if (command_value.object.get("diagnostics")) |diagnostics| {
            try obj.put(scratch, "diagnostics", diagnostics);
        }
    }
    try obj.put(scratch, "command", command_value);
    return mcp_result.structured(allocator, .{ .object = obj });
}

/// Handles MCP `zig_translate_c` requests by delegating to app logic and shaping owned results/errors.
pub fn zigTranslateC(
    allocator: std.mem.Allocator,
    context: app_context.CoreCommandContext,
    args: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const file = argString(args, "file") orelse return mcp_errors.missingArgument(allocator, "zig_translate_c", "file", "workspace-relative C source path");
    const raw_extra_args = argString(args, "args") orelse "";
    const extra = splitArgs(allocator, raw_extra_args) catch |err| return splitToolArgsError(allocator, "zig_translate_c", "args", raw_extra_args, err);
    defer freeArgList(allocator, extra);
    var outcome = core_usecase.translateC(allocator, context, .{
        .file = file,
        .extra_args = extra,
        .timeout_ms = toolTimeout(context, args),
    }) catch return error.OutOfMemory;
    defer outcome.deinit(allocator);
    return commandOutcomeResult(allocator, context, "zig_translate_c", outcome);
}

/// Returns the MCP tool result for version.
fn versionResult(allocator: std.mem.Allocator, result: core_usecase.VersionResult) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    var obj = std.json.ObjectMap.empty;
    try obj.put(scratch, "zig", .{ .string = std.mem.trim(u8, result.zig.result.stdout, " \t\r\n") });
    try obj.put(scratch, "zig_ok", .{ .bool = commandOk(result.zig.result) });
    if (result.zls) |zls_run| {
        try obj.put(scratch, "zls", .{ .string = std.mem.trim(u8, zls_run.result.stdout, " \t\r\n") });
        try obj.put(scratch, "zls_ok", .{ .bool = commandOk(zls_run.result) });
    } else {
        try obj.put(scratch, "zls", .{ .string = "unavailable" });
        try obj.put(scratch, "zls_ok", .{ .bool = false });
    }
    try obj.put(scratch, "zls_status", .{ .string = result.zls_status });
    return mcp_result.structured(allocator, .{ .object = obj });
}

/// Returns the MCP tool result for version failure.
fn versionFailureResult(allocator: std.mem.Allocator, failure: core_usecase.Failure) mcp.tools.ToolError!mcp.tools.ToolResult {
    return switch (failure) {
        .command_run => |command_failure| backendErrorResult(allocator, "zig", "version", command_failure.err, "confirm --zig-path points to an executable Zig 0.17.x or 0.16.x binary (Zig 0.17.1 recommended)"),
        .argument => |app_error| appArgumentErrorResult(allocator, "zig_version", app_error),
        .zig_argument => |rejection| mcp_errors.zigArgumentRejected(allocator, "zig_version", rejection),
        .workspace_path => |workspace_failure| mcp_errors.workspacePath(allocator, "zig_version", workspace_failure.path, "", workspace_failure.err),
    };
}

/// Returns the MCP tool result for command outcome.
fn commandOutcomeResult(
    allocator: std.mem.Allocator,
    context: app_context.CoreCommandContext,
    tool_name: []const u8,
    outcome: core_usecase.CommandOutcome,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    return commandOutcomeResultWithFields(allocator, context, tool_name, outcome, &.{});
}

/// `commandOutcomeResult`, with `extra` added to a completed run's result.
fn commandOutcomeResultWithFields(
    allocator: std.mem.Allocator,
    context: app_context.CoreCommandContext,
    tool_name: []const u8,
    outcome: core_usecase.CommandOutcome,
    extra: []const ExtraField,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return switch (outcome) {
        .ok => |run| blk: {
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const scratch = arena.allocator();
            var value = commandResultValue(scratch, run) catch return error.OutOfMemory;
            for (extra) |field| value.object.put(scratch, field.name, field.value) catch return error.OutOfMemory;
            break :blk mcp_result.structured(allocator, value);
        },
        .err => |failure| commandFailureResult(allocator, context, tool_name, failure),
    };
}

/// Returns the MCP tool result for explain failure.
fn explainFailureResult(
    allocator: std.mem.Allocator,
    context: app_context.CoreCommandContext,
    tool_name: []const u8,
    failure: core_usecase.Failure,
    operation: []const u8,
    resolution: []const u8,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return switch (failure) {
        .command_run => |command_failure| backendErrorResult(allocator, "zig", operation, command_failure.err, resolution),
        .workspace_path => |workspace_failure| mcp_errors.workspacePath(allocator, tool_name, workspace_failure.path, context.workspace.root, workspace_failure.err),
        else => commandFailureResult(allocator, context, tool_name, failure),
    };
}

/// Returns the MCP tool result for command failure.
fn commandFailureResult(
    allocator: std.mem.Allocator,
    context: app_context.CoreCommandContext,
    tool_name: []const u8,
    failure: core_usecase.Failure,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return switch (failure) {
        .argument => |app_error| appArgumentErrorResult(allocator, tool_name, app_error),
        .zig_argument => |rejection| mcp_errors.zigArgumentRejected(allocator, tool_name, rejection),
        .workspace_path => |workspace_failure| mcp_errors.workspacePath(allocator, tool_name, workspace_failure.path, context.workspace.root, workspace_failure.err),
        .command_run => |command_failure| blk: {
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const value = commandErrorValue(arena.allocator(), command_failure) catch return error.OutOfMemory;
            break :blk mcp_result.structured(allocator, value);
        },
    };
}

/// Returns the MCP tool result for app argument error.
fn appArgumentErrorResult(allocator: std.mem.Allocator, tool_name: []const u8, app_error: app_errors.AppError) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const field = app_error.field orelse "argument";
    const expected = app_error.expected orelse "valid argument";
    if (std.mem.eql(u8, app_error.code, "missing_required_argument")) {
        return mcp_errors.missingArgument(allocator, tool_name, field, expected);
    }
    return mcp_errors.invalidArgument(
        allocator,
        tool_name,
        field,
        expected,
        app_error.actual orelse "",
        app_error.resolution,
    );
}

/// Returns an allocator-owned JSON value for command result.
fn commandResultValue(allocator: std.mem.Allocator, run: core_usecase.CommandRun) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    const term = run.result.effectiveTerm();
    const ok = !term.failed() and !run.result.timed_out;
    try obj.put(allocator, "kind", .{ .string = "command" });
    try obj.put(allocator, "title", .{ .string = run.title });
    try obj.put(allocator, "ok", .{ .bool = ok });
    try obj.put(allocator, "cwd", .{ .string = run.cwd });
    try obj.put(allocator, "argv", try argvValue(allocator, run.argv.items));
    try obj.put(allocator, "timeout_ms", .{ .integer = run.timeout_ms });
    try obj.put(allocator, "duration_ms", .{ .integer = @intCast(run.result.duration_ms) });
    try obj.put(allocator, "term", try commandTermValue(allocator, term));
    const stdout = try safeTextAlloc(allocator, run.result.stdout);
    const stderr = try safeTextAlloc(allocator, run.result.stderr);
    try putStreamFields(allocator, &obj, "stdout", stdout);
    try putStreamFields(allocator, &obj, "stderr", stderr);
    try obj.put(allocator, "stdout_truncated", .{ .bool = run.result.stdout_truncated });
    try obj.put(allocator, "stderr_truncated", .{ .bool = run.result.stderr_truncated });
    try obj.put(allocator, "stdout_limit", .{ .integer = @intCast(run.stdout_limit) });
    try obj.put(allocator, "stderr_limit", .{ .integer = @intCast(run.stderr_limit) });
    try obj.put(allocator, "output_limit_mode", .{ .string = output_limit_mode });
    try obj.put(allocator, "output_limit_exceeded", .{ .bool = run.result.stdout_truncated or run.result.stderr_truncated });
    if (run.result.stdout_truncated or run.result.stderr_truncated) {
        try obj.put(allocator, "note", .{ .string = "Command output exceeded zigars' capture limit. zigars returned the captured prefix and marked the truncated stream so the result remains inspectable." });
    }
    const insights = try compilerInsightsValue(allocator, stdout.text, stderr.text, run.argv.items);
    try obj.put(allocator, "diagnostics", insights);
    try obj.put(allocator, "failure_summary", try failureSummaryValue(allocator, insights, ok, run.argv.items));
    return .{ .object = obj };
}

/// Returns an allocator-owned JSON value for command error.
fn commandErrorValue(allocator: std.mem.Allocator, failure: core_usecase.CommandRunFailure) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "command_error" });
    try obj.put(allocator, "title", .{ .string = failure.title });
    try obj.put(allocator, "ok", .{ .bool = false });
    try obj.put(allocator, "cwd", .{ .string = failure.cwd });
    try obj.put(allocator, "argv", try argvValue(allocator, failure.argv.items));
    try obj.put(allocator, "timeout_ms", .{ .integer = failure.timeout_ms });
    try obj.put(allocator, "error", .{ .string = @errorName(failure.err) });
    try obj.put(allocator, "error_kind", .{ .string = portErrorKind(failure.err) });
    try obj.put(allocator, "stdout_limit", .{ .integer = core_usecase.command_output_limit });
    try obj.put(allocator, "stderr_limit", .{ .integer = core_usecase.command_output_limit });
    try obj.put(allocator, "output_limit_mode", .{ .string = output_limit_mode });
    try obj.put(allocator, "output_limit_exceeded", .{ .bool = isOutputLimitError(failure.err) });
    try obj.put(allocator, "stdout_truncated", .{ .bool = false });
    try obj.put(allocator, "stderr_truncated", .{ .bool = false });
    if (isOutputLimitError(failure.err)) {
        try obj.put(allocator, "note", .{ .string = "Command output exceeded zigars' capture limit before zigars could retain a bounded prefix. Narrow the command or run it directly when full output is needed." });
    }
    try obj.put(allocator, "failure_summary", try commandErrorSummaryValue(allocator, failure.err, failure.argv.items));
    return .{ .object = obj };
}

/// Returns the MCP tool result for backend error.
fn backendErrorResult(allocator: std.mem.Allocator, backend_name: []const u8, operation: []const u8, err: anyerror, resolution: []const u8) mcp.tools.ToolError!mcp.tools.ToolResult {
    // A call the client cancelled is not a backend fault: no fixing advice.
    if (err == error.Cancelled) return mcp_result.cancelled(allocator, backend_name, operation);
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(scratch);
    try obj.put(scratch, "kind", .{ .string = "backend_error" });
    try obj.put(scratch, "ok", .{ .bool = false });
    try obj.put(scratch, "backend", .{ .string = backend_name });
    try obj.put(scratch, "operation", .{ .string = operation });
    try obj.put(scratch, "error", .{ .string = @errorName(err) });
    try obj.put(scratch, "error_kind", .{ .string = backendErrorKind(err) });
    try obj.put(scratch, "resolution", .{ .string = resolution });
    return mcp_result.structured(allocator, .{ .object = obj });
}

/// Returns an allocator-owned JSON value for compiler insights.
fn compilerInsightsValue(allocator: std.mem.Allocator, stdout: []const u8, stderr: []const u8, argv: []const []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var findings = std.json.Array.init(allocator);
    var error_count: i64 = 0;
    var warning_count: i64 = 0;
    var note_count: i64 = 0;
    var primary: ?CompilerLine = null;

    try collectCompilerLines(allocator, &findings, stderr, &primary, &error_count, &warning_count, &note_count);
    try collectCompilerLines(allocator, &findings, stdout, &primary, &error_count, &warning_count, &note_count);
    var summary_lines = std.json.Array.init(allocator);
    try collectSummaryLines(allocator, &summary_lines, stderr);
    try collectSummaryLines(allocator, &summary_lines, stdout);

    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "finding_count", .{ .integer = @intCast(findings.items.len) });
    try obj.put(allocator, "error_count", .{ .integer = error_count });
    try obj.put(allocator, "warning_count", .{ .integer = warning_count });
    try obj.put(allocator, "note_count", .{ .integer = note_count });
    try obj.put(allocator, "findings", .{ .array = findings });
    try obj.put(allocator, "summary_lines", .{ .array = summary_lines });
    if (primary) |p| {
        try obj.put(allocator, "primary", try compilerLineValue(allocator, p));
        try obj.put(allocator, "category", .{ .string = compiler_output.classifyDiagnosticMessage(p.message) });
        try obj.put(allocator, "next_command", try compilerNextCommand(allocator, p, argv));
        try obj.put(allocator, "narrow_command", try compilerNarrowCommand(allocator, p, argv));
        try obj.put(allocator, "next_actions", try compilerNextActions(allocator, p, note_count));
    } else {
        try obj.put(allocator, "primary", .null);
        try obj.put(allocator, "category", .{ .string = "none" });
        try obj.put(allocator, "next_command", .null);
        try obj.put(allocator, "narrow_command", .null);
        try obj.put(allocator, "next_actions", .{ .array = std.json.Array.init(allocator) });
    }
    return .{ .object = obj };
}

/// Collects the compiler's closing summary lines (`error: 3 compilation
/// errors`, `error: the following command failed ...`). They are kept as text
/// and are not findings: each restates diagnostics already counted.
fn collectSummaryLines(allocator: std.mem.Allocator, summary_lines: *std.json.Array, text_value: []const u8) !void {
    var lines = std.mem.splitScalar(u8, text_value, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, "\r");
        if (compiler_output.isSummaryLine(line)) try summary_lines.append(try ownedString(allocator, line));
    }
}

const CompilerLine = compiler_output.CompilerLine;

/// Collects compiler lines into the caller-provided output list.
fn collectCompilerLines(
    allocator: std.mem.Allocator,
    findings: *std.json.Array,
    text_value: []const u8,
    primary: *?CompilerLine,
    error_count: *i64,
    warning_count: *i64,
    note_count: *i64,
) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var lines = std.mem.splitScalar(u8, text_value, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, "\r");
        const parsed = compiler_output.parseCompilerLine(line) orelse continue;
        if (std.mem.eql(u8, parsed.severity, "error")) {
            error_count.* += 1;
            if (primary.* == null) primary.* = parsed;
        } else if (std.mem.eql(u8, parsed.severity, "warning")) {
            warning_count.* += 1;
            if (primary.* == null) primary.* = parsed;
        } else if (std.mem.eql(u8, parsed.severity, "note")) {
            note_count.* += 1;
        }
        try findings.append(try compilerLineValue(allocator, parsed));
    }
}

/// Returns an allocator-owned JSON value for compiler line.
fn compilerLineValue(allocator: std.mem.Allocator, parsed: CompilerLine) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "severity", .{ .string = parsed.severity });
    try obj.put(allocator, "message", try ownedString(allocator, parsed.message));
    try obj.put(allocator, "raw", try ownedString(allocator, parsed.raw));
    if (parsed.path) |path| {
        try obj.put(allocator, "path", try ownedString(allocator, path));
    } else {
        try obj.put(allocator, "path", .null);
    }
    if (parsed.line) |line_no| {
        try obj.put(allocator, "line", .{ .integer = line_no });
    } else {
        try obj.put(allocator, "line", .null);
    }
    if (parsed.column) |col_no| {
        try obj.put(allocator, "column", .{ .integer = col_no });
    } else {
        try obj.put(allocator, "column", .null);
    }
    return .{ .object = obj };
}

/// The command that reproduces the diagnostics: the original argv, one shell
/// word per argument, whatever the primary diagnostic is. A guessed
/// single-file command is not a rerun: `zig ast-check` passes on a type error
/// and `zig test <file>` cannot see the build graph's modules or its filter.
fn compilerNextCommand(allocator: std.mem.Allocator, primary: CompilerLine, argv: []const []const u8) !std.json.Value {
    _ = primary;
    if (argv.len == 0) return .null;
    return .{ .string = try commandString(allocator, argv) };
}

/// A narrower follow-up than the original command, or null. Offered only when
/// it reports the primary diagnostic by itself: `zig ast-check <file>` for a
/// parser or AstGen error in a `.zig` file (see
/// `compiler_output.astCheckReproduces`). Never offered for anything semantic
/// analysis found, and not when the original command was already `ast-check`.
fn compilerNarrowCommand(allocator: std.mem.Allocator, primary: CompilerLine, argv: []const []const u8) !std.json.Value {
    const path = primary.path orelse return .null;
    if (path.len == 0 or !std.mem.endsWith(u8, path, ".zig")) return .null;
    if (!std.mem.eql(u8, primary.severity, "error")) return .null;
    if (!compiler_output.astCheckReproduces(primary.message)) return .null;
    if (argvContains(argv, "ast-check")) return .null;
    const zig = if (argv.len > 0) argv[0] else "zig";
    return .{ .string = try shell_words.toolPathCommand(allocator, zig, "ast-check", path) };
}

/// Builds follow-up action hints for compiler diagnostic summaries.
fn compilerNextActions(allocator: std.mem.Allocator, primary: CompilerLine, note_count: i64) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var actions = std.json.Array.init(allocator);
    if (primary.path) |path| {
        if (primary.line) |line_no| {
            if (primary.column) |col_no| {
                try actions.append(.{ .string = try std.fmt.allocPrint(allocator, "Open {s}:{d}:{d} and address the primary {s}: {s}", .{ path, line_no, col_no, primary.severity, primary.message }) });
            } else {
                try actions.append(.{ .string = try std.fmt.allocPrint(allocator, "Open {s}:{d} and address the primary {s}: {s}", .{ path, line_no, primary.severity, primary.message }) });
            }
        } else {
            try actions.append(.{ .string = try std.fmt.allocPrint(allocator, "Inspect {s} and address the primary {s}: {s}", .{ path, primary.severity, primary.message }) });
        }
    } else {
        try actions.append(.{ .string = try std.fmt.allocPrint(allocator, "Address the primary {s}: {s}", .{ primary.severity, primary.message }) });
    }
    if (note_count > 0) {
        try actions.append(try ownedString(allocator, "Review compiler note entries before editing; Zig often puts the fix-relevant type or declaration context there."));
    }
    if (std.mem.eql(u8, compiler_output.classifyDiagnosticMessage(primary.message), "missing_file_or_import")) {
        try actions.append(try ownedString(allocator, "Run zig_imports with mode=resolve for the failing @import name, then check build.zig addImport and build.zig.zon dependency wiring."));
    }
    try actions.append(try ownedString(allocator, "Rerun the next_command after the focused edit; it is the command that produced these diagnostics."));
    return .{ .array = actions };
}

/// Returns an allocator-owned JSON value for failure summary.
fn failureSummaryValue(allocator: std.mem.Allocator, insights: std.json.Value, ok: bool, argv: []const []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "ok", .{ .bool = ok });
    const insights_obj = switch (insights) {
        .object => |o| o,
        else => {
            try obj.put(allocator, "primary", .null);
            return .{ .object = obj };
        },
    };
    const primary = insights_obj.get("primary") orelse .null;
    try obj.put(allocator, "primary", primary);
    try obj.put(allocator, "error_class", .{ .string = compiler_output.failureClass(categoryOf(insights_obj), ok, argvContains(argv, "test")) });
    // The rerun is the command that failed, argument for argument. It does not
    // depend on a diagnostic having been parsed: a failing test run has none.
    try obj.put(allocator, "rerun_command", if (ok or argv.len == 0) .null else .{ .string = try commandString(allocator, argv) });
    try obj.put(allocator, "narrow_command", insights_obj.get("narrow_command") orelse .null);
    var suggested = std.json.Array.init(allocator);
    if (!ok) {
        try suggested.append(try ownedString(allocator, "zig_compile_error_index"));
        if (argvContains(argv, "test")) try suggested.append(try ownedString(allocator, "zig_test_failure_triage"));
        try suggested.append(try ownedString(allocator, "zigars_failure_fusion"));
        try suggested.append(try ownedString(allocator, "zigars_impact"));
    }
    try obj.put(allocator, "suggested_tools", .{ .array = suggested });
    try obj.put(allocator, "likely_scope", try likelyFailureScopeValue(allocator, primary));
    return .{ .object = obj };
}

/// Returns an allocator-owned JSON value for command error summary.
fn commandErrorSummaryValue(allocator: std.mem.Allocator, err: ports.PortError, argv: []const []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "ok", .{ .bool = false });
    try obj.put(allocator, "primary", .null);
    try obj.put(allocator, "error_class", .{ .string = portErrorKind(err) });
    try obj.put(allocator, "rerun_command", .{ .string = try commandString(allocator, argv) });
    var suggested = std.json.Array.init(allocator);
    try suggested.append(try ownedString(allocator, "zigars_doctor"));
    try suggested.append(try ownedString(allocator, "zigars_context_pack"));
    try obj.put(allocator, "suggested_tools", .{ .array = suggested });
    try obj.put(allocator, "likely_scope", .{ .string = if (isTimeoutError(err)) "command_timeout" else "tool_or_backend_configuration" });
    return .{ .object = obj };
}

/// Returns an allocator-owned JSON value for likely failure scope.
fn likelyFailureScopeValue(allocator: std.mem.Allocator, primary: std.json.Value) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const primary_obj = switch (primary) {
        .object => |o| o,
        else => return .{ .string = "none" },
    };
    const path = switch (primary_obj.get("path") orelse .null) {
        .string => |s| s,
        else => return .{ .string = "workspace_or_build" },
    };
    if (std.mem.eql(u8, path, "build.zig") or std.mem.eql(u8, path, "build.zig.zon")) return .{ .string = "build_configuration" };
    if (std.mem.endsWith(u8, path, ".zig")) return .{ .string = "source_file" };
    return .{ .string = try std.fmt.allocPrint(allocator, "path:{s}", .{path}) };
}

/// Returns an allocator-owned JSON value for command term.
fn commandTermValue(allocator: std.mem.Allocator, term: ports.CommandTerm) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    switch (term) {
        .exited => |code| {
            try obj.put(allocator, "kind", .{ .string = "exited" });
            try obj.put(allocator, "code", .{ .integer = @intCast(code) });
        },
        .signal => try obj.put(allocator, "kind", .{ .string = "signal" }),
        .stopped => try obj.put(allocator, "kind", .{ .string = "stopped" }),
        .unknown => try obj.put(allocator, "kind", .{ .string = "unknown" }),
    }
    return .{ .object = obj };
}

/// Copies command output into JSON-safe text: valid UTF-8 is duped as-is,
/// otherwise invalid sequences are replaced with U+FFFD and the result is
/// flagged invalid_utf8 with a "utf-8-lossy" encoding. Text owned by `allocator`.
fn safeTextAlloc(allocator: std.mem.Allocator, bytes: []const u8) !struct {
    // Keep this logic centralized so callers observe one consistent behavior path.
    text: []const u8,
    invalid_utf8: bool,
    encoding: []const u8,
    byte_count: usize,
} {
    if (std.unicode.utf8ValidateSlice(bytes)) {
        return .{
            .text = try allocator.dupe(u8, bytes),
            .invalid_utf8 = false,
            .encoding = "utf-8",
            .byte_count = bytes.len,
        };
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var index: usize = 0;
    while (index < bytes.len) {
        const len = std.unicode.utf8ByteSequenceLength(bytes[index]) catch {
            try out.appendSlice(allocator, &std.unicode.replacement_character_utf8);
            index += 1;
            continue;
        };
        if (index + len <= bytes.len and std.unicode.utf8ValidateSlice(bytes[index .. index + len])) {
            try out.appendSlice(allocator, bytes[index .. index + len]);
            index += len;
        } else {
            try out.appendSlice(allocator, &std.unicode.replacement_character_utf8);
            index += 1;
        }
    }

    return .{
        .text = try out.toOwnedSlice(allocator),
        .invalid_utf8 = true,
        .encoding = "utf-8-lossy",
        .byte_count = bytes.len,
    };
}

/// Adds captured stdout/stderr metadata to a command result object.
fn putStreamFields(allocator: std.mem.Allocator, obj: *std.json.ObjectMap, name: []const u8, safe: anytype) !void {
    try obj.put(allocator, name, .{ .string = safe.text });
    try obj.put(allocator, try std.fmt.allocPrint(allocator, "{s}_invalid_utf8", .{name}), .{ .bool = safe.invalid_utf8 });
    try obj.put(allocator, try std.fmt.allocPrint(allocator, "{s}_encoding", .{name}), .{ .string = safe.encoding });
    try obj.put(allocator, try std.fmt.allocPrint(allocator, "{s}_byte_count", .{name}), .{ .integer = @intCast(safe.byte_count) });
}

/// Builds a JSON string array from an argv slice; result owned by `allocator`.
fn argvValue(allocator: std.mem.Allocator, argv: []const []const u8) !std.json.Value {
    var array = std.json.Array.init(allocator);
    errdefer array.deinit();
    for (argv) |arg| try array.append(.{ .string = arg });
    return .{ .array = array };
}

/// Copies text into an allocator-owned JSON string value.
fn ownedString(allocator: std.mem.Allocator, value: []const u8) !std.json.Value {
    return .{ .string = try allocator.dupe(u8, value) };
}

/// Joins command argv into a display string for structured command output.
fn commandString(allocator: std.mem.Allocator, argv: []const []const u8) ![]u8 {
    return shell_words.joinArgv(allocator, argv);
}

/// The insights' diagnostic category, when it is a string.
fn categoryOf(insights_obj: std.json.ObjectMap) ?[]const u8 {
    const value = insights_obj.get("category") orelse return null;
    return if (value == .string) value.string else null;
}

/// Returns true when argv contains an exact `needle` token (e.g. "test").
fn argvContains(argv: []const []const u8, needle: []const u8) bool {
    for (argv) |arg| {
        if (std.mem.eql(u8, arg, needle)) return true;
    }
    return false;
}

/// Tokenizes a shell-style argument string into an owned argv slice, honoring
/// single/double quotes and backslash escapes. Returns error.InvalidArguments
/// on a dangling escape or unterminated quote so the caller can surface an
/// actionable argument error. Caller frees the slice via freeArgList.
fn splitArgs(allocator: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var list: std.ArrayList([]const u8) = .empty;
    var current: std.ArrayList(u8) = .empty;
    errdefer {
        for (list.items) |arg| allocator.free(arg);
        list.deinit(allocator);
        current.deinit(allocator);
    }

    var quote: ?u8 = null;
    var escaping = false;
    var in_token = false;
    for (text) |c| {
        if (escaping) {
            try current.append(allocator, c);
            in_token = true;
            escaping = false;
            continue;
        }
        if (c == '\\') {
            escaping = true;
            in_token = true;
            continue;
        }
        if (quote) |q| {
            if (c == q) {
                quote = null;
            } else {
                try current.append(allocator, c);
            }
            in_token = true;
            continue;
        }
        switch (c) {
            '\'', '"' => {
                quote = c;
                in_token = true;
            },
            ' ', '\t', '\r', '\n' => {
                if (in_token) {
                    try finishArg(allocator, &list, &current);
                    in_token = false;
                }
            },
            else => {
                try current.append(allocator, c);
                in_token = true;
            },
        }
    }
    if (escaping or quote != null) return error.InvalidArguments;
    if (in_token) try finishArg(allocator, &list, &current);
    return list.toOwnedSlice(allocator);
}

/// Flushes the in-progress token buffer as one owned argv entry and resets it.
fn finishArg(allocator: std.mem.Allocator, list: *std.ArrayList([]const u8), current: *std.ArrayList(u8)) !void {
    const arg = try current.toOwnedSlice(allocator);
    errdefer allocator.free(arg);
    try list.append(allocator, arg);
}

/// Frees argv strings allocated while splitting command arguments.
fn freeArgList(allocator: std.mem.Allocator, args: []const []const u8) void {
    for (args) |arg| allocator.free(arg);
    allocator.free(args);
}

/// Maps split tool args error failures to structured MCP errors.
fn splitToolArgsError(allocator: std.mem.Allocator, tool_name: []const u8, field: []const u8, actual: []const u8, err: anyerror) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Preserve a single error-shaping path so callers receive consistent metadata.
    return switch (err) {
        error.InvalidArguments => mcp_errors.invalidArgument(
            allocator,
            tool_name,
            field,
            "shell-style argument string",
            actual,
            "Quote arguments the same way you would in a shell command, or omit the field when no extra arguments are needed.",
        ),
        error.OutOfMemory => error.OutOfMemory,
        else => mcp_errors.fromError(allocator, .{
            .tool = tool_name,
            .operation = "parse_arguments",
            .phase = "split_extra_arguments",
            .code = "argument_parse_failed",
            .category = "argument",
            .resolution = "Inspect the extra argument string and retry with valid shell-style quoting.",
            .details = &.{
                .{ .key = "field", .value = .{ .string = field } },
                .{ .key = "actual", .value = .{ .string = actual } },
            },
        }, err),
    };
}

/// Reads a string argument when it is present with the expected type.
fn argString(args: ?std.json.Value, name: []const u8) ?[]const u8 {
    return mcp.tools.getString(args, name);
}

/// Reads an integer argument when it is present with the expected type.
fn argInteger(args: ?std.json.Value, name: []const u8, default: i64) i64 {
    return mcp.tools.getInteger(args, name) orelse default;
}

/// Clamps the requested timeout (milliseconds) to 1ms..1h, defaulting to the
/// context command timeout, so an unbounded or non-positive request cannot hang
/// or skip the command runner.
fn toolTimeout(context: app_context.CoreCommandContext, args: ?std.json.Value) i64 {
    return command_timeouts.clampPerCall(argInteger(args, "timeout_ms", context.timeouts.command_ms));
}

/// Returns true when a port command outcome completed without failure.
fn commandOk(result: ports.CommandResult) bool {
    return !result.effectiveTerm().failed() and !result.timed_out;
}

/// Classifies a command port error into a stable error_kind token clients can
/// branch on without parsing the raw error name.
fn portErrorKind(err: anyerror) []const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return switch (err) {
        error.Timeout, error.RequestTimeout => "timeout",
        error.StreamTooLong, error.OutputLimitExceeded => "output_limit",
        error.FileNotFound => "executable_not_found",
        error.AccessDenied, error.PermissionDenied => "permission",
        else => "execution",
    };
}

/// Classifies a backend error into a stable error_kind token, adding
/// connection-failure cases on top of the command port classification.
fn backendErrorKind(err: anyerror) []const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return switch (err) {
        error.RequestTimeout, error.Timeout => "timeout",
        error.NotConnected, error.EndOfStream, error.BrokenPipe => "unavailable",
        error.FileNotFound => "executable_not_found",
        error.AccessDenied, error.PermissionDenied => "permission",
        error.StreamTooLong, error.OutputLimitExceeded => "output_limit",
        else => portErrorKind(err),
    };
}

/// True when the error means captured output hit the byte limit.
fn isOutputLimitError(err: anyerror) bool {
    return err == error.StreamTooLong or err == error.OutputLimitExceeded;
}

/// True when the error means the command exceeded its timeout.
fn isTimeoutError(err: anyerror) bool {
    return err == error.Timeout or err == error.RequestTimeout;
}

test "core adapter private helpers cover compiler diagnostics and argument parsing edges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const warning_index = try compilerErrorIndexValue(allocator, "warning: unable to load 'missing.zig'\n", "", &.{"zig"});
    try std.testing.expectEqualStrings("zig_compile_error_index", warning_index.object.get("kind").?.string);
    try std.testing.expectEqual(@as(i64, 1), warning_index.object.get("summary").?.object.get("warning_count").?.integer);

    const global_line = try compilerLineValue(allocator, .{
        .severity = "warning",
        .path = null,
        .line = null,
        .column = null,
        .message = "unable to load missing.zig",
        .raw = "warning: unable to load missing.zig",
    });
    try std.testing.expect(global_line.object.get("path").? == .null);
    try std.testing.expect(global_line.object.get("line").? == .null);
    try std.testing.expect(global_line.object.get("column").? == .null);

    // The next command is the original argv; a guessed single-file command
    // is not offered for a diagnostic `zig ast-check` does not report.
    const semantic_line: CompilerLine = .{
        .severity = "error",
        .path = "src/main.zig",
        .line = 1,
        .column = 1,
        .message = "expected type 'u8', found 'u16'",
        .raw = "src/main.zig:1:1: error: expected type 'u8', found 'u16'",
    };
    const semantic_command = try compilerNextCommand(allocator, semantic_line, &.{ "zig", "build", "test", "-Dtest-filter=a b" });
    try std.testing.expectEqualStrings("zig build test '-Dtest-filter=a b'", semantic_command.string);
    try std.testing.expect((try compilerNarrowCommand(allocator, semantic_line, &.{ "zig", "build" })) == .null);
    const syntax_line: CompilerLine = .{
        .severity = "error",
        .path = "src/main.zig",
        .line = 1,
        .column = 1,
        .message = "expected ';' after statement",
        .raw = "src/main.zig:1:1: error: expected ';' after statement",
    };
    try std.testing.expectEqualStrings("zig ast-check src/main.zig", (try compilerNarrowCommand(allocator, syntax_line, &.{ "zig", "build" })).string);
    try std.testing.expect((try compilerNarrowCommand(allocator, syntax_line, &.{ "zig", "ast-check", "src/main.zig" })) == .null);
    const rerun_command = try compilerNextCommand(allocator, .{
        .severity = "error",
        .path = "README.md",
        .message = "bad",
        .raw = "README.md: error: bad",
    }, &.{ "zig", "build" });
    try std.testing.expectEqualStrings("zig build", rerun_command.string);

    const global_actions = try compilerNextActions(allocator, .{
        .severity = "error",
        .path = null,
        .message = "unable to load missing.zig",
        .raw = "error: unable to load missing.zig",
    }, 0);
    try std.testing.expect(std.mem.startsWith(u8, global_actions.array.items[0].string, "Address the primary error"));
    try std.testing.expectEqual(@as(usize, 3), global_actions.array.items.len);

    const plain_summary = try failureSummaryValue(allocator, .null, false, &.{"zig"});
    try std.testing.expect(plain_summary.object.get("primary").? == .null);
    const path_scope = try likelyFailureScopeValue(allocator, .{ .object = blk: {
        var obj = std.json.ObjectMap.empty;
        try obj.put(allocator, "path", .{ .string = "README.md" });
        break :blk obj;
    } });
    try std.testing.expectEqualStrings("path:README.md", path_scope.string);

    try std.testing.expectEqualStrings("signal", (try commandTermValue(allocator, .signal)).object.get("kind").?.string);
    try std.testing.expectEqualStrings("stopped", (try commandTermValue(allocator, .stopped)).object.get("kind").?.string);
    try std.testing.expectEqualStrings("unknown", (try commandTermValue(allocator, .unknown)).object.get("kind").?.string);

    const lossy = try safeTextAlloc(allocator, "a\xe2");
    try std.testing.expect(lossy.invalid_utf8);
    try std.testing.expect(std.mem.indexOf(u8, lossy.text, &std.unicode.replacement_character_utf8) != null);

    const split = try splitArgs(allocator, "one\\ two 'three four' \"five\"");
    defer freeArgList(allocator, split);
    try std.testing.expectEqualStrings("one two", split[0]);
    try std.testing.expectEqualStrings("three four", split[1]);
    try std.testing.expectEqualStrings("five", split[2]);

    const split_other = try splitToolArgsError(allocator, "zig_build", "args", "bad", error.UnexpectedCall);
    defer mcp_result.deinitToolResult(allocator, split_other);
    try std.testing.expectEqualStrings("tool_error", split_other.structuredContent.?.object.get("kind").?.string);

    const version_argument = try versionFailureResult(allocator, .{ .argument = app_errors.missingArgument("file", "path") });
    defer mcp_result.deinitToolResult(allocator, version_argument);
    try std.testing.expectEqualStrings("argument_error", version_argument.structuredContent.?.object.get("kind").?.string);

    const version_workspace = try versionFailureResult(allocator, .{ .workspace_path = .{
        .error_info = app_errors.workspacePathRejected("../x", "/workspace", "path_resolution_failed", "PathOutsideWorkspace", "stay inside workspace"),
        .err = error.PathOutsideWorkspace,
        .path = "../x",
    } });
    defer mcp_result.deinitToolResult(allocator, version_workspace);
    try std.testing.expectEqualStrings("workspace_path_error", version_workspace.structuredContent.?.object.get("kind").?.string);
    const version_too_long = try versionFailureResult(allocator, .{ .workspace_path = .{
        .error_info = app_errors.workspacePathRejected("a/a", "/workspace", "path_resolution_failed", "PathTooLong", "use a shorter path"),
        .err = error.PathTooLong,
        .path = "a/a",
    } });
    defer mcp_result.deinitToolResult(allocator, version_too_long);
    try std.testing.expectEqualStrings("path_too_long", version_too_long.structuredContent.?.object.get("code").?.string);

    try std.testing.expectEqualStrings("execution", backendErrorKind(error.UnexpectedCall));
}

test "core adapter JSON helpers clean up partially allocated values" {
    const sample_run = core_usecase.CommandRun{
        .title = "zig build",
        .argv = .{ .items = &.{ "zig", "build" } },
        .cwd = "/workspace",
        .timeout_ms = 1000,
        .result = .{
            .term = .{ .exited = 1 },
            .stdout = "ok",
            .stderr = "src/main.zig:1:1: error: bad\n",
            .duration_ms = 1,
        },
    };
    const sample_failure = core_usecase.CommandRunFailure{
        .title = "zig build",
        .argv = .{ .items = &.{ "zig", "build" } },
        .cwd = "/workspace",
        .timeout_ms = 1000,
        .err = error.StreamTooLong,
    };
    for (0..80) |fail_index| {
        var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
        var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
        _ = commandResultValue(failing.allocator(), sample_run) catch {};
        backing.deinit();
    }
    for (0..80) |fail_index| {
        var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
        var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
        _ = commandErrorValue(failing.allocator(), sample_failure) catch {};
        backing.deinit();
    }
    for (0..80) |fail_index| {
        var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
        var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
        _ = backendErrorResult(failing.allocator(), "zig", "version", error.FileNotFound, "fix path") catch {};
        backing.deinit();
    }
    for (0..80) |fail_index| {
        var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
        var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
        _ = compilerErrorIndexValue(failing.allocator(), "src/main.zig:1:1: error: bad\n", "", &.{"zig"}) catch {};
        backing.deinit();
    }
    for (0..80) |fail_index| {
        var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
        var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
        _ = compilerInsightsValue(failing.allocator(), "", "src/main.zig:1:1: error: bad\n", &.{"zig"}) catch {};
        backing.deinit();
    }
    for (0..24) |fail_index| {
        var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
        var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
        _ = compilerLineValue(failing.allocator(), .{ .severity = "error", .message = "bad", .raw = "error: bad" }) catch {};
        backing.deinit();
    }
    for (0..40) |fail_index| {
        var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
        var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
        _ = failureSummaryValue(failing.allocator(), .null, false, &.{ "zig", "test" }) catch {};
        backing.deinit();
    }
    for (0..40) |fail_index| {
        var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
        var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
        _ = commandErrorSummaryValue(failing.allocator(), error.Timeout, &.{ "zig", "build" }) catch {};
        backing.deinit();
    }
    for (0..12) |fail_index| {
        var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
        var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
        _ = commandTermValue(failing.allocator(), .signal) catch {};
        backing.deinit();
    }
    for (0..12) |fail_index| {
        var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
        var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
        _ = safeTextAlloc(failing.allocator(), "\xff") catch {};
        backing.deinit();
    }
    for (0..12) |fail_index| {
        var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
        var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
        _ = argvValue(failing.allocator(), &.{ "zig", "build" }) catch {};
        backing.deinit();
    }
    for (0..12) |fail_index| {
        var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
        var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
        _ = commandString(failing.allocator(), &.{ "zig", "build" }) catch {};
        backing.deinit();
    }
    for (0..24) |fail_index| {
        var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
        var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
        const args = splitArgs(failing.allocator(), "one two") catch {
            backing.deinit();
            continue;
        };
        freeArgList(failing.allocator(), args);
        backing.deinit();
    }
}
