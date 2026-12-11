//! Internals of the diagnostic evidence workflows: the evidence and binary
//! input types, apply-gated backend command execution and previews, memory,
//! callgrind, corpus, binary, section, and symbol summaries, cross-target,
//! embedded, and board plans, evidence artifacts with their identities, and
//! the small parsing and JSON helpers those use. Extracted from workflows.zig
//! so the use-case module stays focused on the tool entrypoints. Leaf layer:
//! it never calls the entrypoints.
const std = @import("std");
const shell_words = @import("../../../../domain/shell_words.zig");
const result_limits = @import("../../../../domain/result_limits.zig");
const artifact_paths = @import("../../../../domain/artifact_paths.zig");

const app_context = @import("../../../context.zig");
const support = @import("../../usecase_support.zig");
const zig_analysis = @import("../../../../domain/zig/analysis.zig");
const diagnostic_crash = @import("../../../../domain/diagnostics/crash.zig");
const diagnostic_stack = @import("../../../../domain/diagnostics/stacktrace.zig");

/// Aliases the app context wrapper used by this workflow module.
const App = support.UsecaseApp(app_context.DiagnosticsContext);
/// Aliases the structured result type returned by workflow entrypoints.
const Result = support.Result;
const artifacts = support.artifacts;
const argBool = support.argBool;
const argInt = support.argInt;
const argString = support.argString;
const argvValue = support.argvValue;
const backendArg = support.backendArg;
const backendArgRejectedResult = support.backendArgRejectedResult;
const backendErrorResult = support.backendErrorResult;
const backendUnavailableResult = support.backendUnavailableResult;
const checkBackend = support.checkBackend;
/// Aliases the shared command-error serializer for structured payloads.
const commandErrorValue = support.commandErrorValue;
/// Aliases the shared command-result serializer for structured payloads.
const commandResultValue = support.commandResultValue;
const lineNumberLocal = support.lineNumberLocal;
const missingArgumentResult = support.missingArgumentResult;
const recordWrittenArtifact = support.recordWrittenArtifact;
const runCommand = support.runCommand;
const runUserCommand = support.runUserCommand;
const serializeAlloc = support.serializeAlloc;
const structured = support.structured;
const toolErrorFromError = support.toolErrorFromError;
const toolTimeout = support.toolTimeout;
const unixMs = support.unixMs;
const workspacePathErrorResult = support.workspacePathErrorResult;

/// Schema version written into this module's structured payloads.
const schema_version = 1;
pub const max_evidence_bytes = 16 * 1024 * 1024;
const max_binary_bytes = 64 * 1024 * 1024;

/// Carries evidence input data across use case and port boundaries.
const EvidenceInput = struct {
    bytes: []const u8,
    source_kind: []const u8,
    path: ?[]const u8 = null,
    owned: ?[]u8 = null,
    owned_allocator: ?std.mem.Allocator = null,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: EvidenceInput, allocator: std.mem.Allocator) void {
        if (self.owned) |owned| (self.owned_allocator orelse allocator).free(owned);
    }
};

/// Carries binary info data across use case and port boundaries.
const BinaryInfo = struct {
    path: []const u8,
    abs_path: []const u8,
    bytes_len: usize,
    sha256: []const u8,
    format: []const u8,
    stripped_hint: []const u8,
};

/// Carries backend command spec data across use case and port boundaries.
const BackendCommandSpec = struct {
    tool_name: []const u8,
    backend_name: []const u8,
    operation: []const u8,
    configured_path: []const u8,
    probe_argv: []const []const u8,
    argv: []const []const u8,
    /// Workspace path of the evidence JSON zigars writes after the run.
    output: []const u8,
    /// Workspace path the backend itself writes (a profile file or a results
    /// directory), when it writes one. zigars never writes here, so `output`
    /// must be a different path; see evidencePathBeside.
    backend_output: ?[]const u8 = null,
    /// Resolved absolute form of `backend_output`. Its parent directory is
    /// created before the backend runs, because backends such as heaptrack
    /// and callgrind do not create it and would lose the capture.
    backend_output_abs: ?[]const u8 = null,
    artifact_kind: []const u8,
    basis: []const u8,
    notes: []const u8,
    target: []const u8 = "",
};

/// Suffix of the evidence JSON zigars writes beside a backend's own output.
pub const evidence_suffix = ".evidence.json";

/// Returns the evidence path for a run whose backend writes `backend_output`
/// itself: the same path with `.evidence.json` appended, so the evidence never
/// replaces the backend's profile and never lands inside its results
/// directory. Allocator-owned.
pub fn evidencePathBeside(allocator: std.mem.Allocator, backend_output: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ std.mem.trimEnd(u8, backend_output, "/\\"), evidence_suffix });
}

/// Resolves an output path and applies the artifact output policy without
/// writing anything, so a run-mode tool can refuse a bad path (outside the
/// workspace, or protected source) before it runs a command or lets a backend
/// write there. The caller frees the returned absolute path with
/// `a.workspace.allocator`.
pub fn resolveArtifactOutput(a: *App, path: []const u8) ![]u8 {
    const resolved = try a.workspace.resolveOutput(path);
    errdefer a.workspace.allocator.free(resolved);
    if (artifact_paths.checkResolvedOutput(a.workspace.root, resolved, "", true) == .protected_source) return error.ProtectedSourcePath;
    return resolved;
}

/// Checks that `path` may receive an evidence file; see resolveArtifactOutput.
pub fn checkEvidenceOutput(a: *App, path: []const u8) !void {
    a.workspace.allocator.free(try resolveArtifactOutput(a, path));
}

/// What a backend writes at its own output path.
pub const BackendOutputKind = enum { file, directory };

/// Most files of an existing results directory listed when looking for source.
pub const max_results_dir_scan: usize = 10_000;

/// Checks, before the preview or any probe or run, the path a backend writes
/// itself (heaptrack's capture, callgrind's profile, afl-fuzz's results
/// directory) beyond the artifact policy resolveArtifactOutput applied:
/// - the workspace root is never one (error.WorkspaceRootOutput): it holds
///   the project, and the evidence file beside it would leave the workspace;
/// - a results directory outside the artifact roots that already holds
///   protected source is refused (error.ProtectedSourcePath): the backend
///   takes the directory over as its own. At most `max_results_dir_scan`
///   files are listed; a directory that does not exist yet is fine;
/// - a single-file output that is already a directory is refused
///   (error.OutputIsDirectory): the backend could not write its file there,
///   and would only say so after the whole run.
/// `abs` is the resolved form of `path`.
pub fn checkBackendOutput(a: *App, scratch: std.mem.Allocator, path: []const u8, abs: []const u8, kind: BackendOutputKind) !void {
    const rel = artifact_paths.workspaceRelative(a.workspace.root, abs) orelse return error.WorkspaceRootOutput;
    const platform: artifact_paths.Platform = if (a.context.platform.is_windows) .windows else .posix;
    if (kind == .file) {
        const found = a.context.workspace_store.exists(scratch, .{
            .path = path,
            .for_output = true,
            .provenance = "arch111-workflow-exists",
        }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            // Unknown: the backend reports its own write failure.
            else => return,
        };
        if (found.exists and found.kind == .directory) return error.OutputIsDirectory;
        return;
    }
    if (artifact_paths.isUnderArtifactRoot(rel, platform)) return;
    const listing = a.workspace.scanDirectory(scratch, path, max_results_dir_scan) catch |err| switch (err) {
        error.OutOfMemory => return err,
        // Missing, not a directory, or unreadable: nothing in it to protect
        // that zigars can see; the backend reports its own failure.
        else => return,
    };
    defer listing.deinit(scratch);
    for (listing.entries) |entry| {
        const entry_rel = try std.fmt.allocPrint(scratch, "{s}/{s}", .{ rel, entry.path });
        if (artifact_paths.isProtectedSource(entry_rel, platform)) return error.ProtectedSourcePath;
    }
}

/// Error result for a backend output refused by checkBackendOutput or by the
/// artifact policy.
pub fn backendOutputErrorResult(a: *App, allocator: std.mem.Allocator, tool_name: []const u8, path: []const u8, err: anyerror) !Result {
    if (err == error.WorkspaceRootOutput) return support.invalidArgumentResult(allocator, tool_name, "output", "a file or directory path below the workspace root", path, "The workspace root cannot be a backend's output; name a path inside it, such as one under .zigars-cache/, then retry.");
    if (err == error.OutputIsDirectory) return support.invalidArgumentResult(allocator, tool_name, "output", "a file path; this backend writes one file at output", path, "output names an existing directory; name a file, for example one inside that directory, then retry.");
    return workspacePathErrorResult(a, allocator, tool_name, path, err);
}

/// Reads what is at the evidence path before a run replaces it. A missing
/// file is a normal preimage; error.Unavailable means the path exists but is
/// not a readable file (for example a directory), so the evidence write would
/// fail after the run and the run is refused instead.
fn evidencePreimage(a: *App, allocator: std.mem.Allocator, path: []const u8) !std.json.Value {
    return preimageIdentityForPath(a, allocator, path) catch |err| switch (err) {
        error.OutOfMemory, error.Unavailable => return err,
        else => .null,
    };
}

/// True for the refusals the workspace sandbox raises for a path it will not
/// read or write.
fn isSandboxRefusal(err: anyerror) bool {
    return switch (err) {
        error.PathOutsideWorkspace, error.PathTooLong, error.EmptyPath, error.UnsafeWindowsPath, error.ProtectedSourcePath => true,
        else => false,
    };
}

/// Error result for a workspace input (evidence file, binary, core, corpus)
/// that could not be read. A sandbox refusal keeps its workspace-path shape;
/// anything else is reported as the filesystem failure it is under `code`, so
/// a missing file is not called a path outside the workspace.
pub fn readErrorResult(a: *App, allocator: std.mem.Allocator, tool_name: []const u8, path: []const u8, code: []const u8, err: anyerror) !Result {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (isSandboxRefusal(err)) return workspacePathErrorResult(a, allocator, tool_name, path, err);
    return toolErrorFromError(allocator, .{
        .tool = tool_name,
        .operation = "read_input",
        .phase = "workspace_read",
        .code = code,
        .category = "filesystem",
        .resolution = "Pass a readable workspace-relative path (evidence files go in `path`), or the evidence itself inline in `text` or `content` where the tool accepts it, then retry.",
        .details = &.{.{ .key = "path", .value = .{ .string = path } }},
    }, err);
}

/// Error result for an evidence file that cannot be written, or was not: a
/// sandbox refusal keeps its workspace-path shape, anything else is reported
/// as the filesystem failure it is.
pub fn artifactWriteErrorResult(a: *App, allocator: std.mem.Allocator, tool_name: []const u8, path: []const u8, err: anyerror) !Result {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (isSandboxRefusal(err)) return workspacePathErrorResult(a, allocator, tool_name, path, err);
    return toolErrorFromError(allocator, .{
        .tool = tool_name,
        .operation = "write_artifact",
        .phase = "workspace_write",
        .code = "artifact_write_failed",
        .category = "filesystem",
        .resolution = "Choose an output path that is a writable file location inside the workspace, then retry.",
        .details = &.{.{ .key = "path", .value = .{ .string = path } }},
    }, err);
}

/// Implements lldb capture workflow logic using caller-owned inputs.
pub fn lldbCapture(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value, tool_name: []const u8, binary: []const u8, core: ?[]const u8, command_expr: []const u8, basis: []const u8) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const lldb_path = backendArg(a, args, "lldb_path", "lldb") orelse return backendArgRejectedResult(a, allocator, tool_name, args, "lldb_path", "lldb");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const binary_abs = a.workspace.resolve(binary) catch |err| return workspacePathErrorResult(a, allocator, tool_name, binary, err);
    defer a.workspace.allocator.free(binary_abs);
    var argv_list = std.ArrayList([]const u8).empty;
    try argv_list.appendSlice(scratch, &.{ lldb_path, "--batch", "-o", command_expr });
    if (core) |core_path| {
        const core_abs = a.workspace.resolve(core_path) catch |err| return workspacePathErrorResult(a, allocator, tool_name, core_path, err);
        defer a.workspace.allocator.free(core_abs);
        try argv_list.appendSlice(scratch, &.{ "-c", try scratch.dupe(u8, core_abs) });
    }
    try argv_list.append(scratch, try scratch.dupe(u8, binary_abs));
    const argv = argv_list.items;
    if (!argBool(args, "apply", false)) return previewResult(a, allocator, scratch, tool_name, "lldb", lldb_path, argv, basis, argString(args, "target"), null, null);
    const probe = checkBackend(a, scratch, "lldb", &.{ lldb_path, "--version" }, @min(toolTimeout(a, args), 5000));
    if (!probe.ok) return backendUnavailableResult(allocator, "lldb", "debug_capture", lldb_path, probe.status, "Install LLDB separately and put it on PATH, or restart zigars with --backend-path lldb=<path>; zigars never installs debugger tools.");
    const result = runUserCommand(allocator, a, argv, toolTimeout(a, args)) catch |err| return backendErrorResult(allocator, "lldb", "debug_capture", err, "Run the shown LLDB argv directly to inspect debugger-specific failures.");
    defer result.deinit(allocator);
    var obj = try baseValue(scratch, a, tool_name, "LLDB debugger capture", "medium", &.{
        "Debugger output is runtime evidence and must be fused with source, build mode, and repro data before root-cause claims.",
    });
    try obj.put(scratch, "backend_status", try backendStatusValue(scratch, "lldb", true, "ok", "LLDB command completed.", lldb_path));
    try obj.put(scratch, "command_argv", try argvValue(scratch, argv));
    try obj.put(scratch, "command_result", try commandResultValue(scratch, "lldb debug capture", argv, a.workspace.root, toolTimeout(a, args), result));
    var frames = try diagnostic_stack.parseFrames(scratch, result.stdout, @intCast(result_limits.clampLimit(argInt(args, "limit", 40))));
    defer frames.deinit(scratch);
    try obj.put(scratch, "frames", try frameArrayValue(scratch, frames.frames));
    try obj.put(scratch, "frame_count", .{ .integer = @intCast(frames.count) });
    try obj.put(scratch, "applied", .{ .bool = true });
    try obj.put(scratch, "requires_apply", .{ .bool = false });
    return structured(allocator, .{ .object = obj });
}

/// Runs an external diagnostic backend under the apply gate: without apply=true
/// it returns a preview (no execution); with it, it probes the backend, runs the
/// command, serializes findings, and writes the evidence artifact to
/// `spec.output`. The evidence path is checked, and its preimage read, before
/// the backend is probed or run, so a path that cannot take the evidence is
/// refused with nothing executed; the backend's own `spec.backend_output` is
/// never written by zigars. Callers must
/// have already rejected unsupported platforms. The probe timeout is clamped so
/// a missing backend fails fast.
pub fn applyGatedBackendCommand(a: *App, result_allocator: std.mem.Allocator, scratch: std.mem.Allocator, args: ?std.json.Value, spec: BackendCommandSpec) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    checkEvidenceOutput(a, spec.output) catch |err| return artifactWriteErrorResult(a, result_allocator, spec.tool_name, spec.output, err);
    if (!argBool(args, "apply", false)) return previewResult(a, result_allocator, scratch, spec.tool_name, spec.backend_name, spec.configured_path, spec.argv, spec.basis, if (spec.target.len > 0) spec.target else argString(args, "target"), spec.backend_output orelse spec.output, spec.output);
    const preimage = evidencePreimage(a, scratch, spec.output) catch |err| return artifactWriteErrorResult(a, result_allocator, spec.tool_name, spec.output, err);
    const probe = checkBackend(a, scratch, spec.backend_name, spec.probe_argv, @min(toolTimeout(a, args), 5000));
    if (!probe.ok) return backendUnavailableResult(result_allocator, spec.backend_name, spec.operation, spec.configured_path, probe.status, "Install the optional backend outside zigars and put it on PATH, or restart zigars with --backend-path <name>=<path>; zigars never installs external tools.");
    if (spec.backend_output_abs) |backend_abs| {
        a.workspace.ensureParentForAbsoluteOutput(backend_abs) catch |err| return artifactWriteErrorResult(a, result_allocator, spec.tool_name, spec.backend_output orelse spec.output, err);
    }
    const run = runUserCommand(result_allocator, a, spec.argv, toolTimeout(a, args)) catch |err| return backendErrorResult(result_allocator, spec.backend_name, spec.operation, err, "Run the shown backend argv directly to inspect backend-specific failures.");
    defer run.deinit(result_allocator);
    var obj = try baseValue(scratch, a, spec.tool_name, spec.basis, "medium", &.{
        "Runtime diagnostic evidence is backend-bound and does not prove correctness.",
    });
    try obj.put(scratch, "backend_status", try backendStatusValue(scratch, spec.backend_name, true, "ok", "Backend command completed.", spec.configured_path));
    try obj.put(scratch, "command_argv", try argvValue(scratch, spec.argv));
    try obj.put(scratch, "command_result", try commandResultValue(scratch, spec.basis, spec.argv, a.workspace.root, toolTimeout(a, args), run));
    try obj.put(scratch, "findings", try memoryFindingsValue(scratch, run.stderr));
    writeEvidenceArtifact(a, scratch, spec.output, .{ .object = obj }, spec.tool_name, spec.artifact_kind, spec.argv, spec.backend_name, spec.target, spec.notes) catch |err| return artifactWriteErrorResult(a, result_allocator, spec.tool_name, spec.output, err);
    const bytes = try serializeAlloc(scratch, .{ .object = obj });
    // `output` stays the path the caller chose; `evidence_output` is the JSON
    // zigars wrote, which is the same path unless the backend owns `output`.
    try obj.put(scratch, "output", .{ .string = spec.backend_output orelse spec.output });
    try obj.put(scratch, "evidence_output", .{ .string = spec.output });
    try obj.put(scratch, "artifact_identity", artifactIdentityValue(scratch, a, spec.output, bytes) catch .null);
    try obj.put(scratch, "preimage_identity", preimage);
    try obj.put(scratch, "applied", .{ .bool = true });
    try obj.put(scratch, "requires_apply", .{ .bool = false });
    return structured(result_allocator, .{ .object = obj });
}

/// Runs a user-supplied project command (already split into argv, no shell)
/// under the apply gate: preview without apply=true, otherwise execute, capture
/// the result, and write the evidence artifact. The evidence path is checked
/// before the preview or the run. Used for runners like libFuzzer where the
/// command is the project's own, not a fixed backend.
pub fn applyGatedUserCommand(a: *App, result_allocator: std.mem.Allocator, scratch: std.mem.Allocator, args: ?std.json.Value, tool_name: []const u8, argv: []const []const u8, output: []const u8, artifact_kind: []const u8, notes: []const u8) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    checkEvidenceOutput(a, output) catch |err| return artifactWriteErrorResult(a, result_allocator, tool_name, output, err);
    if (!argBool(args, "apply", false)) return previewResult(a, result_allocator, scratch, tool_name, "project_command", "", argv, "Project command preview", argString(args, "target"), output, output);
    const preimage = evidencePreimage(a, scratch, output) catch |err| return artifactWriteErrorResult(a, result_allocator, tool_name, output, err);
    const run = runUserCommand(result_allocator, a, argv, toolTimeout(a, args)) catch |err| {
        const value = commandErrorValue(scratch, "project diagnostic command", argv, a.workspace.root, toolTimeout(a, args), err) catch return error.OutOfMemory;
        return structured(result_allocator, value);
    };
    defer run.deinit(result_allocator);
    var obj = try baseValue(scratch, a, tool_name, "Executed project diagnostic command", "medium", &.{
        "Project command output is runtime evidence and may be nondeterministic.",
    });
    try obj.put(scratch, "command_argv", try argvValue(scratch, argv));
    try obj.put(scratch, "command_result", try commandResultValue(scratch, "project diagnostic command", argv, a.workspace.root, toolTimeout(a, args), run));
    writeEvidenceArtifact(a, scratch, output, .{ .object = obj }, tool_name, artifact_kind, argv, "project_command", argString(args, "target") orelse "", notes) catch |err| return artifactWriteErrorResult(a, result_allocator, tool_name, output, err);
    const bytes = try serializeAlloc(scratch, .{ .object = obj });
    try obj.put(scratch, "output", .{ .string = output });
    try obj.put(scratch, "evidence_output", .{ .string = output });
    try obj.put(scratch, "artifact_identity", artifactIdentityValue(scratch, a, output, bytes) catch .null);
    try obj.put(scratch, "preimage_identity", preimage);
    try obj.put(scratch, "applied", .{ .bool = true });
    try obj.put(scratch, "requires_apply", .{ .bool = false });
    return structured(result_allocator, .{ .object = obj });
}

/// Carries binary backend spec data across use case and port boundaries.
const BinaryBackendSpec = struct {
    tool_name: []const u8,
    backend_name: []const u8,
    path_arg: []const u8,
    default_path: []const u8,
    operation: []const u8,
    extra_args: []const []const u8,
    basis: []const u8,
};

/// Implements binary backend tool workflow logic using caller-owned inputs.
pub fn binaryBackendTool(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value, spec: BinaryBackendSpec) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const path = argString(args, "path") orelse return missingArgumentResult(allocator, spec.tool_name, "path", "workspace binary path");
    const backend_path = backendArg(a, args, spec.path_arg, spec.default_path) orelse return backendArgRejectedResult(a, allocator, spec.tool_name, args, spec.path_arg, spec.default_path);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const binary_abs = a.workspace.resolve(path) catch |err| return readErrorResult(a, allocator, spec.tool_name, path, "input_read_failed", err);
    defer a.workspace.allocator.free(binary_abs);
    var prefix = std.ArrayList([]const u8).empty;
    try prefix.append(scratch, backend_path);
    try prefix.appendSlice(scratch, spec.extra_args);
    try prefix.append(scratch, try scratch.dupe(u8, binary_abs));
    const argv = prefix.items;
    return binaryApplyGatedCommand(a, allocator, scratch, args, spec.tool_name, spec.backend_name, spec.operation, backend_path, argv, path, spec.basis);
}

/// Implements binary apply gated command workflow logic using caller-owned inputs.
pub fn binaryApplyGatedCommand(a: *App, result_allocator: std.mem.Allocator, scratch: std.mem.Allocator, args: ?std.json.Value, tool_name: []const u8, backend_name: []const u8, operation: []const u8, configured_path: []const u8, argv: []const []const u8, path: []const u8, basis: []const u8) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (!argBool(args, "apply", false)) return previewResult(a, result_allocator, scratch, tool_name, backend_name, configured_path, argv, basis, argString(args, "target"), null, null);
    // An unreadable binary is reported before the backend is probed or run.
    const info = binaryInfo(a, scratch, path) catch |err| return readErrorResult(a, result_allocator, tool_name, path, "input_read_failed", err);
    const probe = checkBackend(a, scratch, backend_name, &.{ configured_path, "--version" }, @min(toolTimeout(a, args), 5000));
    if (!probe.ok) return backendUnavailableResult(result_allocator, backend_name, operation, configured_path, probe.status, "Install the LLVM binary tools separately and put them on PATH, or restart zigars with --backend-path <name>=<path>; zigars never installs them.");
    const run = runCommand(result_allocator, a, argv, toolTimeout(a, args)) catch |err| return backendErrorResult(result_allocator, backend_name, operation, err, "Run the shown backend argv directly to inspect binary-tool-specific failures.");
    defer run.deinit(result_allocator);
    var obj = try baseValue(scratch, a, tool_name, basis, "medium", &.{
        "Binary tool summaries reflect backend text output and may need platform-specific review.",
    });
    try obj.put(scratch, "backend_status", try backendStatusValue(scratch, backend_name, true, "ok", "Backend command completed.", configured_path));
    try obj.put(scratch, "command_argv", try argvValue(scratch, argv));
    try obj.put(scratch, "command_result", try commandResultValue(scratch, basis, argv, a.workspace.root, toolTimeout(a, args), run));
    try putBinaryInfo(scratch, &obj, info);
    try obj.put(scratch, "sections", try sectionSummaryValue(scratch, run.stdout));
    try obj.put(scratch, "symbols", try symbolSummaryValue(scratch, run.stdout));
    try obj.put(scratch, "debug_info_status", .{ .string = if (std.mem.indexOf(u8, run.stdout, ".debug") != null or std.mem.indexOf(u8, run.stderr, ".debug") != null) "debug_info_seen" else "not_detected" });
    try obj.put(scratch, "applied", .{ .bool = true });
    try obj.put(scratch, "requires_apply", .{ .bool = false });
    return structured(result_allocator, .{ .object = obj });
}

/// Builds the preview a run-mode tool returns without apply=true. `output` is
/// the path the caller chose; `evidence_output` is where apply=true would
/// write the evidence JSON (defaults to `output`), and the reported preimage
/// is that file's, since it is the one zigars replaces.
pub fn previewResult(a: *App, result_allocator: std.mem.Allocator, scratch: std.mem.Allocator, tool_name: []const u8, backend: []const u8, configured_path: []const u8, argv: []const []const u8, basis: []const u8, target: ?[]const u8, output: ?[]const u8, evidence_output: ?[]const u8) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = try baseValue(scratch, a, tool_name, basis, "medium", &.{
        "The backend or project command is not executed until apply=true.",
    });
    try obj.put(scratch, "backend_status", try backendStatusValue(scratch, backend, false, "not_probed", "Preview only; no backend command was executed.", configured_path));
    try obj.put(scratch, "command_argv", try argvValue(scratch, argv));
    try obj.put(scratch, "target", stringOrNull(target));
    try obj.put(scratch, "applied", .{ .bool = false });
    try obj.put(scratch, "requires_apply", .{ .bool = true });
    try obj.put(scratch, "skipped_validation", try stringArrayValue(scratch, &.{"backend execution skipped by preview"}));
    if (output) |path| {
        const evidence_path = evidence_output orelse path;
        try obj.put(scratch, "output", .{ .string = path });
        try obj.put(scratch, "evidence_output", .{ .string = evidence_path });
        try obj.put(scratch, "preimage_identity", preimageIdentityForPath(a, scratch, evidence_path) catch .null);
    }
    return structured(result_allocator, .{ .object = obj });
}

/// Implements memory summary workflow logic using caller-owned inputs.
pub fn memorySummary(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value, tool_name: []const u8, input: EvidenceInput, backend: []const u8) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    _ = args;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var obj = try baseValue(scratch, a, tool_name, "Memory analysis evidence summary", "medium", &.{
        "Memory evidence is backend-specific and should be validated with a fresh run on the target platform.",
    });
    try obj.put(scratch, "source_kind", .{ .string = input.source_kind });
    try obj.put(scratch, "memory_backend", .{ .string = backend });
    try obj.put(scratch, "findings", try memoryFindingsValue(scratch, input.bytes));
    try obj.put(scratch, "memory_finding_identity", try identityFromText(scratch, input.bytes, backend));
    return structured(allocator, .{ .object = obj });
}

/// Implements callgrind summary workflow logic using caller-owned inputs.
pub fn callgrindSummary(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value, input: EvidenceInput) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    _ = args;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var obj = try baseValue(scratch, a, "zig_callgrind_report", "Callgrind report summary", "medium", &.{
        "Callgrind costs are workload-specific and need symbolized source review for attribution.",
    });
    try obj.put(scratch, "source_kind", .{ .string = input.source_kind });
    try obj.put(scratch, "events", try callgrindEventsValue(scratch, input.bytes));
    try obj.put(scratch, "hotspots", try callgrindHotspotsValue(scratch, input.bytes, 20));
    return structured(allocator, .{ .object = obj });
}

/// Implements cross plan workflow logic using caller-owned inputs.
pub fn crossPlan(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value, tool_name: []const u8, basis: []const u8) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var obj = try baseValue(scratch, a, tool_name, basis, "medium", &.{
        "Emulated target results are runtime smoke evidence, not a substitute for hardware or target CI when those are required.",
    });
    const targets_text = argString(args, "targets") orelse argString(args, "target") orelse "native";
    var targets = std.json.Array.init(scratch);
    var it = std.mem.tokenizeAny(u8, targets_text, ", \t\r\n");
    while (it.next()) |target| try targets.append(try targetPlanValue(scratch, target, argString(args, "command")));
    try obj.put(scratch, "targets", .{ .array = targets });
    try obj.put(scratch, "command", stringOrNull(argString(args, "command")));
    try obj.put(scratch, "recommended_tools", try stringArrayValue(scratch, &.{ "zig_target_matrix_plan", "zig_qemu_test", "zig_cross_smoke" }));
    return structured(allocator, .{ .object = obj });
}

/// Resolves evidence bytes from the request: an explicit `content_field` is
/// always inline (borrowed); the `primary` field is treated as inline when it
/// looks like evidence text, otherwise as a workspace path read through the
/// sandboxed reader (the returned bytes are then owned). All file reads are
/// bounded by max_evidence_bytes. Returns error.MissingArgument when `required`
/// and nothing was supplied. `allocator`/`tool_name` are unused here; the caller
/// frees owned bytes via EvidenceInput.deinit.
pub fn readEvidenceInput(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value, tool_name: []const u8, primary: []const u8, path_field: ?[]const u8, content_field: ?[]const u8, required: bool) !EvidenceInput {
    // Keep this logic centralized so callers observe one consistent behavior path.
    _ = allocator;
    _ = tool_name;
    if (content_field) |field| if (argString(args, field)) |content| return .{ .bytes = content, .source_kind = field };
    // `primary` (`text`) is inline evidence only, as its schema says: a
    // single line such as "Segmentation fault at address 0x0" is analyzed,
    // never opened as a file. Evidence files are named in `path_field`.
    if (argString(args, primary)) |value| return .{ .bytes = value, .source_kind = primary };
    if (path_field) |field| if (argString(args, field)) |path| {
        const bytes = try a.workspace.readFileAlloc(a.io, path, max_evidence_bytes);
        return .{ .bytes = bytes, .source_kind = "workspace_file", .path = path, .owned = bytes, .owned_allocator = a.workspace.allocator };
    };
    if (!required) return .{ .bytes = "", .source_kind = "missing" };
    return error.MissingArgument;
}

/// Maps an evidence-read failure to the caller-visible result: a missing
/// argument, a sandbox refusal for the path, or an `evidence_read_failed`
/// filesystem error when `path` is not a readable file.
pub fn evidenceInputError(a: *App, allocator: std.mem.Allocator, tool_name: []const u8, args: ?std.json.Value, field: []const u8, err: anyerror) !Result {
    if (err == error.MissingArgument) return missingArgumentResult(allocator, tool_name, field, "inline evidence content or workspace evidence path");
    const path = argString(args, "path") orelse argString(args, field) orelse field;
    return readErrorResult(a, allocator, tool_name, path, "evidence_read_failed", err);
}

/// Serializes frame array fields into an allocator-owned JSON value; allocation failures propagate.
pub fn frameArrayValue(allocator: std.mem.Allocator, frames: []const diagnostic_stack.Frame) !std.json.Value {
    var array = std.json.Array.init(allocator);
    for (frames) |frame| try array.append(try frameValue(allocator, frame));
    return .{ .array = array };
}

/// Serializes frame fields into an allocator-owned JSON value; allocation failures propagate.
fn frameValue(allocator: std.mem.Allocator, frame: diagnostic_stack.Frame) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "index", .{ .integer = @intCast(frame.index) });
    try obj.put(allocator, "raw", .{ .string = try allocator.dupe(u8, frame.raw) });
    try obj.put(allocator, "symbol", .{ .string = try allocator.dupe(u8, frame.symbol) });
    try obj.put(allocator, "location", .{ .string = try allocator.dupe(u8, frame.location) });
    return .{ .object = obj };
}

/// Serializes top frame fields into an allocator-owned JSON value; allocation failures propagate.
pub fn topFrameValue(allocator: std.mem.Allocator, frames: diagnostic_stack.ParsedFrames) !std.json.Value {
    const top = frames.top() orelse return .null;
    return frameValue(allocator, top);
}

/// Serializes memory findings fields into an allocator-owned JSON value; allocation failures propagate.
fn memoryFindingsValue(allocator: std.mem.Allocator, text: []const u8) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "failure_kind", .{ .string = diagnostic_crash.classifyFailure(text).name() });
    try obj.put(allocator, "definitely_lost_bytes", .{ .integer = parseMetricBefore(text, "bytes in", "definitely lost") orelse 0 });
    try obj.put(allocator, "error_count", .{ .integer = parseMetricBefore(text, "errors from", "ERROR SUMMARY") orelse 0 });
    try obj.put(allocator, "allocation_count", .{ .integer = parseMetricBefore(text, "allocations", "alloc") orelse 0 });
    try obj.put(allocator, "hotspot_count", .{ .integer = @intCast(countNeedle(text, "alloc")) });
    return .{ .object = obj };
}

/// Finds the first integer on the line that contains both `line_context` and
/// `number_context` (the number_context requirement is dropped for the
/// "ERROR SUMMARY" line, whose count precedes "errors from"). Returns null when
/// no such line exists. Tolerant text scan over valgrind/heaptrack output.
fn parseMetricBefore(text: []const u8, number_context: []const u8, line_context: []const u8) ?i64 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, line_context) == null) continue;
        if (std.mem.indexOf(u8, line, number_context) == null and !std.mem.eql(u8, line_context, "ERROR SUMMARY")) continue;
        return firstInteger(stripValgrindPrefix(line));
    }
    return null;
}

/// Strips a leading valgrind `==pid==` process-id prefix so the numeric scan
/// does not pick up the pid. Lines without the prefix are returned unchanged.
pub fn stripValgrindPrefix(line: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, line, " \t");
    if (!std.mem.startsWith(u8, trimmed, "==")) return line;
    const end = std.mem.indexOfPos(u8, trimmed, 2, "==") orelse return line;
    return trimmed[end + 2 ..];
}

/// Parses the first run of digits on the line as an i64, ignoring embedded
/// thousands separators (commas). Returns null when no digits are present or the
/// number overflows.
pub fn firstInteger(line: []const u8) ?i64 {
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (std.ascii.isDigit(line[i])) {
            const start = i;
            while (i < line.len and (std.ascii.isDigit(line[i]) or line[i] == ',')) i += 1;
            var digits: [64]u8 = undefined;
            var len: usize = 0;
            for (line[start..i]) |ch| if (ch != ',' and len < digits.len) {
                digits[len] = ch;
                len += 1;
            };
            return std.fmt.parseInt(i64, digits[0..len], 10) catch null;
        }
    }
    return null;
}

/// Serializes callgrind events fields into an allocator-owned JSON value; allocation failures propagate.
pub fn callgrindEventsValue(allocator: std.mem.Allocator, text: []const u8) !std.json.Value {
    var events = std.json.Array.init(allocator);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "events:")) {
            var tokens = std.mem.tokenizeAny(u8, line["events:".len..], " \t");
            while (tokens.next()) |event| try events.append(.{ .string = try allocator.dupe(u8, event) });
            break;
        }
    }
    return .{ .array = events };
}

/// Serializes callgrind hotspots fields into an allocator-owned JSON value; allocation failures propagate.
fn callgrindHotspotsValue(allocator: std.mem.Allocator, text: []const u8, limit: usize) !std.json.Value {
    var items = std.json.Array.init(allocator);
    var current_fn: []const u8 = "";
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "fn=")) current_fn = line["fn=".len..];
        if (items.items.len >= limit) continue;
        if (line.len > 0 and std.ascii.isDigit(line[0])) {
            var parts = std.mem.tokenizeAny(u8, line, " \t");
            const line_no = parts.next() orelse continue;
            const cost = parts.next() orelse continue;
            var obj = std.json.ObjectMap.empty;
            try obj.put(allocator, "function", .{ .string = try allocator.dupe(u8, current_fn) });
            try obj.put(allocator, "line", .{ .string = try allocator.dupe(u8, line_no) });
            try obj.put(allocator, "cost", .{ .string = try allocator.dupe(u8, cost) });
            try items.append(.{ .object = obj });
        }
    }
    return .{ .array = items };
}

/// Serializes corpus summary fields into an allocator-owned JSON value; allocation failures propagate.
pub fn corpusSummaryValue(allocator: std.mem.Allocator, a: *App, path: []const u8, limit: usize) !std.json.Value {
    const scan = try a.workspace.scanDirectory(allocator, path, null);
    defer scan.deinit(allocator);
    var files = std.json.Array.init(allocator);
    var count: usize = 0;
    var total_bytes: usize = 0;
    for (scan.entries) |entry| {
        count += 1;
        if (files.items.len >= limit) continue;
        const joined = try std.fs.path.join(allocator, &.{ path, entry.path });
        const bytes = a.workspace.readFileAlloc(a.io, joined, 1024 * 1024) catch null;
        const file_bytes: usize = if (bytes) |owned| owned.len else 0;
        if (bytes) |owned| {
            total_bytes += file_bytes;
            a.workspace.allocator.free(owned);
        }
        var obj = std.json.ObjectMap.empty;
        try obj.put(allocator, "path", .{ .string = joined });
        try obj.put(allocator, "bytes", .{ .integer = @intCast(file_bytes) });
        try files.append(.{ .object = obj });
    }
    var obj = try baseValue(allocator, a, "zig_fuzz_corpus_summary", "Fuzz corpus summary", "high", &.{
        "Corpus identity is bounded to files listed in this result; large corpora may be truncated by limit.",
    });
    try obj.put(allocator, "path", .{ .string = path });
    try obj.put(allocator, "file_count", .{ .integer = @intCast(count) });
    try obj.put(allocator, "sampled_file_count", .{ .integer = @intCast(files.items.len) });
    try obj.put(allocator, "sampled_bytes", .{ .integer = @intCast(total_bytes) });
    try obj.put(allocator, "files", .{ .array = files });
    return .{ .object = obj };
}

/// Implements binary info workflow logic using caller-owned inputs.
pub fn binaryInfo(a: *App, allocator: std.mem.Allocator, path: []const u8) !BinaryInfo {
    const abs = try a.workspace.resolve(path);
    defer a.workspace.allocator.free(abs);
    const bytes = try a.workspace.readFileAlloc(a.io, path, max_binary_bytes);
    defer a.workspace.allocator.free(bytes);
    return .{
        .path = try allocator.dupe(u8, path),
        .abs_path = try allocator.dupe(u8, abs),
        .bytes_len = bytes.len,
        .sha256 = try artifacts.sha256Hex(allocator, bytes),
        .format = try allocator.dupe(u8, sniffBinaryFormat(bytes)),
        .stripped_hint = try allocator.dupe(u8, if (std.mem.indexOf(u8, bytes, ".debug") != null) "debug_sections_seen" else "debug_sections_not_seen"),
    };
}

/// Classifies an executable by leading magic bytes (ELF, Mach-O thin/fat, PE,
/// Wasm). This is a hint only and does not parse the container; unknown magic
/// returns "unknown".
pub fn sniffBinaryFormat(bytes: []const u8) []const u8 {
    if (bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "\x7fELF")) return "elf";
    if (bytes.len >= 4 and (std.mem.eql(u8, bytes[0..4], "\xcf\xfa\xed\xfe") or std.mem.eql(u8, bytes[0..4], "\xca\xfe\xba\xbe"))) return "macho";
    if (bytes.len >= 2 and std.mem.eql(u8, bytes[0..2], "MZ")) return "pe";
    if (bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "\x00asm")) return "wasm";
    return "unknown";
}

/// Implements put binary info workflow logic using caller-owned inputs.
pub fn putBinaryInfo(allocator: std.mem.Allocator, obj: *std.json.ObjectMap, info: BinaryInfo) !void {
    try obj.put(allocator, "binary_identity", try binaryInfoValue(allocator, info));
    try obj.put(allocator, "binary_identity_id", try identityFromText(allocator, info.sha256, "binary"));
    try obj.put(allocator, "format", .{ .string = info.format });
    try obj.put(allocator, "size_bytes", .{ .integer = @intCast(info.bytes_len) });
    try obj.put(allocator, "stripped_hint", .{ .string = info.stripped_hint });
}

/// Serializes binary info fields into an allocator-owned JSON value; allocation failures propagate.
pub fn binaryInfoValue(allocator: std.mem.Allocator, info: BinaryInfo) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "path", .{ .string = info.path });
    try obj.put(allocator, "abs_path", .{ .string = info.abs_path });
    try obj.put(allocator, "bytes", .{ .integer = @intCast(info.bytes_len) });
    try obj.put(allocator, "sha256", .{ .string = info.sha256 });
    try obj.put(allocator, "format", .{ .string = info.format });
    try obj.put(allocator, "stripped_hint", .{ .string = info.stripped_hint });
    return .{ .object = obj };
}

/// Serializes section summary fields into an allocator-owned JSON value; allocation failures propagate.
pub fn sectionSummaryValue(allocator: std.mem.Allocator, text: []const u8) !std.json.Value {
    var sections = std.json.Array.init(allocator);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (sections.items.len >= 40) continue;
        if (!std.mem.startsWith(u8, trimmed, ".") and std.mem.indexOf(u8, trimmed, " .") == null) continue;
        var obj = std.json.ObjectMap.empty;
        try obj.put(allocator, "raw", .{ .string = try allocator.dupe(u8, trimmed) });
        try sections.append(.{ .object = obj });
    }
    return .{ .array = sections };
}

/// Serializes symbol summary fields into an allocator-owned JSON value; allocation failures propagate.
pub fn symbolSummaryValue(allocator: std.mem.Allocator, text: []const u8) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "exported_symbol_count", .{ .integer = @intCast(countNeedle(text, " g ")) });
    try obj.put(allocator, "undefined_symbol_count", .{ .integer = @intCast(countNeedle(text, "*UND*")) });
    try obj.put(allocator, "debug_symbol_hint", .{ .bool = std.mem.indexOf(u8, text, ".debug") != null });
    return .{ .object = obj };
}

/// True for one address llvm-symbolizer can take as an input token: `0x`
/// followed by hexadecimal digits, or decimal digits only. Anything else,
/// such as an option (`--obj=...`) or a response file (`@file`), is not.
pub fn isAddressToken(token: []const u8) bool {
    const is_hex = token.len > 2 and token[0] == '0' and (token[1] == 'x' or token[1] == 'X');
    const digits = if (is_hex) token[2..] else token;
    if (digits.len == 0) return false;
    for (digits) |byte| {
        if (!(if (is_hex) std.ascii.isHex(byte) else std.ascii.isDigit(byte))) return false;
    }
    return true;
}

/// Serializes target plan fields into an allocator-owned JSON value; allocation failures propagate.
fn targetPlanValue(allocator: std.mem.Allocator, target: []const u8, command_text: ?[]const u8) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "target", .{ .string = try allocator.dupe(u8, target) });
    try obj.put(allocator, "runtime_class", .{ .string = runtimeClass(target) });
    try obj.put(allocator, "emulator", .{ .string = qemuDefaultForTarget(target) });
    try obj.put(allocator, "command", stringOrNull(command_text));
    try obj.put(allocator, "supported_by_zigar", .{ .bool = !std.mem.eql(u8, runtimeClass(target), "unknown") });
    try obj.put(allocator, "limitations", try stringArrayValue(allocator, &.{"Target planning does not prove the binary can execute under the selected emulator."}));
    return .{ .object = obj };
}

/// Invokes runtime class with caller-owned inputs; command and allocation failures propagate.
pub fn runtimeClass(target: []const u8) []const u8 {
    if (std.mem.indexOf(u8, target, "wasm") != null) return "wasm";
    if (std.mem.indexOf(u8, target, "freestanding") != null or std.mem.indexOf(u8, target, "none") != null) return "bare_metal";
    if (std.mem.indexOf(u8, target, "linux") != null or std.mem.indexOf(u8, target, "native") != null) return "host_or_emulated_os";
    if (std.mem.indexOf(u8, target, "windows") != null or std.mem.indexOf(u8, target, "macos") != null) return "host_os_specific";
    return "unknown";
}

/// Implements qemu default for target workflow logic using caller-owned inputs.
pub fn qemuDefaultForTarget(target: []const u8) []const u8 {
    if (std.mem.indexOf(u8, target, "aarch64") != null) return "qemu-aarch64";
    if (std.mem.indexOf(u8, target, "arm") != null) return "qemu-arm";
    if (std.mem.indexOf(u8, target, "riscv64") != null) return "qemu-riscv64";
    if (std.mem.indexOf(u8, target, "riscv32") != null) return "qemu-riscv32";
    if (std.mem.indexOf(u8, target, "x86_64") != null) return "qemu-x86_64";
    return "qemu-system";
}

/// Serializes embedded detect fields into an allocator-owned JSON value; allocation failures propagate.
pub fn embeddedDetectValue(allocator: std.mem.Allocator, a: *App, limit: usize) !std.json.Value {
    var signals = std.json.Array.init(allocator);
    const scan = try a.workspace.scanDirectory(allocator, ".", null);
    defer scan.deinit(allocator);
    var seen: usize = 0;
    for (scan.entries) |entry| {
        if (seen >= limit) break;
        if (zig_analysis.skipWorkspacePath(entry.path)) continue;
        if (!looksEmbeddedPath(entry.path)) continue;
        const bytes = a.workspace.readFileAlloc(a.io, entry.path, 256 * 1024) catch continue;
        defer a.workspace.allocator.free(bytes);
        if (!containsAny(bytes, &.{ "microzig", "MicroZig", "flash", "linker", "memory", "cortex_m", "rp2040", "stm32", "nrf52" }) and !looksEmbeddedPath(entry.path)) continue;
        seen += 1;
        var item = std.json.ObjectMap.empty;
        try item.put(allocator, "path", .{ .string = try allocator.dupe(u8, entry.path) });
        try item.put(allocator, "signal", .{ .string = embeddedSignal(entry.path, bytes) });
        try item.put(allocator, "line", .{ .integer = @intCast(lineNumberLocal(bytes, firstEmbeddedSignalIndex(bytes))) });
        try signals.append(.{ .object = item });
    }
    var obj = try baseValue(allocator, a, "zig_embedded_detect", "Embedded Zig workspace detection", "medium", &.{
        "Detection is heuristic and should be confirmed against build.zig, board packages, and hardware docs.",
    });
    try obj.put(allocator, "signals", .{ .array = signals });
    try obj.put(allocator, "signal_count", .{ .integer = @intCast(signals.items.len) });
    try obj.put(allocator, "embedded_status", .{ .string = if (signals.items.len > 0) "signals_found" else "no_static_signals" });
    return .{ .object = obj };
}

/// Reports whether embedded path matches the caller-provided data.
fn looksEmbeddedPath(path: []const u8) bool {
    return containsAny(path, &.{ "microzig", "board", "boards", "linker", ".ld", "memory", "firmware", "flash", "openocd" });
}

/// Implements embedded signal workflow logic using caller-owned inputs.
fn embeddedSignal(path: []const u8, bytes: []const u8) []const u8 {
    if (containsAny(bytes, &.{ "microzig", "MicroZig" })) return "microzig";
    if (containsAny(path, &.{ ".ld", "linker" })) return "linker_script";
    if (containsAny(bytes, &.{ "rp2040", "stm32", "nrf52", "cortex_m" })) return "board_or_mcu";
    if (containsAny(bytes, &.{ "flash", "openocd", "probe-rs" })) return "flash_workflow";
    return "embedded_path";
}

/// Implements first embedded signal index workflow logic using caller-owned inputs.
fn firstEmbeddedSignalIndex(bytes: []const u8) usize {
    var best: ?usize = null;
    const needles = [_][]const u8{ "microzig", "MicroZig", "flash", "linker", "rp2040", "stm32", "nrf52", "cortex_m" };
    for (&needles) |needle| {
        if (std.mem.indexOf(u8, bytes, needle)) |idx| best = if (best) |b| @min(b, idx) else idx;
    }
    return best orelse 0;
}

/// Implements board target workflow logic using caller-owned inputs.
pub fn boardTarget(board: []const u8) []const u8 {
    if (containsAny(board, &.{ "rp2040", "pico" })) return "thumb-freestanding-eabi";
    if (containsAny(board, &.{ "stm32", "nrf", "cortex" })) return "thumb-freestanding-eabi";
    if (containsAny(board, &.{"esp32"})) return "xtensa-freestanding-none";
    return "project_defined";
}

/// Reports whether cortex board matches the caller-provided data.
pub fn isCortexBoard(board: []const u8) bool {
    return containsAny(board, &.{ "rp2040", "pico", "stm32", "nrf", "cortex" });
}

/// True when `word` can be passed to OpenOCD as one literal Tcl word. Inside
/// braces Tcl substitutes nothing, so spaces, `$`, `[`, `]`, `;` and quotes
/// are safe; braces themselves, backslashes, and control characters are not
/// (they change where the braced word ends), so such a word cannot be quoted.
pub fn isTclBraceQuotable(word: []const u8) bool {
    for (word) |byte| {
        if (byte == '{' or byte == '}' or byte == '\\' or byte < 0x20 or byte == 0x7f) return false;
    }
    return true;
}

/// True when `word` needs no Tcl quoting at all: path-like characters only.
fn isPlainTclWord(word: []const u8) bool {
    if (word.len == 0) return false;
    for (word) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "_./+:@%,=-", byte) == null) return false;
    }
    return true;
}

/// Builds the suggested flash command. The tool path, board, and image are
/// quoted as shell words (see shell_words); the `<...>` placeholders zigars
/// writes for missing values stay as written for the caller to replace.
/// OpenOCD reads its `-c` argument as Tcl, so the image is additionally
/// brace-quoted as one Tcl word; an image that cannot be (see
/// isTclBraceQuotable) is error.UnquotableTclWord.
pub fn flashCommand(allocator: std.mem.Allocator, flash_name: []const u8, flash_tool: []const u8, board: ?[]const u8, image: ?[]const u8) ![]const u8 {
    var line: shell_words.CommandLine = try .init(allocator, "");
    errdefer line.deinit();
    try shell_words.appendPathOperand(allocator, &line.out, flash_tool);
    if (std.mem.eql(u8, flash_name, "probe-rs")) {
        try line.raw("download --chip");
        if (board) |value| try line.word(value) else try line.raw("<chip>");
        if (image) |value| try line.path(value) else try line.raw("<firmware>");
        return line.toOwnedSlice();
    }
    if (std.mem.eql(u8, flash_name, "openocd")) {
        // `-c` takes one OpenOCD command, so the whole command is one word.
        const firmware = image orelse "<firmware>";
        if (image != null and !isTclBraceQuotable(firmware)) return error.UnquotableTclWord;
        const program = if (image == null or isPlainTclWord(firmware))
            try std.fmt.allocPrint(allocator, "program {s} verify reset exit", .{firmware})
        else
            try std.fmt.allocPrint(allocator, "program {{{s}}} verify reset exit", .{firmware});
        defer allocator.free(program);
        try line.raw("-f <interface.cfg> -f <target.cfg> -c ");
        try shell_words.appendSingleQuoted(allocator, &line.out, program);
        return line.toOwnedSlice();
    }
    try line.raw("<flash args for ");
    if (board) |value| try shell_words.appendQuoted(allocator, &line.out, value) else try line.out.appendSlice(allocator, "<board>");
    try line.out.append(allocator, '>');
    if (image) |value| try line.path(value) else try line.raw("<firmware>");
    return line.toOwnedSlice();
}

/// Serializes base fields into an allocator-owned JSON value; allocation failures propagate.
pub fn baseValue(allocator: std.mem.Allocator, a: *App, kind: []const u8, evidence_basis: []const u8, confidence: []const u8, limitations: []const []const u8) !std.json.ObjectMap {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = kind });
    try obj.put(allocator, "schema_version", .{ .integer = schema_version });
    try obj.put(allocator, "evidence_basis", .{ .string = evidence_basis });
    try obj.put(allocator, "backend_status", try backendStatusValue(allocator, "not_required", true, "not_used", "No external backend is required for this operation.", ""));
    try obj.put(allocator, "command_argv", try argvValue(allocator, &.{}));
    try obj.put(allocator, "platform", try platformValue(allocator, a));
    try obj.put(allocator, "toolchain", try toolchainValue(allocator, a));
    try obj.put(allocator, "target", .null);
    try obj.put(allocator, "artifact_identity", .null);
    try obj.put(allocator, "preimage_identity", .null);
    try obj.put(allocator, "crash_identity", .null);
    try obj.put(allocator, "confidence", .{ .string = confidence });
    try obj.put(allocator, "limitations", try stringArrayValue(allocator, limitations));
    try obj.put(allocator, "skipped_validation", try stringArrayValue(allocator, &.{}));
    return obj;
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

/// Serializes platform fields into an allocator-owned JSON value; allocation failures propagate.
fn platformValue(allocator: std.mem.Allocator, a: *App) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "os", .{ .string = a.context.platform.os });
    try obj.put(allocator, "arch", .{ .string = a.context.platform.arch });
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

/// Implements unsupported backend result workflow logic using caller-owned inputs.
pub fn unsupportedBackendResult(a: *App, allocator: std.mem.Allocator, backend: []const u8, operation: []const u8, resolution: []const u8) !Result {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "backend_error" });
    try obj.put(allocator, "ok", .{ .bool = false });
    try obj.put(allocator, "backend", .{ .string = backend });
    try obj.put(allocator, "operation", .{ .string = operation });
    try obj.put(allocator, "error", .{ .string = "UnsupportedPlatform" });
    try obj.put(allocator, "error_kind", .{ .string = "unsupported_platform" });
    try obj.put(allocator, "platform", try platformValue(allocator, a));
    try obj.put(allocator, "resolution", .{ .string = resolution });
    return structured(allocator, .{ .object = obj });
}

/// Writes evidence artifact fields to the provided JSON stream and propagates writer failures.
fn writeEvidenceArtifact(a: *App, allocator: std.mem.Allocator, path: []const u8, value: std.json.Value, producer: []const u8, artifact_kind: []const u8, argv: []const []const u8, backend: []const u8, target: []const u8, notes: []const u8) !void {
    const bytes = try serializeAlloc(allocator, value);
    try a.workspace.putFile(path, bytes);
    const resolved_abs = try a.workspace.resolveOutput(path);
    defer a.workspace.allocator.free(resolved_abs);
    const identity = try artifacts.identityFromBytes(allocator, path, try allocator.dupe(u8, resolved_abs), bytes);
    try recordWrittenArtifact(a, allocator, .{
        .identity = identity,
        .provenance = .{
            .producer = producer,
            .artifact_kind = artifact_kind,
            .command_argv = argv,
            .backend_name = backend,
            .target = target,
            .notes = notes,
            .toolchain = toolchainProvenance(a),
        },
        .indexed_at_unix_ms = unixMs(a),
    }, bytes);
}

/// Serializes artifact identity fields into an allocator-owned JSON value; allocation failures propagate.
fn artifactIdentityValue(allocator: std.mem.Allocator, a: *App, path: []const u8, bytes: []const u8) !std.json.Value {
    const resolved_abs = try a.workspace.resolveOutput(path);
    defer a.workspace.allocator.free(resolved_abs);
    const identity = try artifacts.identityFromBytes(allocator, path, try allocator.dupe(u8, resolved_abs), bytes);
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "path", .{ .string = path });
    try obj.put(allocator, "abs_path", .{ .string = identity.abs_path });
    try obj.put(allocator, "bytes", .{ .integer = @intCast(identity.bytes) });
    try obj.put(allocator, "sha256", .{ .string = identity.sha256 });
    return .{ .object = obj };
}

/// Builds preimage identity metadata for the requested workspace path.
fn preimageIdentityForPath(a: *App, allocator: std.mem.Allocator, path: []const u8) !std.json.Value {
    const bytes = a.workspace.readFileAlloc(a.io, path, max_evidence_bytes) catch |err| switch (err) {
        error.FileNotFound => return preimageValue(allocator, false, 0, ""),
        else => return err,
    };
    defer a.workspace.allocator.free(bytes);
    const hash = try artifacts.sha256Hex(allocator, bytes);
    return preimageValue(allocator, true, bytes.len, hash);
}

/// Serializes preimage fields into an allocator-owned JSON value; allocation failures propagate.
pub fn preimageValue(allocator: std.mem.Allocator, exists: bool, bytes: usize, sha256: []const u8) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "exists", .{ .bool = exists });
    try obj.put(allocator, "bytes", .{ .integer = @intCast(bytes) });
    try obj.put(allocator, "sha256", if (exists) .{ .string = sha256 } else .null);
    return .{ .object = obj };
}

/// Implements identity from text workflow logic using caller-owned inputs.
pub fn identityFromText(allocator: std.mem.Allocator, text: []const u8, prefix: []const u8) !std.json.Value {
    const hash = try artifacts.sha256Hex(allocator, text);
    return .{ .string = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ prefix, hash[0..@min(16, hash.len)] }) };
}

/// Implements concat argv workflow logic using caller-owned inputs.
pub fn concatArgv(allocator: std.mem.Allocator, prefix: []const []const u8, rest: []const []const u8) ![]const []const u8 {
    var list = std.ArrayList([]const u8).empty;
    try list.appendSlice(allocator, prefix);
    try list.appendSlice(allocator, rest);
    return list.items;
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

/// Implements pct delta workflow logic using caller-owned inputs.
pub fn pctDelta(before: usize, after: usize) f64 {
    if (before == 0) return 0;
    return ((@as(f64, @floatFromInt(after)) - @as(f64, @floatFromInt(before))) / @as(f64, @floatFromInt(before))) * 100.0;
}

/// Implements count needle workflow logic using caller-owned inputs.
fn countNeedle(text: []const u8, needle: []const u8) usize {
    var count: usize = 0;
    var rest = text;
    while (std.mem.indexOf(u8, rest, needle)) |idx| {
        count += 1;
        rest = rest[idx + needle.len ..];
    }
    return count;
}

/// Reports whether any matches the caller-provided data.
fn containsAny(haystack: []const u8, needles: []const []const u8) bool {
    for (needles) |needle| if (std.mem.indexOf(u8, haystack, needle) != null) return true;
    return false;
}

/// Releases argv allocations; callers must not reuse freed items.
pub fn freeArgv(allocator: std.mem.Allocator, argv: []const []const u8) void {
    for (argv) |arg| allocator.free(arg);
    allocator.free(argv);
}
