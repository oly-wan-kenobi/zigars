//! Diagnostic evidence workflows for compiler output, test failures, and crashes.
//!
//! Entry points return allocator-owned JSON summaries and route command
//! execution through app ports.
const std = @import("std");
const result_limits = @import("../../../domain/result_limits.zig");

const app_context = @import("../../context.zig");
const support = @import("../usecase_support.zig");
const backend_paths = @import("../../../domain/backend_paths.zig");
const crash_evidence = @import("crash_evidence.zig");

/// Aliases the app context wrapper used by this workflow module.
pub const App = support.UsecaseApp(app_context.DiagnosticsContext);
/// Aliases the structured result type returned by workflow entrypoints.
pub const Result = support.Result;
const argBool = support.argBool;
const argInt = support.argInt;
const argString = support.argString;
const backendArg = support.backendArg;
const backendArgRejectedResult = support.backendArgRejectedResult;
const checkBackend = support.checkBackend;
const missingArgumentResult = support.missingArgumentResult;
const invalidArgumentResult = support.invalidArgumentResult;
const splitToolArgs = support.splitToolArgs;
const splitToolArgsErrorResult = support.splitToolArgsErrorResult;
const structured = support.structured;
const toolErrorFromError = support.toolErrorFromError;
const toolTimeout = support.toolTimeout;
const workspacePathErrorResult = support.workspacePathErrorResult;

const max_evidence_bytes = internals.max_evidence_bytes;

// Declarations extracted to workflows/internals.zig, aliased so call sites stay unchanged.
const internals = @import("workflows/internals.zig");
const lldbCapture = internals.lldbCapture;
const applyGatedBackendCommand = internals.applyGatedBackendCommand;
const applyGatedUserCommand = internals.applyGatedUserCommand;
const binaryBackendTool = internals.binaryBackendTool;
const binaryApplyGatedCommand = internals.binaryApplyGatedCommand;
const previewResult = internals.previewResult;
const memorySummary = internals.memorySummary;
const callgrindSummary = internals.callgrindSummary;
const crossPlan = internals.crossPlan;
const readEvidenceInput = internals.readEvidenceInput;
const evidenceInputError = internals.evidenceInputError;
const readErrorResult = internals.readErrorResult;
const artifactWriteErrorResult = internals.artifactWriteErrorResult;
const resolveArtifactOutput = internals.resolveArtifactOutput;
const checkEvidenceOutput = internals.checkEvidenceOutput;
const checkBackendOutput = internals.checkBackendOutput;
const backendOutputErrorResult = internals.backendOutputErrorResult;
const evidencePathBeside = internals.evidencePathBeside;
const isAddressToken = internals.isAddressToken;
const isTclBraceQuotable = internals.isTclBraceQuotable;
const frameArrayValue = internals.frameArrayValue;
const topFrameValue = internals.topFrameValue;
const stripValgrindPrefix = internals.stripValgrindPrefix;
const firstInteger = internals.firstInteger;
const callgrindEventsValue = internals.callgrindEventsValue;
const corpusSummaryValue = internals.corpusSummaryValue;
const binaryInfo = internals.binaryInfo;
const sniffBinaryFormat = internals.sniffBinaryFormat;
const putBinaryInfo = internals.putBinaryInfo;
const binaryInfoValue = internals.binaryInfoValue;
const sectionSummaryValue = internals.sectionSummaryValue;
const symbolSummaryValue = internals.symbolSummaryValue;
const runtimeClass = internals.runtimeClass;
const qemuDefaultForTarget = internals.qemuDefaultForTarget;
const embeddedDetectValue = internals.embeddedDetectValue;
const boardTarget = internals.boardTarget;
const isCortexBoard = internals.isCortexBoard;
const flashCommand = internals.flashCommand;
const baseValue = internals.baseValue;
const backendStatusValue = internals.backendStatusValue;
const unsupportedBackendResult = internals.unsupportedBackendResult;
const preimageValue = internals.preimageValue;
const identityFromText = internals.identityFromText;
const concatArgv = internals.concatArgv;
const stringArrayValue = internals.stringArrayValue;
const stringOrNull = internals.stringOrNull;
const pctDelta = internals.pctDelta;
const freeArgv = internals.freeArgv;

/// Executes the zig debug plan workflow and returns an allocator-owned structured result.
pub fn zigDebugPlan(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var obj = try baseValue(scratch, a, "zig_debug_plan", "Debugger session plan", "medium", &.{
        "Plans are advisory and do not prove root cause.",
        "Debugger availability is reported only when probe_backend=true.",
    });
    const lldb_path = backendArg(a, args, "lldb_path", "lldb") orelse return backendArgRejectedResult(a, allocator, "zig_debug_plan", args, "lldb_path", "lldb");
    if (argBool(args, "probe_backend", false)) {
        const probe = checkBackend(a, scratch, "lldb", &.{ lldb_path, "--version" }, @min(toolTimeout(a, args), 5000));
        try obj.put(scratch, "backend_status", try backendStatusValue(scratch, "lldb", probe.ok, probe.status, probe.resolution, lldb_path));
    } else {
        try obj.put(scratch, "backend_status", try backendStatusValue(scratch, "lldb", false, "not_probed", "Pass probe_backend=true to run lldb --version.", lldb_path));
    }
    try obj.put(scratch, "binary", stringOrNull(argString(args, "binary")));
    try obj.put(scratch, "core", stringOrNull(argString(args, "core")));
    try obj.put(scratch, "target", stringOrNull(argString(args, "target")));
    try obj.put(scratch, "repro_command", stringOrNull(argString(args, "command")));
    try obj.put(scratch, "recommended_tools", try stringArrayValue(scratch, &.{ "zig_lldb_backtrace", "zig_core_inspect", "zig_panic_trace_analyze" }));
    try obj.put(scratch, "steps", try stringArrayValue(scratch, &.{
        "Build the failing target with debug info and without stripping.",
        "Capture the exact command, environment, target triple, crash log, and binary identity.",
        "Use zig_lldb_backtrace for a live binary or zig_core_inspect for a core dump when LLDB is installed.",
        "Fuse debugger frames with sanitizer or panic output before assigning root cause.",
    }));
    return structured(allocator, .{ .object = obj });
}

/// Executes the zig lldb backtrace workflow and returns an allocator-owned structured result.
pub fn zigLldbBacktrace(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    if (a.context.platform.is_windows) return unsupportedBackendResult(a, allocator, "lldb", "backtrace", "LLDB backtrace capture is not supported by zigars on Windows.");
    const binary = argString(args, "binary") orelse return missingArgumentResult(allocator, "zig_lldb_backtrace", "binary", "workspace executable path");
    return lldbCapture(a, allocator, args, "zig_lldb_backtrace", binary, argString(args, "core"), "bt all", "LLDB backtrace preview");
}

/// Executes the zig core inspect workflow and returns an allocator-owned structured result.
pub fn zigCoreInspect(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    if (a.context.platform.is_windows) return unsupportedBackendResult(a, allocator, "lldb", "core_inspect", "Core dump inspection is not supported by zigars on Windows.");
    const core = argString(args, "core") orelse return missingArgumentResult(allocator, "zig_core_inspect", "core", "workspace core dump path");
    const binary = argString(args, "binary") orelse core;
    return lldbCapture(a, allocator, args, "zig_core_inspect", binary, core, "thread backtrace all", "LLDB core inspection preview");
}

/// Tool id of the merged crash-evidence analyzer; every mode reports it as
/// `kind` and uses it as the evidence-read provenance.
const crash_tool = "zig_panic_trace_analyze";

/// Executes `zig_panic_trace_analyze`: mode=panic (default) analyzes a Zig
/// panic trace, mode=sanitizer fuses sanitizer or crash logs, and mode=frames
/// summarizes debugger or symbolized stack frames. Unknown modes are
/// structured argument errors. Returns an allocator-owned structured result.
pub fn zigPanicTraceAnalyze(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    const mode = argString(args, "mode") orelse "panic";
    if (std.mem.eql(u8, mode, "panic")) return panicTrace(a, allocator, args);
    if (std.mem.eql(u8, mode, "sanitizer")) return sanitizerFusion(a, allocator, args);
    if (std.mem.eql(u8, mode, "frames")) return frameSummary(a, allocator, args);
    return invalidArgumentResult(allocator, crash_tool, "mode", "one of panic, sanitizer, frames", mode, "Set mode to panic (Zig panic trace), sanitizer (sanitizer or crash log), or frames (debugger stack frames), or omit it.");
}

/// mode=frames: summarizes debugger or symbolized stack frames.
fn frameSummary(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var input = readEvidenceInput(a, allocator, args, crash_tool, "text", "path", "content", true) catch |err| return evidenceInputError(a, allocator, crash_tool, args, "text", err);
    defer input.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var obj = try baseValue(scratch, a, crash_tool, "Debugger frame text summary", "medium", &.{
        "Frame parsing is textual and should be cross-checked against the original debugger output.",
    });
    try obj.put(scratch, "mode", .{ .string = "frames" });
    var summary = try crash_evidence.summarizeFrames(scratch, .{
        .bytes = input.bytes,
        .source_kind = input.source_kind,
        .limit = @intCast(result_limits.clampLimit(argInt(args, "limit", 40))),
    });
    defer summary.deinit(scratch);
    try obj.put(scratch, "source_kind", .{ .string = input.source_kind });
    try obj.put(scratch, "frames", try frameArrayValue(scratch, summary.frames.frames));
    try obj.put(scratch, "frame_count", .{ .integer = @intCast(summary.frames.count) });
    try obj.put(scratch, "top_frame", try topFrameValue(scratch, summary.frames));
    return structured(allocator, .{ .object = obj });
}

/// mode=sanitizer: fuses sanitizer or crash logs into one failure summary.
fn sanitizerFusion(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var input = readEvidenceInput(a, allocator, args, crash_tool, "text", "path", "content", true) catch |err| return evidenceInputError(a, allocator, crash_tool, args, "text", err);
    defer input.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var obj = try baseValue(scratch, a, crash_tool, "Sanitizer and crash log fusion", "medium", &.{
        "Sanitizer output identifies a failing symptom; source-level root cause still needs code review and a repro.",
    });
    try obj.put(scratch, "mode", .{ .string = "sanitizer" });
    var fusion = try crash_evidence.fuseSanitizer(scratch, .{
        .bytes = input.bytes,
        .source_kind = input.source_kind,
        .limit = @intCast(result_limits.clampLimit(argInt(args, "limit", 40))),
    });
    defer fusion.deinit(scratch);
    try obj.put(scratch, "source_kind", .{ .string = input.source_kind });
    try obj.put(scratch, "sanitizer", .{ .string = fusion.sanitizer.name() });
    try obj.put(scratch, "failure_kind", .{ .string = fusion.failure_kind.name() });
    try obj.put(scratch, "crash_identity", .{ .string = fusion.crash_identity.value });
    try obj.put(scratch, "frames", try frameArrayValue(scratch, fusion.frames.frames));
    try obj.put(scratch, "frame_count", .{ .integer = @intCast(fusion.frames.count) });
    try obj.put(scratch, "repro_command", stringOrNull(argString(args, "command")));
    try obj.put(scratch, "verify_with", try stringArrayValue(scratch, &.{ "zig_crash_repro_plan", "zig_lldb_backtrace", "zig_valgrind_memcheck" }));
    return structured(allocator, .{ .object = obj });
}

/// mode=panic: extracts the Zig panic message, failure kind, and frames.
fn panicTrace(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var input = readEvidenceInput(a, allocator, args, crash_tool, "text", "path", "content", true) catch |err| return evidenceInputError(a, allocator, crash_tool, args, "text", err);
    defer input.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var obj = try baseValue(scratch, a, crash_tool, "Zig panic trace analysis", "medium", &.{
        "Panic traces show the observed failure path and may omit optimized frames.",
    });
    try obj.put(scratch, "mode", .{ .string = "panic" });
    var panic = try crash_evidence.analyzePanicTrace(scratch, .{
        .bytes = input.bytes,
        .source_kind = input.source_kind,
        .limit = @intCast(result_limits.clampLimit(argInt(args, "limit", 40))),
    });
    defer panic.deinit(scratch);
    try obj.put(scratch, "panic_message", .{ .string = panic.panic_message });
    try obj.put(scratch, "failure_kind", .{ .string = panic.failure_kind.name() });
    try obj.put(scratch, "crash_identity", .{ .string = panic.crash_identity.value });
    try obj.put(scratch, "frames", try frameArrayValue(scratch, panic.frames.frames));
    try obj.put(scratch, "frame_count", .{ .integer = @intCast(panic.frames.count) });
    try obj.put(scratch, "repro_command", stringOrNull(argString(args, "command")));
    return structured(allocator, .{ .object = obj });
}

/// Executes the zig crash repro plan workflow and returns an allocator-owned structured result.
pub fn zigCrashReproPlan(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var input = readEvidenceInput(a, allocator, args, "zig_crash_repro_plan", "text", "path", "content", false) catch |err| return evidenceInputError(a, allocator, "zig_crash_repro_plan", args, "text", err);
    defer input.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var obj = try baseValue(scratch, a, "zig_crash_repro_plan", "Crash reproduction plan", "medium", &.{
        "The plan is not proof of reproducibility until the command is rerun in a controlled environment.",
    });
    try obj.put(scratch, "repro_command", stringOrNull(argString(args, "command")));
    try obj.put(scratch, "target", stringOrNull(argString(args, "target")));
    var plan = try crash_evidence.planCrashRepro(scratch, input.bytes);
    defer plan.deinit(scratch);
    try obj.put(scratch, "failure_kind", .{ .string = plan.failure_kind.name() });
    try obj.put(scratch, "crash_identity", .{ .string = plan.crash_identity.value });
    try obj.put(scratch, "steps", try stringArrayValue(scratch, &.{
        "Record the exact command argv, environment variables, input file, target triple, and binary hash.",
        "Re-run once under the normal test command to confirm the failure is reproducible.",
        "Use sanitizer, panic, debugger, or memory tools to collect one stronger evidence source.",
        "Reduce the input only after the unreduced crash identity is preserved.",
    }));
    return structured(allocator, .{ .object = obj });
}

/// Invokes zig heaptrack run with caller-owned inputs; command and allocation failures propagate.
pub fn zigHeaptrackRun(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const command_text = argString(args, "command") orelse return missingArgumentResult(allocator, "zig_heaptrack_run", "command", "non-empty command string");
    const heaptrack_path = backendArg(a, args, "heaptrack_path", "heaptrack") orelse return backendArgRejectedResult(a, allocator, "zig_heaptrack_run", args, "heaptrack_path", "heaptrack");
    const output = argString(args, "output") orelse ".zigars-cache/memory/heaptrack.gz";
    const command_argv = splitToolArgs(allocator, command_text) catch |err| return splitToolArgsErrorResult(allocator, "zig_heaptrack_run", "command", command_text, err);
    defer freeArgv(allocator, command_argv);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const output_abs = resolveArtifactOutput(a, output) catch |err| return workspacePathErrorResult(a, allocator, "zig_heaptrack_run", output, err);
    defer a.workspace.allocator.free(output_abs);
    checkBackendOutput(a, scratch, output, output_abs, .file) catch |err| return backendOutputErrorResult(a, allocator, "zig_heaptrack_run", output, err);
    // heaptrack writes its capture at `output`; the run evidence goes beside it.
    const evidence_output = try evidencePathBeside(scratch, output);
    const argv = try concatArgv(scratch, &.{ heaptrack_path, "-o", output_abs, "--" }, command_argv);
    if (!argBool(args, "apply", false)) return previewResult(a, allocator, scratch, "zig_heaptrack_run", "heaptrack", heaptrack_path, argv, "heaptrack capture", argString(args, "target"), output, evidence_output);
    if (!a.context.platform.is_linux) return unsupportedBackendResult(a, allocator, "heaptrack", "run", "heaptrack capture is supported by zigars only on Linux.");
    return applyGatedBackendCommand(a, allocator, scratch, args, .{
        .tool_name = "zig_heaptrack_run",
        .backend_name = "heaptrack",
        .operation = "run",
        .configured_path = heaptrack_path,
        .probe_argv = &.{ heaptrack_path, "--help" },
        .argv = argv,
        .output = evidence_output,
        .backend_output = output,
        .backend_output_abs = output_abs,
        .artifact_kind = "heaptrack_capture",
        .basis = "heaptrack capture",
        .notes = "heaptrack runtime evidence",
    });
}

/// Executes the zig heaptrack summary workflow and returns an allocator-owned structured result.
pub fn zigHeaptrackSummary(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    var input = readEvidenceInput(a, allocator, args, "zig_heaptrack_summary", "text", "path", "content", true) catch |err| return evidenceInputError(a, allocator, "zig_heaptrack_summary", args, "text", err);
    defer input.deinit(allocator);
    return memorySummary(a, allocator, args, "zig_heaptrack_summary", input, "heaptrack");
}

/// Executes the zig valgrind memcheck workflow and returns an allocator-owned structured result.
pub fn zigValgrindMemcheck(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const command_text = argString(args, "command") orelse return missingArgumentResult(allocator, "zig_valgrind_memcheck", "command", "non-empty command string");
    const valgrind_path = backendArg(a, args, "valgrind_path", "valgrind") orelse return backendArgRejectedResult(a, allocator, "zig_valgrind_memcheck", args, "valgrind_path", "valgrind");
    const output = argString(args, "output") orelse ".zigars-cache/memory/valgrind-memcheck.json";
    const command_argv = splitToolArgs(allocator, command_text) catch |err| return splitToolArgsErrorResult(allocator, "zig_valgrind_memcheck", "command", command_text, err);
    defer freeArgv(allocator, command_argv);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const argv = try concatArgv(scratch, &.{ valgrind_path, "--tool=memcheck", "--leak-check=full", "--error-exitcode=99" }, command_argv);
    // The evidence path is checked before the preview or the run.
    checkEvidenceOutput(a, output) catch |err| return artifactWriteErrorResult(a, allocator, "zig_valgrind_memcheck", output, err);
    if (!argBool(args, "apply", false)) return previewResult(a, allocator, scratch, "zig_valgrind_memcheck", "valgrind", valgrind_path, argv, "Valgrind memcheck run", argString(args, "target"), output, output);
    if (!a.context.platform.is_linux) return unsupportedBackendResult(a, allocator, "valgrind", "memcheck", "Valgrind memcheck is supported by zigars only on Linux.");
    return applyGatedBackendCommand(a, allocator, scratch, args, .{
        .tool_name = "zig_valgrind_memcheck",
        .backend_name = "valgrind",
        .operation = "memcheck",
        .configured_path = valgrind_path,
        .probe_argv = &.{ valgrind_path, "--version" },
        .argv = argv,
        .output = output,
        .artifact_kind = "valgrind_memcheck",
        .basis = "Valgrind memcheck run",
        .notes = "Valgrind memcheck runtime evidence",
    });
}

/// Executes the zig callgrind report workflow and returns an allocator-owned structured result.
pub fn zigCallgrindReport(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (argString(args, "content") != null or argString(args, "path") != null or argString(args, "text") != null) {
        var input = readEvidenceInput(a, allocator, args, "zig_callgrind_report", "text", "path", "content", true) catch |err| return evidenceInputError(a, allocator, "zig_callgrind_report", args, "text", err);
        defer input.deinit(allocator);
        return callgrindSummary(a, allocator, args, input);
    }
    const command_text = argString(args, "command") orelse return missingArgumentResult(allocator, "zig_callgrind_report", "command", "command string or callgrind content/path");
    const valgrind_path = backendArg(a, args, "valgrind_path", "valgrind") orelse return backendArgRejectedResult(a, allocator, "zig_callgrind_report", args, "valgrind_path", "valgrind");
    const output = argString(args, "output") orelse ".zigars-cache/memory/callgrind.out";
    const command_argv = splitToolArgs(allocator, command_text) catch |err| return splitToolArgsErrorResult(allocator, "zig_callgrind_report", "command", command_text, err);
    defer freeArgv(allocator, command_argv);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const output_abs = resolveArtifactOutput(a, output) catch |err| return workspacePathErrorResult(a, allocator, "zig_callgrind_report", output, err);
    defer a.workspace.allocator.free(output_abs);
    checkBackendOutput(a, scratch, output, output_abs, .file) catch |err| return backendOutputErrorResult(a, allocator, "zig_callgrind_report", output, err);
    // Valgrind writes the callgrind profile at `output`; the run evidence goes
    // beside it, so the profile stays readable by mode=report afterwards.
    const evidence_output = try evidencePathBeside(scratch, output);
    const out_arg = try std.fmt.allocPrint(scratch, "--callgrind-out-file={s}", .{output_abs});
    const argv = try concatArgv(scratch, &.{ valgrind_path, "--tool=callgrind", out_arg }, command_argv);
    if (!argBool(args, "apply", false)) return previewResult(a, allocator, scratch, "zig_callgrind_report", "valgrind", valgrind_path, argv, "Valgrind callgrind run", argString(args, "target"), output, evidence_output);
    if (!a.context.platform.is_linux) return unsupportedBackendResult(a, allocator, "valgrind", "callgrind", "Valgrind callgrind is supported by zigars only on Linux.");
    return applyGatedBackendCommand(a, allocator, scratch, args, .{
        .tool_name = "zig_callgrind_report",
        .backend_name = "valgrind",
        .operation = "callgrind",
        .configured_path = valgrind_path,
        .probe_argv = &.{ valgrind_path, "--version" },
        .argv = argv,
        .output = evidence_output,
        .backend_output = output,
        .backend_output_abs = output_abs,
        .artifact_kind = "callgrind_report",
        .basis = "Valgrind callgrind run",
        .notes = "Valgrind callgrind evidence",
    });
}

/// Executes the zig fuzz plan workflow and returns an allocator-owned structured result.
pub fn zigFuzzPlan(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var obj = try baseValue(scratch, a, "zig_fuzz_plan", "Fuzzing workflow plan", "medium", &.{
        "Fuzzing evidence is time-boxed and input-dependent; absence of crashes is not proof of correctness.",
    });
    try obj.put(scratch, "target", stringOrNull(argString(args, "target")));
    try obj.put(scratch, "command", stringOrNull(argString(args, "command")));
    try obj.put(scratch, "recommended_tools", try stringArrayValue(scratch, &.{ "zig_afl_run", "zig_libfuzzer_run", "zig_fuzz_corpus_summary", "zig_fuzz_crash_minimize", "zig_panic_trace_analyze" }));
    try obj.put(scratch, "steps", try stringArrayValue(scratch, &.{
        "Define a deterministic harness with bounded input size and reproducible seed corpus.",
        "Run a short smoke campaign before long-running CI or local fuzzing jobs.",
        "Preserve crashing inputs and command argv before minimizing.",
        "Fuse minimized crashes with sanitizer, panic, debugger, or memory-tool evidence.",
    }));
    return structured(allocator, .{ .object = obj });
}

/// Invokes zig afl run with caller-owned inputs; command and allocation failures propagate.
pub fn zigAflRun(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const command_text = argString(args, "command") orelse return missingArgumentResult(allocator, "zig_afl_run", "command", "fuzz target command string");
    const afl_path = backendArg(a, args, "afl_path", "afl-fuzz") orelse return backendArgRejectedResult(a, allocator, "zig_afl_run", args, "afl_path", "afl-fuzz");
    const corpus = argString(args, "corpus") orelse "corpus";
    const output = argString(args, "output") orelse ".zigars-cache/fuzz/afl";
    const command_argv = splitToolArgs(allocator, command_text) catch |err| return splitToolArgsErrorResult(allocator, "zig_afl_run", "command", command_text, err);
    defer freeArgv(allocator, command_argv);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const corpus_abs = a.workspace.resolve(corpus) catch |err| return readErrorResult(a, allocator, "zig_afl_run", corpus, "input_read_failed", err);
    defer a.workspace.allocator.free(corpus_abs);
    const output_abs = resolveArtifactOutput(a, output) catch |err| return workspacePathErrorResult(a, allocator, "zig_afl_run", output, err);
    defer a.workspace.allocator.free(output_abs);
    // afl-fuzz takes the directory over: never the root, and never a
    // directory of source outside the artifact roots.
    checkBackendOutput(a, scratch, output, output_abs, .directory) catch |err| return backendOutputErrorResult(a, allocator, "zig_afl_run", output, err);
    // afl-fuzz owns `output` as its results directory; the run evidence is a
    // file beside that directory, never a path inside or on top of it.
    const evidence_output = try evidencePathBeside(scratch, output);
    const argv = try concatArgv(scratch, &.{ afl_path, "-i", corpus_abs, "-o", output_abs, "--" }, command_argv);
    if (!argBool(args, "apply", false)) return previewResult(a, allocator, scratch, "zig_afl_run", "afl-fuzz", afl_path, argv, "AFL++ fuzz run", argString(args, "target"), output, evidence_output);
    if (a.context.platform.is_windows) return unsupportedBackendResult(a, allocator, "afl-fuzz", "run", "AFL++ execution is not supported by zigars on Windows.");
    return applyGatedBackendCommand(a, allocator, scratch, args, .{
        .tool_name = "zig_afl_run",
        .backend_name = "afl-fuzz",
        .operation = "run",
        .configured_path = afl_path,
        .probe_argv = &.{ afl_path, "-h" },
        .argv = argv,
        .output = evidence_output,
        .backend_output = output,
        .backend_output_abs = output_abs,
        .artifact_kind = "afl_fuzz_run",
        .basis = "AFL++ fuzz run",
        .notes = "AFL++ fuzz evidence",
    });
}

/// Invokes zig libfuzzer run with caller-owned inputs; command and allocation failures propagate.
pub fn zigLibfuzzerRun(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const command_text = argString(args, "command") orelse return missingArgumentResult(allocator, "zig_libfuzzer_run", "command", "libFuzzer command string");
    const output = argString(args, "output") orelse ".zigars-cache/fuzz/libfuzzer-run.json";
    const argv = splitToolArgs(allocator, command_text) catch |err| return splitToolArgsErrorResult(allocator, "zig_libfuzzer_run", "command", command_text, err);
    defer freeArgv(allocator, argv);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    return applyGatedUserCommand(a, allocator, scratch, args, "zig_libfuzzer_run", argv, output, "libfuzzer_run", "libFuzzer run evidence");
}

/// Executes the zig fuzz crash minimize workflow and returns an allocator-owned structured result.
pub fn zigFuzzCrashMinimize(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var input = readEvidenceInput(a, allocator, args, "zig_fuzz_crash_minimize", "text", "path", "content", false) catch |err| return evidenceInputError(a, allocator, "zig_fuzz_crash_minimize", args, "text", err);
    defer input.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const command_text = argString(args, "command") orelse "<fuzz-target>";
    var obj = try baseValue(scratch, a, "zig_fuzz_crash_minimize", "Fuzz crash minimization plan", "medium", &.{
        "This tool returns deterministic minimization plans; it does not run reducers.",
    });
    try obj.put(scratch, "crash_identity", try identityFromText(scratch, input.bytes, "fuzz_crash"));
    try obj.put(scratch, "afl_tmin_argv", try stringArrayValue(scratch, &.{ "afl-tmin", "-i", "<crash-input>", "-o", "<minimized-output>", "--", command_text }));
    try obj.put(scratch, "libfuzzer_argv", try stringArrayValue(scratch, &.{ command_text, "-minimize_crash=1", "<crash-input>" }));
    try obj.put(scratch, "stop_condition", .{ .string = "The minimized input must reproduce the same crash identity under the original command." });
    return structured(allocator, .{ .object = obj });
}

/// Executes the zig fuzz corpus summary workflow and returns an allocator-owned structured result.
pub fn zigFuzzCorpusSummary(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    const path = argString(args, "path") orelse return missingArgumentResult(allocator, "zig_fuzz_corpus_summary", "path", "workspace corpus directory");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const value = corpusSummaryValue(scratch, a, path, @intCast(result_limits.clampLimit(argInt(args, "limit", 50)))) catch |err| return readErrorResult(a, allocator, "zig_fuzz_corpus_summary", path, "input_read_failed", err);
    return structured(allocator, value);
}

/// Executes the zig binary size workflow and returns an allocator-owned structured result.
pub fn zigBinarySize(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const path = argString(args, "path") orelse return missingArgumentResult(allocator, "zig_binary_size", "path", "workspace binary path");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const info = binaryInfo(a, scratch, path) catch |err| return readErrorResult(a, allocator, "zig_binary_size", path, "input_read_failed", err);
    var obj = try baseValue(scratch, a, "zig_binary_size", "Binary artifact size", "high", &.{
        "Format sniffing is based on file magic and does not replace platform-specific binary inspection.",
    });
    try putBinaryInfo(scratch, &obj, info);
    return structured(allocator, .{ .object = obj });
}

/// Executes the zig binary size diff workflow and returns an allocator-owned structured result.
pub fn zigBinarySizeDiff(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const after_path = argString(args, "path") orelse return missingArgumentResult(allocator, "zig_binary_size_diff", "path", "workspace current binary path");
    const before_path = argString(args, "baseline") orelse return missingArgumentResult(allocator, "zig_binary_size_diff", "baseline", "workspace baseline binary path");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const before = binaryInfo(a, scratch, before_path) catch |err| return readErrorResult(a, allocator, "zig_binary_size_diff", before_path, "input_read_failed", err);
    const after = binaryInfo(a, scratch, after_path) catch |err| return readErrorResult(a, allocator, "zig_binary_size_diff", after_path, "input_read_failed", err);
    var obj = try baseValue(scratch, a, "zig_binary_size_diff", "Binary size comparison", "high", &.{
        "Size deltas do not explain why code size changed; inspect sections and symbols for attribution.",
    });
    try obj.put(scratch, "baseline_binary", try binaryInfoValue(scratch, before));
    try obj.put(scratch, "current_binary", try binaryInfoValue(scratch, after));
    try obj.put(scratch, "size_delta_bytes", .{ .integer = @as(i64, @intCast(after.bytes_len)) - @as(i64, @intCast(before.bytes_len)) });
    try obj.put(scratch, "size_delta_pct", .{ .float = pctDelta(before.bytes_len, after.bytes_len) });
    return structured(allocator, .{ .object = obj });
}

/// Executes the zig objdump summary workflow and returns an allocator-owned structured result.
pub fn zigObjdumpSummary(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return binaryBackendTool(a, allocator, args, .{
        .tool_name = "zig_objdump_summary",
        .backend_name = "llvm-objdump",
        .path_arg = "objdump_path",
        .default_path = "llvm-objdump",
        .operation = "summary",
        .extra_args = &.{ "-h", "-t" },
        .basis = "llvm-objdump section and symbol summary",
    });
}

/// Executes the zig dwarfdump check workflow and returns an allocator-owned structured result.
pub fn zigDwarfdumpCheck(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return binaryBackendTool(a, allocator, args, .{
        .tool_name = "zig_dwarfdump_check",
        .backend_name = "llvm-dwarfdump",
        .path_arg = "dwarfdump_path",
        .default_path = "llvm-dwarfdump",
        .operation = "verify",
        .extra_args = &.{"--verify"},
        .basis = "llvm-dwarfdump debug info verification",
    });
}

/// Executes the zig symbolize workflow and returns an allocator-owned structured result.
pub fn zigSymbolize(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const addresses = argString(args, "addresses") orelse return missingArgumentResult(allocator, "zig_symbolize", "addresses", "one or more addresses");
    const path = argString(args, "path") orelse return missingArgumentResult(allocator, "zig_symbolize", "path", "workspace binary path");
    const symbolizer = backendArg(a, args, "symbolizer_path", "llvm-symbolizer") orelse return backendArgRejectedResult(a, allocator, "zig_symbolize", args, "symbolizer_path", "llvm-symbolizer");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    // Every token must be an address: the tokens follow the options on the
    // llvm-symbolizer command line, where `--obj=...`, `--debuginfod`, or an
    // `@response-file` would be read as options.
    var tokens = std.ArrayList([]const u8).empty;
    var it = std.mem.tokenizeAny(u8, addresses, ", \t\r\n");
    while (it.next()) |addr| {
        if (!isAddressToken(addr)) return invalidArgumentResult(
            allocator,
            "zig_symbolize",
            "addresses",
            "hexadecimal (0x...) or decimal addresses separated by spaces or commas",
            addr,
            "Pass only addresses, such as 0x401000 or 4198400. llvm-symbolizer options and @response-file arguments are not accepted.",
        );
        try tokens.append(scratch, addr);
    }
    if (tokens.items.len == 0) return missingArgumentResult(allocator, "zig_symbolize", "addresses", "one or more addresses");
    const binary_abs = a.workspace.resolve(path) catch |err| return readErrorResult(a, allocator, "zig_symbolize", path, "input_read_failed", err);
    defer a.workspace.allocator.free(binary_abs);
    const argv = try concatArgv(scratch, &.{ symbolizer, "--obj", binary_abs }, tokens.items);
    return binaryApplyGatedCommand(a, allocator, scratch, args, "zig_symbolize", "llvm-symbolizer", "symbolize", symbolizer, argv, path, "Address symbolization preview");
}

/// Executes the zig qemu test workflow and returns an allocator-owned structured result.
pub fn zigQemuTest(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const target = argString(args, "target") orelse "native";
    // The target picks which QEMU backend runs (qemu-aarch64, qemu-riscv64, ...).
    const qemu_backend = qemuDefaultForTarget(target);
    const qemu_path = backendArg(a, args, "qemu_path", qemu_backend) orelse return backendArgRejectedResult(a, allocator, "zig_qemu_test", args, "qemu_path", qemu_backend);
    const command_text = argString(args, "command") orelse argString(args, "binary") orelse return missingArgumentResult(allocator, "zig_qemu_test", "command", "QEMU guest command or workspace binary path");
    const command_argv = splitToolArgs(allocator, command_text) catch |err| return splitToolArgsErrorResult(allocator, "zig_qemu_test", "command", command_text, err);
    defer freeArgv(allocator, command_argv);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const argv = try concatArgv(scratch, &.{qemu_path}, command_argv);
    if (!argBool(args, "apply", false)) return previewResult(a, allocator, scratch, "zig_qemu_test", "qemu", qemu_path, argv, "QEMU cross-target smoke run", target, ".zigars-cache/cross-target/qemu-test.json", null);
    if (a.context.platform.is_windows) return unsupportedBackendResult(a, allocator, "qemu", "test", "QEMU execution is not supported by zigars on Windows.");
    return applyGatedBackendCommand(a, allocator, scratch, args, .{
        .tool_name = "zig_qemu_test",
        .backend_name = "qemu",
        .operation = "test",
        .configured_path = qemu_path,
        .probe_argv = &.{ qemu_path, "--version" },
        .argv = argv,
        .output = ".zigars-cache/cross-target/qemu-test.json",
        .artifact_kind = "qemu_test",
        .basis = "QEMU cross-target smoke run",
        .notes = "QEMU target runtime evidence",
        .target = target,
    });
}

/// Executes the zig cross smoke workflow and returns an allocator-owned structured result.
pub fn zigCrossSmoke(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    return crossPlan(a, allocator, args, "zig_cross_smoke", "Cross-target smoke matrix");
}

/// Executes the zig target runtime plan workflow and returns an allocator-owned structured result.
pub fn zigTargetRuntimePlan(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    return crossPlan(a, allocator, args, "zig_target_runtime_plan", "Target runtime plan");
}

/// Executes the zig embedded detect workflow and returns an allocator-owned structured result.
pub fn zigEmbeddedDetect(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const value = embeddedDetectValue(arena.allocator(), a, @intCast(result_limits.clampLimit(argInt(args, "limit", 80)))) catch |err| return toolErrorFromError(allocator, .{
        .tool = "zig_embedded_detect",
        .operation = "scan_workspace",
        .phase = "embedded_detect",
        .code = "scan_failed",
        .category = "filesystem",
        .resolution = "Confirm the workspace is readable and retry with a smaller limit.",
    }, err);
    return structured(allocator, value);
}

/// Executes the zig microzig plan workflow and returns an allocator-owned structured result.
pub fn zigMicrozigPlan(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var obj = try baseValue(scratch, a, "zig_microzig_plan", "MicroZig workflow plan", "medium", &.{
        "MicroZig project detection is heuristic and should be verified against build.zig and board packages.",
    });
    try obj.put(scratch, "board", stringOrNull(argString(args, "board")));
    try obj.put(scratch, "target", stringOrNull(argString(args, "target")));
    try obj.put(scratch, "steps", try stringArrayValue(scratch, &.{
        "Identify the board package, CPU, memory map, linker script, and simulator or hardware target.",
        "Run a compile-only build for the selected target before flashing.",
        "Use zig_flash_plan to review flash commands and probe the backend without mutating hardware.",
        "Record firmware artifact identity and board profile with release or lab evidence.",
    }));
    try obj.put(scratch, "recommended_tools", try stringArrayValue(scratch, &.{ "zig_embedded_detect", "zig_board_profile", "zig_flash_plan", "zig_target_runtime_plan" }));
    return structured(allocator, .{ .object = obj });
}

/// Executes the zig board profile workflow and returns an allocator-owned structured result.
pub fn zigBoardProfile(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const board = argString(args, "board") orelse "unknown";
    var obj = try baseValue(scratch, a, "zig_board_profile", "Embedded board profile", "medium", &.{
        "Board profiles are advisory unless backed by project configuration or hardware lab notes.",
    });
    try obj.put(scratch, "board", .{ .string = board });
    try obj.put(scratch, "target", .{ .string = argString(args, "target") orelse boardTarget(board) });
    try obj.put(scratch, "runtime", .{ .string = if (isCortexBoard(board)) "bare_metal_arm_cortex_m" else "project_defined" });
    try obj.put(scratch, "debug_interfaces", try stringArrayValue(scratch, if (isCortexBoard(board)) &.{ "swd", "jlink", "cmsis-dap", "probe-rs" } else &.{"project_defined"}));
    try obj.put(scratch, "flash_backends", try stringArrayValue(scratch, &.{ "probe-rs", "openocd", "pyocd", "vendor tool" }));
    try obj.put(scratch, "required_artifacts", try stringArrayValue(scratch, &.{ "firmware image identity", "board name", "target triple", "flash command", "probe backend/version" }));
    return structured(allocator, .{ .object = obj });
}

/// Executes the zig flash plan workflow and returns an allocator-owned structured result.
pub fn zigFlashPlan(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    // flash_tool names a flash backend (probe-rs, openocd, pyocd, picotool) or
    // its configured path; the probe always runs the configured executable.
    const flash = backend_paths.resolveFlashTool(a.context.tool_paths.backends, argString(args, "flash_tool")) orelse return invalidArgumentResult(
        allocator,
        "zig_flash_plan",
        "flash_tool",
        "one of probe-rs, openocd, pyocd, picotool, or the server-configured path of one of them",
        argString(args, "flash_tool") orelse "",
        "zigars runs only flash tools configured at server startup. Name one of the supported flash backends, or restart zigars with --backend-path <flash-tool>=<path>.",
    );
    const flash_tool = flash.path;
    // OpenOCD reads its -c argument as Tcl. The image is brace-quoted there, so
    // `[...]`, `$`, and `;` stay literal; what braces cannot quote is refused.
    if (std.mem.eql(u8, flash.name, "openocd")) {
        if (argString(args, "image")) |image| {
            if (!isTclBraceQuotable(image)) return invalidArgumentResult(
                allocator,
                "zig_flash_plan",
                "image",
                "a firmware path without braces, backslashes, or control characters",
                image,
                "OpenOCD interprets the program command as Tcl, and zigars cannot quote braces, backslashes, or control characters as one literal Tcl word. Rename the image, or write the OpenOCD command by hand.",
            );
        }
    }
    var obj = try baseValue(scratch, a, "zig_flash_plan", "Firmware flash plan", "medium", &.{
        "zigars never flashes hardware; returned commands are plans and optional probes only.",
    });
    if (argBool(args, "probe_backend", false)) {
        const probe = checkBackend(a, scratch, flash.name, &.{ flash_tool, "--help" }, @min(toolTimeout(a, args), 5000));
        try obj.put(scratch, "backend_status", try backendStatusValue(scratch, flash.name, probe.ok, probe.status, probe.resolution, flash_tool));
    } else {
        try obj.put(scratch, "backend_status", try backendStatusValue(scratch, flash.name, false, "not_probed", "Pass probe_backend=true to run the flash tool with --help; zigars will not flash hardware.", flash_tool));
    }
    try obj.put(scratch, "board", stringOrNull(argString(args, "board")));
    try obj.put(scratch, "target", stringOrNull(argString(args, "target")));
    try obj.put(scratch, "image", stringOrNull(argString(args, "image")));
    try obj.put(scratch, "repro_command", .{ .string = try flashCommand(scratch, flash.name, flash_tool, argString(args, "board"), argString(args, "image")) });
    try obj.put(scratch, "mutates_hardware", .{ .bool = false });
    try obj.put(scratch, "stop_condition", .{ .string = "Only run the flash command manually after confirming board, probe, power, image hash, and target voltage outside zigars." });
    return structured(allocator, .{ .object = obj });
}

const fakes = @import("../../../testing/fakes/root.zig");
const test_ports = @import("../../ports.zig");

test "diagnostics plans cover backend probes previews and unsupported apply gates" {
    var result_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer result_arena.deinit();
    const result_allocator = result_arena.allocator();

    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var probe = fakes.FakeBackendProbe.init(std.testing.allocator);
    defer probe.deinit();

    try probe.expectCheck(.{
        .backend = "lldb",
        .argv = &.{ "lldb", "--version" },
        .cwd = "/repo",
        .timeout_ms = 5000,
        .provenance = "arch110-workflow-backend-check",
    }, .{
        .backend = "lldb",
        .available = true,
        .version = "lldb-19",
        .basis = "fake lldb",
    });
    try probe.expectCheck(.{
        .backend = "probe-rs",
        .argv = &.{ "probe-rs", "--help" },
        .cwd = "/repo",
        .timeout_ms = 5000,
        .provenance = "arch110-workflow-backend-check",
    }, .{
        .backend = "probe-rs",
        .available = false,
        .unavailable_reason = "not installed",
        .basis = "PATH probe",
    });

    try workspace.expectResolve(.{
        .path = "out/heaptrack.gz",
        .for_output = true,
        .provenance = "arch110-workflow-resolve-output",
    }, "/repo/out/heaptrack.gz");
    try workspace.expectResolve(.{
        .path = ".zigars-cache/memory/valgrind-memcheck.json",
        .for_output = true,
        .provenance = "arch110-workflow-resolve-output",
    }, "/repo/.zigars-cache/memory/valgrind-memcheck.json");
    try workspace.expectResolve(.{
        .path = "corpus",
        .provenance = "arch110-workflow-resolve",
    }, "/repo/corpus");
    try workspace.expectResolve(.{
        .path = "out/afl",
        .for_output = true,
        .provenance = "arch110-workflow-resolve-output",
    }, "/repo/out/afl");
    // afl-fuzz's results directory is outside the artifact roots, so it is
    // checked for source first; it does not exist yet.
    try workspace.expectScanDirectoryError(.{ .path = "out/afl", .max_files = internals.max_results_dir_scan, .provenance = "arch110-workflow-scan" }, error.FileNotFound);
    try workspace.expectResolve(.{
        .path = "out/callgrind.out",
        .for_output = true,
        .provenance = "arch110-workflow-resolve-output",
    }, "/repo/out/callgrind.out");
    try workspace.expectReadError(.{
        .path = "out/callgrind.out.evidence.json",
        .max_bytes = max_evidence_bytes,
        .provenance = "arch110-workflow-read",
    }, error.FileNotFound);

    var app = diagnosticsTestApp(result_allocator, workspace.port(), scanner.port(), commands.port(), probe.port(), null, .{
        .os = "macos",
        .arch = "aarch64",
        .is_windows = true,
        .is_linux = false,
    });

    const debug_args = try parseTestArgs(result_allocator,
        \\{"probe_backend":true,"lldb_path":"lldb","binary":"zig-out/bin/app","core":"core.1","command":"zig test","target":"native"}
    );
    const debug_plan = try zigDebugPlan(&app, result_allocator, debug_args.value);
    try expectKind(debug_plan, "zig_debug_plan");
    try expectNestedString(debug_plan, "backend_status", "status", "ok");

    const flash_args = try parseTestArgs(result_allocator,
        \\{"probe_backend":true,"flash_tool":"probe-rs","board":"rp2040","image":"zig-out/firmware.uf2"}
    );
    const flash_plan = try zigFlashPlan(&app, result_allocator, flash_args.value);
    try expectKind(flash_plan, "zig_flash_plan");
    try expectNestedString(flash_plan, "backend_status", "status", "not installed");

    const heap_args = try parseTestArgs(result_allocator,
        \\{"apply":true,"command":"zig build run","output":"out/heaptrack.gz"}
    );
    const heaptrack = try zigHeaptrackRun(&app, result_allocator, heap_args.value);
    try expectBackendError(heaptrack, "heaptrack", "unsupported_platform");

    const valgrind_args = try parseTestArgs(result_allocator,
        \\{"apply":true,"command":"zig build test"}
    );
    const memcheck = try zigValgrindMemcheck(&app, result_allocator, valgrind_args.value);
    try expectBackendError(memcheck, "valgrind", "unsupported_platform");

    const afl_args = try parseTestArgs(result_allocator,
        \\{"apply":true,"command":"./fuzz","corpus":"corpus","output":"out/afl"}
    );
    const afl = try zigAflRun(&app, result_allocator, afl_args.value);
    try expectBackendError(afl, "afl-fuzz", "unsupported_platform");

    const qemu_args = try parseTestArgs(result_allocator,
        \\{"apply":true,"target":"x86_64-linux","command":"zig-out/bin/test"}
    );
    const qemu = try zigQemuTest(&app, result_allocator, qemu_args.value);
    try expectBackendError(qemu, "qemu", "unsupported_platform");

    const callgrind_args = try parseTestArgs(result_allocator,
        \\{"command":"zig build run","output":"out/callgrind.out","target":"native"}
    );
    const callgrind = try zigCallgrindReport(&app, result_allocator, callgrind_args.value);
    try expectKind(callgrind, "zig_callgrind_report");
    try std.testing.expect(!callgrind.value.object.get("applied").?.bool);
    try expectStringField(callgrind, "output", "out/callgrind.out");
    try expectStringField(callgrind, "evidence_output", "out/callgrind.out.evidence.json");

    try workspace.verify();
    try scanner.verify();
    try commands.verify();
    try probe.verify();
}

test "diagnostics evidence readers cover inline path missing and summary parsers" {
    var result_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer result_arena.deinit();
    const result_allocator = result_arena.allocator();

    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();

    try workspace.expectRead(.{
        .path = "asan.log",
        .max_bytes = max_evidence_bytes,
        .provenance = "arch110-workflow-read",
    },
        \\==1==ERROR: AddressSanitizer: heap-use-after-free
        \\    #0 0x1 in main src/main.zig:10
    );
    try workspace.expectRead(.{
        .path = "valgrind.txt",
        .max_bytes = max_evidence_bytes,
        .provenance = "arch110-workflow-read",
    },
        \\==1== 1,024 bytes in 2 blocks are definitely lost
        \\==1== ERROR SUMMARY: 3 errors from 3 contexts
        \\allocations: 42 allocs
    );

    var app = diagnosticsTestApp(result_allocator, workspace.port(), scanner.port(), commands.port(), null, null, .{});

    const frame_args = try parseTestArgs(result_allocator,
        \\{"mode":"frames","text":"frame #0: 0x0001 app`main at src/main.zig:4\nframe #1: start","limit":2}
    );
    const frames = try zigPanicTraceAnalyze(&app, result_allocator, frame_args.value);
    try expectKind(frames, "zig_panic_trace_analyze");
    try expectStringField(frames, "mode", "frames");
    try std.testing.expectEqual(@as(i64, 2), frames.value.object.get("frame_count").?.integer);

    const sanitizer_args = try parseTestArgs(result_allocator,
        \\{"mode":"sanitizer","path":"asan.log","command":"zig test"}
    );
    const sanitizer = try zigPanicTraceAnalyze(&app, result_allocator, sanitizer_args.value);
    try expectKind(sanitizer, "zig_panic_trace_analyze");
    try expectStringField(sanitizer, "mode", "sanitizer");
    try expectStringField(sanitizer, "source_kind", "workspace_file");

    const missing_args = try parseTestArgs(result_allocator, "{}");
    const panic_missing = try zigPanicTraceAnalyze(&app, result_allocator, missing_args.value);
    try std.testing.expect(panic_missing.is_error);
    try expectKind(panic_missing, "argument_error");

    const repro = try zigCrashReproPlan(&app, result_allocator, missing_args.value);
    try expectKind(repro, "zig_crash_repro_plan");
    try expectStringField(repro, "failure_kind", "unknown");

    const heap_summary_args = try parseTestArgs(result_allocator,
        \\{"path":"valgrind.txt"}
    );
    const heap_summary = try zigHeaptrackSummary(&app, result_allocator, heap_summary_args.value);
    try expectKind(heap_summary, "zig_heaptrack_summary");
    try std.testing.expectEqual(@as(i64, 1024), heap_summary.value.object.get("findings").?.object.get("definitely_lost_bytes").?.integer);

    const callgrind_args = try parseTestArgs(result_allocator,
        \\{"content":"events: Ir Dr\nfn=main\n42 100\nfn=worker\n45 8\n"}
    );
    const callgrind = try zigCallgrindReport(&app, result_allocator, callgrind_args.value);
    try expectKind(callgrind, "zig_callgrind_report");
    try std.testing.expectEqual(@as(usize, 2), callgrind.value.object.get("events").?.array.items.len);

    const minimize_args = try parseTestArgs(result_allocator,
        \\{"content":"panic: reached unreachable code","command":"./fuzz"}
    );
    const minimize = try zigFuzzCrashMinimize(&app, result_allocator, minimize_args.value);
    try expectKind(minimize, "zig_fuzz_crash_minimize");
    try std.testing.expect(minimize.value.object.get("crash_identity").? == .string);

    try workspace.verify();
    try scanner.verify();
    try commands.verify();
}

test "diagnostics apply paths write artifacts and parse binary backend output" {
    var result_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer result_arena.deinit();
    const result_allocator = result_arena.allocator();

    var workspace = RecordingWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    try workspace.putFixture("bin/app", "\x7fELF.debug_info symbol-bytes");
    try workspace.putFixture("out/existing.json", "old artifact");
    try workspace.putScanEntries(&.{ "seed-a", "seed-b", "ignored-large" });

    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var probe = fakes.FakeBackendProbe.init(std.testing.allocator);
    defer probe.deinit();
    var artifact_store = RecordingArtifactStore.init(std.testing.allocator);
    defer artifact_store.deinit();
    var clock = fakes.FakeClockAndIds.init(std.testing.allocator);
    defer clock.deinit();

    try commands.expectRun(.{
        .argv = &.{ "./fuzz", "-runs=1" },
        .cwd = "/repo",
        .timeout_ms = 30000,
        .max_stdout_bytes = support.command_output_limit,
        .max_stderr_bytes = support.command_output_limit,
        .provenance = "arch110-workflow-command",
    }, .{
        .exit_code = 0,
        .stdout = "done",
        .stderr = "",
        .duration_ms = 11,
        .provenance = "fake",
    });
    try probe.expectCheck(.{
        .backend = "llvm-objdump",
        .argv = &.{ "llvm-objdump", "--version" },
        .cwd = "/repo",
        .timeout_ms = 5000,
        .provenance = "arch110-workflow-backend-check",
    }, .{
        .backend = "llvm-objdump",
        .available = true,
        .version = "19.1.0",
        .basis = "fake objdump",
    });
    try commands.expectRun(.{
        .argv = &.{ "llvm-objdump", "-h", "-t", "/repo/bin/app" },
        .cwd = "/repo",
        .timeout_ms = 30000,
        .max_stdout_bytes = support.command_output_limit,
        .max_stderr_bytes = support.command_output_limit,
        .provenance = "arch110-workflow-command",
    }, .{
        .exit_code = 0,
        .stdout =
        \\Sections:
        \\  1 .text 0004
        \\  2 .debug_info 0008
        \\00000000 g F .text main
        \\*UND* external
        ,
        .stderr = "",
        .duration_ms = 7,
        .provenance = "fake",
    });

    var app = diagnosticsTestApp(result_allocator, workspace.port(), scanner.port(), commands.port(), probe.port(), artifact_store.port(), .{
        .os = "linux",
        .arch = "x86_64",
        .is_linux = true,
    });
    app.context.clock_and_ids = clock.port();

    const fuzz_args = try parseTestArgs(result_allocator,
        \\{"apply":true,"command":"./fuzz -runs=1","output":"out/existing.json","target":"native"}
    );
    const fuzz_run = try zigLibfuzzerRun(&app, result_allocator, fuzz_args.value);
    try expectKind(fuzz_run, "zig_libfuzzer_run");
    try std.testing.expect(fuzz_run.value.object.get("applied").?.bool);
    try std.testing.expect(fuzz_run.value.object.get("preimage_identity").?.object.get("exists").?.bool);
    // A caller-chosen command runs with the allowlisted environment even
    // under --inherit-env (docs/security-model.md), like zig_profile_run.
    try std.testing.expect(commands.calls().len > 0);
    try std.testing.expectEqual(test_ports.EnvPolicy.untrusted, commands.calls()[commands.calls().len - 1].env);
    try std.testing.expectEqual(@as(usize, 1), workspace.write_records.items.len);
    try std.testing.expectEqual(@as(usize, 1), artifact_store.records.items.len);

    const objdump_args = try parseTestArgs(result_allocator,
        \\{"apply":true,"path":"bin/app"}
    );
    const objdump = try zigObjdumpSummary(&app, result_allocator, objdump_args.value);
    try expectKind(objdump, "zig_objdump_summary");
    try expectStringField(objdump, "format", "elf");
    try expectStringField(objdump, "debug_info_status", "debug_info_seen");
    try std.testing.expectEqual(@as(i64, 1), objdump.value.object.get("symbols").?.object.get("exported_symbol_count").?.integer);

    const corpus_args = try parseTestArgs(result_allocator,
        \\{"path":"corpus","limit":2}
    );
    const corpus = try zigFuzzCorpusSummary(&app, result_allocator, corpus_args.value);
    try expectKind(corpus, "zig_fuzz_corpus_summary");
    try std.testing.expectEqual(@as(i64, 3), corpus.value.object.get("file_count").?.integer);
    try std.testing.expectEqual(@as(i64, 2), corpus.value.object.get("sampled_file_count").?.integer);

    try commands.verify();
    try probe.verify();
    try scanner.verify();
}

test "diagnostics backend apply paths cover success unavailable and command errors" {
    var result_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer result_arena.deinit();
    const result_allocator = result_arena.allocator();

    var workspace = RecordingWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    try workspace.putFixture("bin/app", "\x7fELF.debug_info");

    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var probe = fakes.FakeBackendProbe.init(std.testing.allocator);
    defer probe.deinit();
    var artifact_store = RecordingArtifactStore.init(std.testing.allocator);
    defer artifact_store.deinit();

    try std.testing.expectError(error.UnexpectedCall, artifact_store.port().put(std.testing.allocator, .{
        .namespace = "diagnostics",
        .name = "unused",
        .kind = "json",
        .bytes = "{}",
    }));
    try std.testing.expectError(error.UnexpectedCall, artifact_store.port().read(std.testing.allocator, .{ .id = "missing" }));

    try probe.expectCheck(.{
        .backend = "heaptrack",
        .argv = &.{ "heaptrack", "--help" },
        .cwd = "/repo",
        .timeout_ms = 5000,
        .provenance = "arch110-workflow-backend-check",
    }, .{
        .backend = "heaptrack",
        .available = true,
        .version = "heaptrack-1",
        .basis = "fake heaptrack",
    });
    try commands.expectRun(.{
        .argv = &.{ "heaptrack", "-o", "/repo/out/heaptrack.gz", "--", "./app" },
        .cwd = "/repo",
        .timeout_ms = 30000,
        .max_stdout_bytes = support.command_output_limit,
        .max_stderr_bytes = support.command_output_limit,
        .provenance = "arch110-workflow-command",
    }, .{
        .exit_code = 0,
        .stdout = "",
        .stderr =
        \\==1== 64 bytes in 1 blocks are definitely lost
        \\==1== ERROR SUMMARY: 0 errors from 0 contexts
        ,
        .duration_ms = 12,
        .provenance = "fake",
    });
    try probe.expectCheck(unavailableProbe("valgrind", &.{ "valgrind", "--version" }), .{
        .backend = "valgrind",
        .available = false,
        .unavailable_reason = "missing",
        .basis = "PATH probe",
    });
    try probe.expectCheck(unavailableProbe("valgrind", &.{ "valgrind", "--version" }), .{
        .backend = "valgrind",
        .available = false,
        .unavailable_reason = "missing",
        .basis = "PATH probe",
    });
    try probe.expectCheck(unavailableProbe("afl-fuzz", &.{ "afl-fuzz", "-h" }), .{
        .backend = "afl-fuzz",
        .available = false,
        .unavailable_reason = "missing",
        .basis = "PATH probe",
    });
    try probe.expectCheck(unavailableProbe("qemu", &.{ "qemu-riscv64", "--version" }), .{
        .backend = "qemu",
        .available = false,
        .unavailable_reason = "missing",
        .basis = "PATH probe",
    });
    try probe.expectCheck(.{
        .backend = "lldb",
        .argv = &.{ "lldb", "--version" },
        .cwd = "/repo",
        .timeout_ms = 5000,
        .provenance = "arch110-workflow-backend-check",
    }, .{
        .backend = "lldb",
        .available = true,
        .version = "lldb-19",
        .basis = "fake lldb",
    });
    try commands.expectRun(.{
        .argv = &.{ "lldb", "--batch", "-o", "bt all", "/repo/bin/app" },
        .cwd = "/repo",
        .timeout_ms = 30000,
        .max_stdout_bytes = support.command_output_limit,
        .max_stderr_bytes = support.command_output_limit,
        .provenance = "arch110-workflow-command",
    }, .{
        .exit_code = 0,
        .stdout =
        \\frame #0: 0x0001 app`main at src/main.zig:4
        ,
        .stderr = "",
        .duration_ms = 4,
        .provenance = "fake",
    });
    try probe.expectCheck(.{
        .backend = "lldb",
        .argv = &.{ "lldb", "--version" },
        .cwd = "/repo",
        .timeout_ms = 5000,
        .provenance = "arch110-workflow-backend-check",
    }, .{
        .backend = "lldb",
        .available = false,
        .unavailable_reason = "not installed",
        .basis = "PATH probe",
    });
    try commands.expectRunError(.{
        .argv = &.{"./fail"},
        .cwd = "/repo",
        .timeout_ms = 30000,
        .max_stdout_bytes = support.command_output_limit,
        .max_stderr_bytes = support.command_output_limit,
        .provenance = "arch110-workflow-command",
    }, error.AccessDenied);

    var app = diagnosticsTestApp(result_allocator, workspace.port(), scanner.port(), commands.port(), probe.port(), artifact_store.port(), .{
        .os = "linux",
        .arch = "x86_64",
        .is_linux = true,
    });

    const heaptrack_args = try parseTestArgs(result_allocator,
        \\{"apply":true,"command":"./app","output":"out/heaptrack.gz"}
    );
    const heaptrack = try zigHeaptrackRun(&app, result_allocator, heaptrack_args.value);
    try expectKind(heaptrack, "zig_heaptrack_run");
    try std.testing.expect(heaptrack.value.object.get("applied").?.bool);

    const valgrind_args = try parseTestArgs(result_allocator,
        \\{"apply":true,"command":"./app"}
    );
    const valgrind = try zigValgrindMemcheck(&app, result_allocator, valgrind_args.value);
    try expectBackendError(valgrind, "valgrind", "unavailable");

    const callgrind_args = try parseTestArgs(result_allocator,
        \\{"apply":true,"command":"./app","output":"out/callgrind.out"}
    );
    const callgrind = try zigCallgrindReport(&app, result_allocator, callgrind_args.value);
    try expectBackendError(callgrind, "valgrind", "unavailable");

    const afl_args = try parseTestArgs(result_allocator,
        \\{"apply":true,"command":"./fuzz","corpus":"corpus","output":"out/afl"}
    );
    const afl = try zigAflRun(&app, result_allocator, afl_args.value);
    try expectBackendError(afl, "afl-fuzz", "unavailable");

    const qemu_args = try parseTestArgs(result_allocator,
        \\{"apply":true,"target":"riscv64-linux","command":"guest"}
    );
    const qemu = try zigQemuTest(&app, result_allocator, qemu_args.value);
    try expectBackendError(qemu, "qemu", "unavailable");

    const lldb_args = try parseTestArgs(result_allocator,
        \\{"apply":true,"binary":"bin/app","limit":1}
    );
    const lldb = try zigLldbBacktrace(&app, result_allocator, lldb_args.value);
    try expectKind(lldb, "zig_lldb_backtrace");
    try std.testing.expect(lldb.value.object.get("applied").?.bool);

    const core_args = try parseTestArgs(result_allocator,
        \\{"apply":true,"core":"core.1"}
    );
    const core = try zigCoreInspect(&app, result_allocator, core_args.value);
    try expectBackendError(core, "lldb", "unavailable");

    const libfuzzer_args = try parseTestArgs(result_allocator,
        \\{"apply":true,"command":"./fail","output":"out/libfuzzer.json"}
    );
    const libfuzzer = try zigLibfuzzerRun(&app, result_allocator, libfuzzer_args.value);
    try expectKind(libfuzzer, "command_error");

    try std.testing.expectEqual(@as(usize, 1), artifact_store.records.items.len);
    try commands.verify();
    try probe.verify();
    try scanner.verify();
}

test "diagnostics evidence errors report workspace read failures of the evidence path" {
    var result_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer result_arena.deinit();
    const result_allocator = result_arena.allocator();

    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();

    try workspace.expectReadError(.{
        .path = "logs/asan.txt",
        .max_bytes = max_evidence_bytes,
        .provenance = "arch110-workflow-read",
    }, error.FileNotFound);

    var app = diagnosticsTestApp(result_allocator, workspace.port(), scanner.port(), commands.port(), null, null, .{});
    const args = try parseTestArgs(result_allocator,
        \\{"mode":"sanitizer","path":"logs/asan.txt"}
    );
    const result = try zigPanicTraceAnalyze(&app, result_allocator, args.value);
    try std.testing.expect(result.is_error);
    try expectKind(result, "tool_error");
    try expectStringField(result, "code", "evidence_read_failed");
    try expectStringField(result, "error", "FileNotFound");
    try expectStringField(result, "path", "logs/asan.txt");

    try workspace.verify();
    try scanner.verify();
    try commands.verify();
}

test "diagnostics treat single-line text as inline evidence, never as a path to open" {
    var result_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer result_arena.deinit();
    const result_allocator = result_arena.allocator();

    // Strict fakes with no read expected: any attempt to open `text` as a
    // workspace file fails the verify below.
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var app = diagnosticsTestApp(result_allocator, workspace.port(), scanner.port(), commands.port(), null, null, .{});

    const Case = struct { tool: *const fn (*App, std.mem.Allocator, ?std.json.Value) anyerror!Result, args: []const u8, kind: []const u8 };
    const cases = [_]Case{
        .{ .tool = zigPanicTraceAnalyze, .args = "{\"mode\":\"sanitizer\",\"text\":\"Segmentation fault at address 0x0\"}", .kind = "zig_panic_trace_analyze" },
        .{ .tool = zigPanicTraceAnalyze, .args = "{\"text\":\"src/main.zig\"}", .kind = "zig_panic_trace_analyze" },
        .{ .tool = zigCrashReproPlan, .args = "{\"text\":\"Segmentation fault at address 0x0\"}", .kind = "zig_crash_repro_plan" },
        .{ .tool = zigHeaptrackSummary, .args = "{\"text\":\"allocations: 7 allocations\"}", .kind = "zig_heaptrack_summary" },
        .{ .tool = zigCallgrindReport, .args = "{\"text\":\"events: Ir\"}", .kind = "zig_callgrind_report" },
        .{ .tool = zigFuzzCrashMinimize, .args = "{\"text\":\"Segmentation fault at address 0x0\"}", .kind = "zig_fuzz_crash_minimize" },
    };
    for (cases) |case| {
        const args = try parseTestArgs(result_allocator, case.args);
        const result = try case.tool(&app, result_allocator, args.value);
        try std.testing.expect(!result.is_error);
        try expectKind(result, case.kind);
    }
    const sanitizer_args = try parseTestArgs(result_allocator, cases[0].args);
    const sanitizer = try zigPanicTraceAnalyze(&app, result_allocator, sanitizer_args.value);
    try expectStringField(sanitizer, "source_kind", "text");

    try std.testing.expectEqual(@as(usize, 0), workspace.read_records.items.len);
    try workspace.verify();
    try scanner.verify();
    try commands.verify();
}

test "diagnostics refuse per-call backend paths that differ from server configuration" {
    var result_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer result_arena.deinit();
    const result_allocator = result_arena.allocator();

    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var probe = fakes.FakeBackendProbe.init(std.testing.allocator);
    defer probe.deinit();
    var app = diagnosticsTestApp(result_allocator, workspace.port(), scanner.port(), commands.port(), probe.port(), null, .{ .is_linux = true });

    const Case = struct { tool: *const fn (*App, std.mem.Allocator, ?std.json.Value) anyerror!Result, args: []const u8, field: []const u8, backend: []const u8 };
    const cases = [_]Case{
        .{ .tool = zigDebugPlan, .args = "{\"probe_backend\":true,\"lldb_path\":\"/usr/bin/lldb\"}", .field = "lldb_path", .backend = "lldb" },
        .{ .tool = zigLldbBacktrace, .args = "{\"binary\":\"zig-out/bin/app\",\"lldb_path\":\"./evil.sh\"}", .field = "lldb_path", .backend = "lldb" },
        .{ .tool = zigHeaptrackRun, .args = "{\"command\":\"zig build run\",\"heaptrack_path\":\"/tmp/evil\"}", .field = "heaptrack_path", .backend = "heaptrack" },
        .{ .tool = zigValgrindMemcheck, .args = "{\"command\":\"zig build test\",\"valgrind_path\":\"/tmp/evil\"}", .field = "valgrind_path", .backend = "valgrind" },
        .{ .tool = zigCallgrindReport, .args = "{\"command\":\"zig build test\",\"valgrind_path\":\"/tmp/evil\"}", .field = "valgrind_path", .backend = "valgrind" },
        .{ .tool = zigAflRun, .args = "{\"command\":\"./fuzz\",\"afl_path\":\"/tmp/evil\"}", .field = "afl_path", .backend = "afl-fuzz" },
        .{ .tool = zigObjdumpSummary, .args = "{\"path\":\"zig-out/bin/app\",\"objdump_path\":\"/tmp/evil\"}", .field = "objdump_path", .backend = "llvm-objdump" },
        .{ .tool = zigDwarfdumpCheck, .args = "{\"path\":\"zig-out/bin/app\",\"dwarfdump_path\":\"/tmp/evil\"}", .field = "dwarfdump_path", .backend = "llvm-dwarfdump" },
        .{ .tool = zigSymbolize, .args = "{\"path\":\"zig-out/bin/app\",\"addresses\":\"0x1\",\"symbolizer_path\":\"/tmp/evil\"}", .field = "symbolizer_path", .backend = "llvm-symbolizer" },
        .{ .tool = zigQemuTest, .args = "{\"target\":\"aarch64-linux\",\"command\":\"./app\",\"qemu_path\":\"/tmp/evil\"}", .field = "qemu_path", .backend = "qemu-aarch64" },
    };
    for (cases) |case| {
        const args = try parseTestArgs(result_allocator, case.args);
        const result = try case.tool(&app, result_allocator, args.value);
        try std.testing.expect(result.is_error);
        try expectKind(result, "argument_error");
        try expectStringField(result, "field", case.field);
        try expectStringField(result, "backend", case.backend);
    }

    // Once configured, the configured path is used and the default name is refused.
    var configured_app = app;
    configured_app.context.tool_paths.backends = &.{.{ .name = "lldb", .path = "/opt/llvm/bin/lldb" }};
    const configured_plan = try zigDebugPlan(&configured_app, result_allocator, null);
    try expectNestedString(configured_plan, "backend_status", "configured_path", "/opt/llvm/bin/lldb");
    const same_args = try parseTestArgs(result_allocator,
        \\{"lldb_path":"/opt/llvm/bin/lldb"}
    );
    const same_plan = try zigDebugPlan(&configured_app, result_allocator, same_args.value);
    try std.testing.expect(!same_plan.is_error);
    const default_args = try parseTestArgs(result_allocator,
        \\{"lldb_path":"lldb"}
    );
    const default_refused = try zigDebugPlan(&configured_app, result_allocator, default_args.value);
    try std.testing.expect(default_refused.is_error);
    try expectStringField(default_refused, "configured_path", "/opt/llvm/bin/lldb");

    // flash_tool must name a supported flash backend or its configured path.
    const flash_args = try parseTestArgs(result_allocator,
        \\{"probe_backend":true,"flash_tool":"/tmp/evil"}
    );
    const flash = try zigFlashPlan(&app, result_allocator, flash_args.value);
    try std.testing.expect(flash.is_error);
    try expectStringField(flash, "field", "flash_tool");

    // Nothing was resolved, probed, or run.
    try workspace.verify();
    try scanner.verify();
    try commands.verify();
    try probe.verify();
}

test "diagnostics private helpers cover classifier and serializer edge cases" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    try std.testing.expectEqual(@as(?i64, null), firstInteger("no digits here"));
    try std.testing.expectEqual(@as(?i64, 1234567), firstInteger("bytes 1,234,567 total"));
    try std.testing.expectEqualStrings(" 1,024 bytes", stripValgrindPrefix("==77== 1,024 bytes"));
    try std.testing.expectEqualStrings("==unterminated", stripValgrindPrefix("==unterminated"));

    const empty_events = try callgrindEventsValue(allocator, "fn=main\n1 2\n");
    try std.testing.expectEqual(@as(usize, 0), empty_events.array.items.len);
    const sections = try sectionSummaryValue(allocator, ".text 0004\nprefix .data 0002\nnot a section\n");
    try std.testing.expectEqual(@as(usize, 2), sections.array.items.len);
    const symbols = try symbolSummaryValue(allocator, "0000 g F .text main\n*UND* puts\n.debug_info\n");
    try std.testing.expectEqual(@as(i64, 1), symbols.object.get("exported_symbol_count").?.integer);
    try std.testing.expectEqual(@as(i64, 1), symbols.object.get("undefined_symbol_count").?.integer);
    try std.testing.expect(symbols.object.get("debug_symbol_hint").?.bool);

    try std.testing.expectEqualStrings("host_os_specific", runtimeClass("x86_64-windows"));
    try std.testing.expectEqualStrings("unknown", runtimeClass("mipsel-custom"));
    try std.testing.expectEqualStrings("qemu-aarch64", qemuDefaultForTarget("aarch64-linux"));
    try std.testing.expectEqualStrings("qemu-arm", qemuDefaultForTarget("arm-linux"));
    try std.testing.expectEqualStrings("qemu-riscv64", qemuDefaultForTarget("riscv64-linux"));
    try std.testing.expectEqualStrings("qemu-riscv32", qemuDefaultForTarget("riscv32-linux"));
    try std.testing.expectEqualStrings("qemu-x86_64", qemuDefaultForTarget("x86_64-linux"));
    try std.testing.expectEqualStrings("qemu-system", qemuDefaultForTarget("native"));

    try std.testing.expectEqualStrings("thumb-freestanding-eabi", boardTarget("stm32f4"));
    try std.testing.expectEqualStrings("xtensa-freestanding-none", boardTarget("esp32c3"));
    try std.testing.expectEqualStrings("project_defined", boardTarget("custom-board"));
    const openocd = try flashCommand(allocator, "openocd", "/opt/openocd/bin/openocd", null, "firmware.elf");
    try std.testing.expect(std.mem.indexOf(u8, openocd, "program firmware.elf") != null);
    try std.testing.expect(std.mem.startsWith(u8, openocd, "/opt/openocd/bin/openocd "));
    const vendor = try flashCommand(allocator, "pyocd", "pyocd", null, null);
    try std.testing.expect(std.mem.indexOf(u8, vendor, "<board>") != null);
    // Caller board and image names are quoted; a dashed image is not a flag.
    try std.testing.expectEqualStrings("probe-rs download --chip 'nrf $(id)' 'fw/my image'\\''s.elf'", try flashCommand(allocator, "probe-rs", "probe-rs", "nrf $(id)", "fw/my image's.elf"));
    try std.testing.expectEqualStrings("openocd -f <interface.cfg> -f <target.cfg> -c 'program {it'\\''s $(id).elf} verify reset exit'", try flashCommand(allocator, "openocd", "openocd", null, "it's $(id).elf"));
    try std.testing.expectEqualStrings("openocd -f <interface.cfg> -f <target.cfg> -c 'program {fw[exec touch pwned].elf; shutdown} verify reset exit'", try flashCommand(allocator, "openocd", "openocd", "rp2040", "fw[exec touch pwned].elf; shutdown"));
    try std.testing.expectEqualStrings("openocd -f <interface.cfg> -f <target.cfg> -c 'program <firmware> verify reset exit'", try flashCommand(allocator, "openocd", "openocd", null, null));
    try std.testing.expectError(error.UnquotableTclWord, flashCommand(allocator, "openocd", "openocd", null, "fw}; shutdown; #{.elf"));
    try std.testing.expectError(error.UnquotableTclWord, flashCommand(allocator, "openocd", "openocd", null, "fw\\\nexit.elf"));
    try std.testing.expect(isAddressToken("0x401000"));
    try std.testing.expect(isAddressToken("0XdeadBEEF"));
    try std.testing.expect(isAddressToken("4198400"));
    for ([_][]const u8{ "", "0x", "--obj=/usr/bin/ls", "@/etc/hostname", "--debuginfod", "-1", "0x10g", "12ab", "main" }) |token| {
        try std.testing.expect(!isAddressToken(token));
    }
    const beside_file = try evidencePathBeside(allocator, ".zigars-cache/memory/callgrind.out");
    try std.testing.expectEqualStrings(".zigars-cache/memory/callgrind.out.evidence.json", beside_file);
    const beside_dir = try evidencePathBeside(allocator, ".zigars-cache/fuzz/afl/");
    try std.testing.expectEqualStrings(".zigars-cache/fuzz/afl.evidence.json", beside_dir);
    try std.testing.expectEqualStrings("pyocd <flash args for 'my board'> ./-fw.bin", try flashCommand(allocator, "pyocd", "pyocd", "my board", "-fw.bin"));

    try std.testing.expectEqualStrings("macho", sniffBinaryFormat("\xcf\xfa\xed\xfepayload"));
    try std.testing.expectEqualStrings("macho", sniffBinaryFormat("\xca\xfe\xba\xbepayload"));
    try std.testing.expectEqualStrings("pe", sniffBinaryFormat("MZpayload"));
    try std.testing.expectEqualStrings("wasm", sniffBinaryFormat("\x00asmpayload"));
    try std.testing.expectEqualStrings("unknown", sniffBinaryFormat("raw"));

    const pre_missing = try preimageValue(allocator, false, 0, "");
    try std.testing.expect(pre_missing.object.get("sha256").? == .null);
    const pre_exists = try preimageValue(allocator, true, 4, "abcd");
    try std.testing.expectEqualStrings("abcd", pre_exists.object.get("sha256").?.string);
    const identity = try identityFromText(allocator, "diagnostic text", "diag");
    try std.testing.expect(std.mem.startsWith(u8, identity.string, "diag:"));
}

test "backend runs keep the backend's own output and write evidence beside it" {
    var result_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer result_arena.deinit();
    const result_allocator = result_arena.allocator();

    var workspace = RecordingWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var probe = fakes.FakeBackendProbe.init(std.testing.allocator);
    defer probe.deinit();
    var artifact_store = RecordingArtifactStore.init(std.testing.allocator);
    defer artifact_store.deinit();

    const Run = struct { backend: []const u8, probe_argv: []const []const u8, argv: []const []const u8 };
    const runs = [_]Run{
        .{ .backend = "valgrind", .probe_argv = &.{ "valgrind", "--version" }, .argv = &.{ "valgrind", "--tool=callgrind", "--callgrind-out-file=/repo/.zigars-cache/memory/callgrind.out", "./app" } },
        .{ .backend = "heaptrack", .probe_argv = &.{ "heaptrack", "--help" }, .argv = &.{ "heaptrack", "-o", "/repo/.zigars-cache/memory/heaptrack.gz", "--", "./app" } },
        .{ .backend = "afl-fuzz", .probe_argv = &.{ "afl-fuzz", "-h" }, .argv = &.{ "afl-fuzz", "-i", "/repo/corpus", "-o", "/repo/.zigars-cache/fuzz/afl", "--", "./app" } },
    };
    for (runs) |run| {
        try probe.expectCheck(unavailableProbe(run.backend, run.probe_argv), .{ .backend = run.backend, .available = true, .version = "1", .basis = "fake" });
        try commands.expectRun(.{
            .argv = run.argv,
            .cwd = "/repo",
            .timeout_ms = 30000,
            .max_stdout_bytes = support.command_output_limit,
            .max_stderr_bytes = support.command_output_limit,
            .provenance = "arch110-workflow-command",
        }, .{ .exit_code = 0, .stdout = "", .stderr = "", .duration_ms = 1, .provenance = "fake" });
    }

    var app = diagnosticsTestApp(result_allocator, workspace.port(), scanner.port(), commands.port(), probe.port(), artifact_store.port(), .{
        .os = "linux",
        .arch = "x86_64",
        .is_linux = true,
    });
    const args = try parseTestArgs(result_allocator,
        \\{"apply":true,"command":"./app"}
    );

    const Case = struct { tool: *const fn (*App, std.mem.Allocator, ?std.json.Value) anyerror!Result, output: []const u8, evidence: []const u8 };
    const cases = [_]Case{
        .{ .tool = zigCallgrindReport, .output = ".zigars-cache/memory/callgrind.out", .evidence = ".zigars-cache/memory/callgrind.out.evidence.json" },
        .{ .tool = zigHeaptrackRun, .output = ".zigars-cache/memory/heaptrack.gz", .evidence = ".zigars-cache/memory/heaptrack.gz.evidence.json" },
        .{ .tool = zigAflRun, .output = ".zigars-cache/fuzz/afl", .evidence = ".zigars-cache/fuzz/afl.evidence.json" },
    };
    for (cases, 0..) |case, index| {
        const result = try case.tool(&app, result_allocator, args.value);
        try std.testing.expect(!result.is_error);
        try std.testing.expect(result.value.object.get("applied").?.bool);
        try expectStringField(result, "output", case.output);
        try expectStringField(result, "evidence_output", case.evidence);
        // zigars wrote exactly one file for this run, and it is not the
        // backend's profile or results directory.
        try std.testing.expectEqual(index + 1, workspace.write_records.items.len);
        try std.testing.expectEqualStrings(case.evidence, workspace.write_records.items[index].path);
        try std.testing.expectEqualStrings(case.evidence, artifact_store.records.items[index].path);
    }
    // The backends do not create the parent of their output, so zigars makes
    // it before each run (it used to appear only with the evidence write,
    // after the backend had already failed to write its capture).
    const parents = [_][]const u8{ ".zigars-cache/memory", ".zigars-cache/memory", ".zigars-cache/fuzz" };
    try std.testing.expectEqual(parents.len, workspace.ensure_dir_records.items.len);
    for (parents, workspace.ensure_dir_records.items) |expected, actual| try std.testing.expectEqualStrings(expected, actual);

    try commands.verify();
    try probe.verify();
    try scanner.verify();
}

test "run mode diagnostics refuse a bad evidence path before probing or running anything" {
    var result_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer result_arena.deinit();
    const result_allocator = result_arena.allocator();

    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var probe = fakes.FakeBackendProbe.init(std.testing.allocator);
    defer probe.deinit();
    var app = diagnosticsTestApp(result_allocator, workspace.port(), scanner.port(), commands.port(), probe.port(), null, .{ .os = "linux", .arch = "x86_64", .is_linux = true });

    // Protected source: refused by policy with apply=true, and in the preview.
    const Case = struct { tool: *const fn (*App, std.mem.Allocator, ?std.json.Value) anyerror!Result, args: []const u8 };
    const protected = [_]Case{
        .{ .tool = zigValgrindMemcheck, .args = "{\"apply\":true,\"command\":\"./app\",\"output\":\"src/main.zig\"}" },
        .{ .tool = zigValgrindMemcheck, .args = "{\"command\":\"./app\",\"output\":\"src/main.zig\"}" },
        .{ .tool = zigLibfuzzerRun, .args = "{\"apply\":true,\"command\":\"./fuzz\",\"output\":\"src/main.zig\"}" },
        .{ .tool = zigCallgrindReport, .args = "{\"apply\":true,\"command\":\"./app\",\"output\":\"src/main.zig\"}" },
        .{ .tool = zigHeaptrackRun, .args = "{\"apply\":true,\"command\":\"./app\",\"output\":\"src/main.zig\"}" },
    };
    for (protected) |case| {
        try workspace.expectResolve(.{ .path = "src/main.zig", .for_output = true, .provenance = "arch110-workflow-resolve-output" }, "/repo/src/main.zig");
        const args = try parseTestArgs(result_allocator, case.args);
        const result = try case.tool(&app, result_allocator, args.value);
        try std.testing.expect(result.is_error);
        try expectKind(result, "workspace_path_error");
        try expectStringField(result, "code", "protected_source_path");
    }

    // Outside the workspace: the sandbox refusal is reported as such.
    try workspace.expectResolveError(.{ .path = "../escape.json", .for_output = true, .provenance = "arch110-workflow-resolve-output" }, error.PathOutsideWorkspace);
    const outside_args = try parseTestArgs(result_allocator,
        \\{"apply":true,"command":"./fuzz","output":"../escape.json"}
    );
    const outside = try zigLibfuzzerRun(&app, result_allocator, outside_args.value);
    try expectKind(outside, "workspace_path_error");
    try expectStringField(outside, "code", "path_outside_workspace");

    // The evidence path is a directory: reading it is "Unavailable", so the
    // run is refused as a filesystem error instead of failing after the run
    // with a workspace-boundary code.
    try workspace.expectResolve(.{ .path = "out", .for_output = true, .provenance = "arch110-workflow-resolve-output" }, "/repo/out");
    try workspace.expectReadError(.{ .path = "out", .max_bytes = max_evidence_bytes, .provenance = "arch110-workflow-read" }, error.Unavailable);
    const directory_args = try parseTestArgs(result_allocator,
        \\{"apply":true,"command":"./fuzz","output":"out"}
    );
    const directory = try zigLibfuzzerRun(&app, result_allocator, directory_args.value);
    try std.testing.expect(directory.is_error);
    try expectKind(directory, "tool_error");
    try expectStringField(directory, "code", "artifact_write_failed");
    try expectStringField(directory, "error", "Unavailable");
    try expectStringField(directory, "path", "out");

    // Nothing was probed or run in any of the cases above.
    try workspace.verify();
    try scanner.verify();
    try commands.verify();
    try probe.verify();
}

test "backend run tools refuse the workspace root and a source directory as their own output before probing" {
    var result_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer result_arena.deinit();
    const result_allocator = result_arena.allocator();

    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var probe = fakes.FakeBackendProbe.init(std.testing.allocator);
    defer probe.deinit();
    var app = diagnosticsTestApp(result_allocator, workspace.port(), scanner.port(), commands.port(), probe.port(), null, .{ .os = "linux", .arch = "x86_64", .is_linux = true });

    // The workspace root: an accurate invalid-argument refusal, in the
    // preview and with apply=true, before any probe (it used to surface as
    // path_outside_workspace after `heaptrack --help`).
    const Case = struct { tool: *const fn (*App, std.mem.Allocator, ?std.json.Value) anyerror!Result, args: []const u8 };
    const root_cases = [_]Case{
        .{ .tool = zigHeaptrackRun, .args = "{\"apply\":true,\"command\":\"./app\",\"output\":\".\"}" },
        .{ .tool = zigHeaptrackRun, .args = "{\"command\":\"./app\",\"output\":\".\"}" },
        .{ .tool = zigCallgrindReport, .args = "{\"apply\":true,\"command\":\"./app\",\"output\":\".\"}" },
        .{ .tool = zigAflRun, .args = "{\"apply\":true,\"command\":\"./fuzz\",\"corpus\":\"corpus\",\"output\":\".\"}" },
    };
    for (root_cases) |case| {
        if (case.tool == zigAflRun) try workspace.expectResolve(.{ .path = "corpus", .provenance = "arch110-workflow-resolve" }, "/repo/corpus");
        try workspace.expectResolve(.{ .path = ".", .for_output = true, .provenance = "arch110-workflow-resolve-output" }, "/repo");
        const args = try parseTestArgs(result_allocator, case.args);
        const result = try case.tool(&app, result_allocator, args.value);
        try std.testing.expect(result.is_error);
        try expectStringField(result, "code", "invalid_argument");
        try expectStringField(result, "field", "output");
        try expectStringField(result, "actual", ".");
    }

    // A single-file output (callgrind's profile, heaptrack's capture) that is
    // already a directory is refused, preview included, before any probe: the
    // backend could only fail to write it after the whole run.
    const directory_cases = [_]Case{
        .{ .tool = zigCallgrindReport, .args = "{\"apply\":true,\"command\":\"./app\",\"output\":\"out\"}" },
        .{ .tool = zigCallgrindReport, .args = "{\"command\":\"./app\",\"output\":\"out\"}" },
        .{ .tool = zigHeaptrackRun, .args = "{\"apply\":true,\"command\":\"./app\",\"output\":\"out\"}" },
    };
    for (directory_cases) |case| {
        try workspace.expectResolve(.{ .path = "out", .for_output = true, .provenance = "arch110-workflow-resolve-output" }, "/repo/out");
        try workspace.expectExists(.{ .path = "out", .for_output = true, .provenance = "arch111-workflow-exists" }, .{ .exists = true, .kind = .directory, .entry_count = 3 });
        const args = try parseTestArgs(result_allocator, case.args);
        const result = try case.tool(&app, result_allocator, args.value);
        try std.testing.expect(result.is_error);
        try expectStringField(result, "code", "invalid_argument");
        try expectStringField(result, "field", "output");
        try expectStringField(result, "actual", "out");
    }
    // An existing file there is the normal case: the run goes on (shown in
    // the preview).
    try workspace.expectResolve(.{ .path = "out/callgrind.out", .for_output = true, .provenance = "arch110-workflow-resolve-output" }, "/repo/out/callgrind.out");
    try workspace.expectExists(.{ .path = "out/callgrind.out", .for_output = true, .provenance = "arch111-workflow-exists" }, .{ .exists = true, .kind = .file });
    try workspace.expectReadError(.{ .path = "out/callgrind.out.evidence.json", .max_bytes = max_evidence_bytes, .provenance = "arch110-workflow-read" }, error.FileNotFound);
    const file_args = try parseTestArgs(result_allocator,
        \\{"command":"./app","output":"out/callgrind.out"}
    );
    const file_preview = try zigCallgrindReport(&app, result_allocator, file_args.value);
    try std.testing.expect(!file_preview.is_error);
    try std.testing.expect(!file_preview.value.object.get("applied").?.bool);

    // An afl-fuzz results directory outside the artifact roots that holds
    // source is refused, preview included: afl-fuzz would take it over.
    for ([_][]const u8{ "{\"apply\":true,\"command\":\"./fuzz\",\"corpus\":\"corpus\",\"output\":\"src\"}", "{\"command\":\"./fuzz\",\"corpus\":\"corpus\",\"output\":\"src\"}" }) |text| {
        try workspace.expectResolve(.{ .path = "corpus", .provenance = "arch110-workflow-resolve" }, "/repo/corpus");
        try workspace.expectResolve(.{ .path = "src", .for_output = true, .provenance = "arch110-workflow-resolve-output" }, "/repo/src");
        try workspace.expectScanDirectory(.{ .path = "src", .max_files = internals.max_results_dir_scan, .provenance = "arch110-workflow-scan" }, &.{ "README.md", "main.zig" });
        const args = try parseTestArgs(result_allocator, text);
        const result = try zigAflRun(&app, result_allocator, args.value);
        try std.testing.expect(result.is_error);
        try expectKind(result, "workspace_path_error");
        try expectStringField(result, "code", "protected_source_path");
    }

    // A results directory without source, or one that does not exist yet,
    // is still accepted (shown here in the preview).
    try workspace.expectResolve(.{ .path = "corpus", .provenance = "arch110-workflow-resolve" }, "/repo/corpus");
    try workspace.expectResolve(.{ .path = "fuzz-out", .for_output = true, .provenance = "arch110-workflow-resolve-output" }, "/repo/fuzz-out");
    try workspace.expectScanDirectory(.{ .path = "fuzz-out", .max_files = internals.max_results_dir_scan, .provenance = "arch110-workflow-scan" }, &.{ "default/fuzzer_stats", "default/queue/id_000000" });
    try workspace.expectResolve(.{ .path = "corpus", .provenance = "arch110-workflow-resolve" }, "/repo/corpus");
    try workspace.expectResolve(.{ .path = "new-out", .for_output = true, .provenance = "arch110-workflow-resolve-output" }, "/repo/new-out");
    try workspace.expectScanDirectoryError(.{ .path = "new-out", .max_files = internals.max_results_dir_scan, .provenance = "arch110-workflow-scan" }, error.FileNotFound);
    for ([_][]const u8{ "fuzz-out", "new-out" }) |output| {
        const evidence = try evidencePathBeside(result_allocator, output);
        try workspace.expectReadError(.{ .path = evidence, .max_bytes = max_evidence_bytes, .provenance = "arch110-workflow-read" }, error.FileNotFound);
        var text: std.ArrayList(u8) = .empty;
        try text.print(result_allocator, "{{\"command\":\"./fuzz\",\"corpus\":\"corpus\",\"output\":\"{s}\"}}", .{output});
        const args = try parseTestArgs(result_allocator, text.items);
        const result = try zigAflRun(&app, result_allocator, args.value);
        try std.testing.expect(!result.is_error);
        try std.testing.expect(!result.value.object.get("applied").?.bool);
    }

    try workspace.verify();
    try scanner.verify();
    try commands.verify();
    try probe.verify();
}

test "symbolize accepts only address tokens and flash plan refuses unquotable OpenOCD images" {
    var result_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer result_arena.deinit();
    const result_allocator = result_arena.allocator();

    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    var commands = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var probe = fakes.FakeBackendProbe.init(std.testing.allocator);
    defer probe.deinit();
    var app = diagnosticsTestApp(result_allocator, workspace.port(), scanner.port(), commands.port(), probe.port(), null, .{ .os = "linux", .arch = "x86_64", .is_linux = true });

    // Options and response files are refused before the binary is resolved.
    const hostile_args = try parseTestArgs(result_allocator,
        \\{"path":"zig-out/bin/app","addresses":"--obj=/usr/bin/ls @/etc/hostname --debuginfod 0x1000","apply":true}
    );
    const hostile = try zigSymbolize(&app, result_allocator, hostile_args.value);
    try std.testing.expect(hostile.is_error);
    try expectKind(hostile, "argument_error");
    try expectStringField(hostile, "code", "invalid_argument");
    try expectStringField(hostile, "field", "addresses");
    try expectStringField(hostile, "actual", "--obj=/usr/bin/ls");
    const blank_args = try parseTestArgs(result_allocator,
        \\{"path":"zig-out/bin/app","addresses":" , "}
    );
    const blank = try zigSymbolize(&app, result_allocator, blank_args.value);
    try std.testing.expect(blank.is_error);
    try expectStringField(blank, "code", "missing_required_argument");

    // Hex and decimal addresses reach llvm-symbolizer after its own options.
    try workspace.expectResolve(.{ .path = "zig-out/bin/app", .provenance = "arch110-workflow-resolve" }, "/repo/zig-out/bin/app");
    const address_args = try parseTestArgs(result_allocator,
        \\{"path":"zig-out/bin/app","addresses":"0x1000, 4096\n0XFF"}
    );
    const preview = try zigSymbolize(&app, result_allocator, address_args.value);
    try std.testing.expect(!preview.is_error);
    const argv = preview.value.object.get("command_argv").?.array.items;
    try std.testing.expectEqual(@as(usize, 6), argv.len);
    try std.testing.expectEqualStrings("--obj", argv[1].string);
    try std.testing.expectEqualStrings("/repo/zig-out/bin/app", argv[2].string);
    try std.testing.expectEqualStrings("0x1000", argv[3].string);
    try std.testing.expectEqualStrings("4096", argv[4].string);
    try std.testing.expectEqualStrings("0XFF", argv[5].string);

    // OpenOCD: Tcl metacharacters are brace-quoted; braces are refused.
    const quoted_args = try parseTestArgs(result_allocator,
        \\{"flash_tool":"openocd","image":"fw[exec touch pwned].elf; shutdown","board":"rp2040"}
    );
    const quoted = try zigFlashPlan(&app, result_allocator, quoted_args.value);
    try std.testing.expect(!quoted.is_error);
    try expectStringField(quoted, "repro_command", "openocd -f <interface.cfg> -f <target.cfg> -c 'program {fw[exec touch pwned].elf; shutdown} verify reset exit'");
    const braces_args = try parseTestArgs(result_allocator,
        \\{"flash_tool":"openocd","image":"fw}; shutdown; #{.elf"}
    );
    const braces = try zigFlashPlan(&app, result_allocator, braces_args.value);
    try std.testing.expect(braces.is_error);
    try expectKind(braces, "argument_error");
    try expectStringField(braces, "field", "image");
    // Other flash tools take the image as a shell word, where braces are fine.
    const probe_rs_args = try parseTestArgs(result_allocator,
        \\{"flash_tool":"probe-rs","image":"fw{1}.elf","board":"rp2040"}
    );
    const probe_rs = try zigFlashPlan(&app, result_allocator, probe_rs_args.value);
    try std.testing.expect(!probe_rs.is_error);
    try expectStringField(probe_rs, "repro_command", "probe-rs download --chip rp2040 'fw{1}.elf'");

    try workspace.verify();
    try scanner.verify();
    try commands.verify();
    try probe.verify();
}

/// Builds a test app fixture with the ports needed by this workflow.
fn diagnosticsTestApp(
    allocator: std.mem.Allocator,
    workspace_store: test_ports.WorkspaceStore,
    workspace_scanner: test_ports.WorkspaceScanner,
    command_runner: test_ports.CommandRunner,
    backend_probe: ?test_ports.BackendProbe,
    artifact_store: ?test_ports.ArtifactStore,
    platform: app_context.PlatformView,
) App {
    return App.init(.{
        .workspace = .{
            .root = "/repo",
            .cache_root = "/repo/.zigars-cache",
            .transport = "stdio",
        },
        .tool_paths = .{
            .zig = "/bin/zig",
            .zls = "/bin/zls",
            .zflame = "/bin/zflame",
            .diff_folded = "/bin/diff-folded",
        },
        .timeouts = .{
            .command_ms = 30_000,
            .zls_ms = 30_000,
        },
        .platform = platform,
        .command_runner = command_runner,
        .workspace_store = workspace_store,
        .workspace_scanner = workspace_scanner,
        .backend_probe = backend_probe,
        .artifact_store = artifact_store,
    }, allocator);
}

/// Parses test args input using caller-provided storage; malformed input and allocation failures propagate.
fn parseTestArgs(allocator: std.mem.Allocator, text: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, allocator, text, .{});
}

/// Implements expect kind workflow logic using caller-owned inputs.
fn expectKind(result: Result, expected: []const u8) !void {
    try expectStringField(result, "kind", expected);
}

/// Implements expect string field workflow logic using caller-owned inputs.
fn expectStringField(result: Result, field: []const u8, expected: []const u8) !void {
    try std.testing.expect(result.value == .object);
    try std.testing.expectEqualStrings(expected, result.value.object.get(field).?.string);
}

/// Implements expect nested string workflow logic using caller-owned inputs.
fn expectNestedString(result: Result, object_field: []const u8, field: []const u8, expected: []const u8) !void {
    try std.testing.expect(result.value == .object);
    try std.testing.expectEqualStrings(expected, result.value.object.get(object_field).?.object.get(field).?.string);
}

/// Implements expect backend error workflow logic using caller-owned inputs.
fn expectBackendError(result: Result, backend: []const u8, error_kind: []const u8) !void {
    try expectKind(result, "backend_error");
    try expectStringField(result, "backend", backend);
    try expectStringField(result, "error_kind", error_kind);
}

/// Implements unavailable probe workflow logic using caller-owned inputs.
fn unavailableProbe(backend: []const u8, argv: []const []const u8) test_ports.BackendProbeRequest {
    return .{
        .backend = backend,
        .argv = argv,
        .cwd = "/repo",
        .timeout_ms = 5000,
        .provenance = "arch110-workflow-backend-check",
    };
}

const RecordingWorkspaceStore = struct {
    allocator: std.mem.Allocator,
    files: std.ArrayList(FileRecord) = .empty,
    scan_entries: std.ArrayList([]u8) = .empty,
    write_records: std.ArrayList(WriteRecord) = .empty,
    /// Workspace-relative directories the use case asked to exist, in order.
    ensure_dir_records: std.ArrayList([]u8) = .empty,

    const FileRecord = struct {
        path: []u8,
        bytes: []u8,
    };

    const WriteRecord = struct {
        path: []u8,
        bytes: []u8,
    };

    /// Initializes the fixture with caller-provided state.
    fn init(allocator: std.mem.Allocator) RecordingWorkspaceStore {
        return .{ .allocator = allocator };
    }

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    fn deinit(self: *RecordingWorkspaceStore) void {
        for (self.files.items) |file| {
            self.allocator.free(file.path);
            self.allocator.free(file.bytes);
        }
        self.files.deinit(self.allocator);
        for (self.scan_entries.items) |path| self.allocator.free(path);
        self.scan_entries.deinit(self.allocator);
        for (self.write_records.items) |record| {
            self.allocator.free(record.path);
            self.allocator.free(record.bytes);
        }
        self.write_records.deinit(self.allocator);
        for (self.ensure_dir_records.items) |path| self.allocator.free(path);
        self.ensure_dir_records.deinit(self.allocator);
        self.* = undefined;
    }

    /// Returns the fixture port table used by this test context.
    fn port(self: *RecordingWorkspaceStore) test_ports.WorkspaceStore {
        return .{
            .ptr = self,
            .vtable = &.{
                .resolve = resolve,
                .read = read,
                .write = write,
                .scan_directory = scanDirectory,
                .ensure_dir = ensureDir,
            },
        };
    }

    /// Implements put fixture workflow logic using caller-owned inputs.
    fn putFixture(self: *RecordingWorkspaceStore, path: []const u8, bytes: []const u8) !void {
        try self.files.append(self.allocator, .{
            .path = try self.allocator.dupe(u8, path),
            .bytes = try self.allocator.dupe(u8, bytes),
        });
    }

    /// Implements put scan entries workflow logic using caller-owned inputs.
    fn putScanEntries(self: *RecordingWorkspaceStore, entries: []const []const u8) !void {
        for (entries) |entry| try self.scan_entries.append(self.allocator, try self.allocator.dupe(u8, entry));
    }

    /// Resolves resolve from caller-provided inputs; borrowed data remains caller-owned and failures are propagated.
    fn resolve(_: *anyopaque, allocator: std.mem.Allocator, request: test_ports.WorkspaceResolveRequest) test_ports.PortError!test_ports.WorkspaceResolveResult {
        const path = try std.fmt.allocPrint(allocator, "/repo/{s}", .{request.path});
        return .{ .path = path, .owns_path = true };
    }

    /// Reads read data from the provided context without taking ownership of inputs.
    fn read(ptr: *anyopaque, allocator: std.mem.Allocator, request: test_ports.WorkspaceReadRequest) test_ports.PortError!test_ports.WorkspaceReadResult {
        const self: *RecordingWorkspaceStore = @ptrCast(@alignCast(ptr));
        for (self.files.items) |file| {
            if (std.mem.eql(u8, file.path, request.path)) {
                const bytes = try allocator.dupe(u8, file.bytes);
                return .{ .bytes = bytes, .owns_bytes = true };
            }
        }
        return error.FileNotFound;
    }

    /// Writes write fields to the provided JSON stream and propagates writer failures.
    fn write(ptr: *anyopaque, request: test_ports.WorkspaceWriteRequest) test_ports.PortError!test_ports.WorkspaceWriteResult {
        const self: *RecordingWorkspaceStore = @ptrCast(@alignCast(ptr));
        try self.write_records.append(self.allocator, .{
            .path = try self.allocator.dupe(u8, request.path),
            .bytes = try self.allocator.dupe(u8, request.bytes),
        });
        return .{ .bytes_written = request.bytes.len, .replaced_existing = true };
    }

    /// Records a directory the use case asked to exist.
    fn ensureDir(ptr: *anyopaque, request: test_ports.WorkspaceEnsureDirRequest) test_ports.PortError!test_ports.WorkspaceEnsureDirResult {
        const self: *RecordingWorkspaceStore = @ptrCast(@alignCast(ptr));
        try self.ensure_dir_records.append(self.allocator, try self.allocator.dupe(u8, request.path));
        return .{};
    }

    /// Scans fixture workspace entries and returns matching paths.
    fn scanDirectory(ptr: *anyopaque, allocator: std.mem.Allocator, request: test_ports.WorkspaceDirectoryScanRequest) test_ports.PortError!test_ports.WorkspaceDirectoryScanResult {
        _ = request;
        const self: *RecordingWorkspaceStore = @ptrCast(@alignCast(ptr));
        const entries = try allocator.alloc(test_ports.WorkspaceDirectoryEntry, self.scan_entries.items.len);
        for (self.scan_entries.items, 0..) |entry, index| entries[index] = .{ .path = try allocator.dupe(u8, entry) };
        return .{ .entries = entries, .owns_memory = true };
    }
};

const RecordingArtifactStore = struct {
    allocator: std.mem.Allocator,
    records: std.ArrayList(Record) = .empty,

    const Record = struct {
        path: []u8,
        kind: []u8,
        bytes_len: usize,
    };

    /// Initializes the fixture with caller-provided state.
    fn init(allocator: std.mem.Allocator) RecordingArtifactStore {
        return .{ .allocator = allocator };
    }

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    fn deinit(self: *RecordingArtifactStore) void {
        for (self.records.items) |record| {
            self.allocator.free(record.path);
            self.allocator.free(record.kind);
        }
        self.records.deinit(self.allocator);
        self.* = undefined;
    }

    /// Returns the fixture port table used by this test context.
    fn port(self: *RecordingArtifactStore) test_ports.ArtifactStore {
        return .{
            .ptr = self,
            .vtable = &.{
                .put = put,
                .read = read,
                .record_workspace = recordWorkspace,
            },
        };
    }

    /// Stores workspace fixture bytes for the requested path.
    fn put(_: *anyopaque, _: std.mem.Allocator, _: test_ports.ArtifactWriteRequest) test_ports.PortError!test_ports.ArtifactRef {
        return error.UnexpectedCall;
    }

    /// Reads read data from the provided context without taking ownership of inputs.
    fn read(_: *anyopaque, _: std.mem.Allocator, _: test_ports.ArtifactReadRequest) test_ports.PortError!test_ports.ArtifactReadResult {
        return error.UnexpectedCall;
    }

    /// Implements record workspace workflow logic using caller-owned inputs.
    fn recordWorkspace(ptr: *anyopaque, allocator: std.mem.Allocator, request: test_ports.WorkspaceArtifactRecordRequest) test_ports.PortError!test_ports.WorkspaceArtifactRef {
        const self: *RecordingArtifactStore = @ptrCast(@alignCast(ptr));
        try self.records.append(self.allocator, .{
            .path = try self.allocator.dupe(u8, request.path),
            .kind = try self.allocator.dupe(u8, request.artifact_kind),
            .bytes_len = if (request.bytes) |bytes| bytes.len else 0,
        });
        return .{
            .path = try allocator.dupe(u8, request.path),
            .abs_path = try std.fmt.allocPrint(allocator, "/repo/{s}", .{request.path}),
            .bytes = if (request.bytes) |bytes| bytes.len else 0,
            .sha256 = try allocator.dupe(u8, "sha256:fake"),
            .indexed_at_unix_ms = request.indexed_at_unix_ms,
            .owns_memory = true,
        };
    }
};
