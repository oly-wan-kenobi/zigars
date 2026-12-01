//! Parser/toolchain awareness for parser-backed results.
//!
//! Every parser-backed result is stamped with `toolchain` metadata that names
//! the Zig release of zigars' in-process `std.zig.Ast` parser and the Zig the
//! project builds with. When their major.minor releases differ the result is
//! flagged `toolchain_mismatch`, gains a limitation, drops one confidence
//! tier, and carries a `syntax_crosscheck` from the project toolchain's own
//! `zig ast-check`, which states explicitly when the two verdicts disagree.
//!
//! The project version comes from the cached ToolchainVersionProbe port
//! (`zig version`, re-run only when the zig path, PATH, or the executable
//! changes) with build.zig.zon `minimum_zig_version` as the fallback.
//! Callers that must never spawn a process (resource reads, pure-analysis
//! tools) set `allow_spawn = false`: they read the cache only and skip the
//! cross-check, saying so in the result.
const std = @import("std");

const app_context = @import("../../context.zig");
const ports = @import("../../ports.zig");
const env_doctor = @import("../environment/doctor.zig");
const parser_toolchain = @import("../../../domain/zig/parser_toolchain.zig");
const zig_analysis = @import("../../../domain/zig/analysis.zig");

/// Per-file timeout cap for `zig ast-check`.
pub const crosscheck_timeout_ms: u64 = 10_000;
/// Most workspace files cross-checked in one call.
pub const workspace_crosscheck_budget: usize = 6;
/// Most workspace files parsed in-process to pick cross-check candidates.
pub const workspace_crosscheck_scan_limit: usize = 64;
/// Byte cap for build.zig.zon reads.
const build_zon_read_limit: usize = 256 * 1024;
/// Byte cap for source reads while choosing workspace candidates.
const source_read_limit: usize = 512 * 1024;
/// Output caps for one `zig ast-check` run.
const crosscheck_output_limit: usize = 16 * 1024;
const stderr_excerpt_lines: usize = 6;
const stderr_excerpt_bytes: usize = 800;

/// Borrowed per-call dependencies.
pub const Deps = struct {
    workspace_root: []const u8 = "",
    zig_path: []const u8 = "zig",
    command_timeout_ms: i64 = 30_000,
    toolchain_version: ?ports.ToolchainVersionProbe = null,
    command_runner: ?ports.CommandRunner = null,
    workspace_store: ?ports.WorkspaceStore = null,
    workspace_scanner: ?ports.WorkspaceScanner = null,
    /// False for callers that must never spawn a process: the version comes
    /// from the cache only and cross-checks are skipped.
    allow_spawn: bool = true,
};

/// Dependencies for static-analysis tools.
pub fn fromStatic(context: app_context.StaticAnalysisContext) Deps {
    return .{
        .workspace_root = context.workspace.root,
        .zig_path = context.tool_paths.zig,
        .command_timeout_ms = context.timeouts.command_ms,
        .toolchain_version = context.toolchain_version,
        .command_runner = context.command_runner,
        .workspace_store = context.workspace_store,
        .workspace_scanner = context.workspace_scanner,
    };
}

/// Dependencies for project-intelligence tools.
pub fn fromProjectIntelligence(context: app_context.ProjectIntelligenceContext) Deps {
    return fromStatic(context.staticAnalysis());
}

/// Dependencies for runtime UX resource reads, which never spawn.
pub fn fromRuntimeUx(context: app_context.RuntimeUxContext) Deps {
    return .{
        .workspace_root = context.workspace.root,
        .zig_path = context.tool_paths.zig,
        .command_timeout_ms = context.timeouts.command_ms,
        .toolchain_version = context.toolchain_version,
        .workspace_store = context.workspace_store,
        .workspace_scanner = context.workspace_scanner,
        .allow_spawn = false,
    };
}

/// Dependencies for release documentation tools. They check snippets in
/// memory, not workspace files, and are pure-analysis tools, so they read the
/// version cache only and never spawn.
pub fn fromReleaseDocs(context: app_context.ReleaseDocsContext) Deps {
    return .{
        .workspace_root = context.workspace.root,
        .zig_path = context.tool_paths.zig,
        .command_timeout_ms = context.timeouts.command_ms,
        .toolchain_version = context.toolchain_version,
        .workspace_store = context.workspace_store,
        .allow_spawn = false,
    };
}

/// Dependencies from the top-level context (discovery tools).
pub fn fromContext(context: app_context.Context, allow_spawn: bool) Deps {
    return .{
        .workspace_root = context.workspace.root,
        .zig_path = context.tool_paths.zig,
        .command_timeout_ms = context.timeouts.command_ms,
        .toolchain_version = context.ports.toolchain_version,
        .command_runner = context.ports.command_runner,
        .workspace_store = context.ports.workspace,
        .workspace_scanner = context.ports.workspace_scanner,
        .allow_spawn = allow_spawn,
    };
}

/// Per-call version detection. Strings are owned by the detecting allocator
/// (callers pass an arena).
pub const Detection = struct {
    assessment: parser_toolchain.Assessment,
    zig_path: []const u8,
    /// `fresh`, `cached`, `not_probed`, `unavailable`, or `no_probe`.
    lookup_status: []const u8,
    unavailable_reason: ?[]const u8 = null,
    /// `zig version` output when the configured Zig answered.
    zig_version: ?[]const u8 = null,
};

/// What to cross-check with the project toolchain on a mismatch.
pub const CrossCheckScope = union(enum) {
    /// Run no cross-check; the reason is reported.
    skip: []const u8,
    /// Cross-check one workspace file whose in-process verdict is known.
    file: FileTarget,
    /// Cross-check a bounded sample of workspace files, in-process syntax
    /// errors first.
    workspace,
};

/// One workspace file and the in-process parser's verdict on it.
pub const FileTarget = struct {
    path: []const u8,
    parser_ok: bool,
};

/// Detects the project toolchain version once for this call.
pub fn detect(allocator: std.mem.Allocator, deps: Deps) error{OutOfMemory}!Detection {
    var lookup_status: []const u8 = "no_probe";
    var unavailable_reason: ?[]const u8 = null;
    var zig_version: ?[]const u8 = null;
    var parser_version: []const u8 = "unknown";
    if (deps.toolchain_version) |probe| {
        if (probe.zigVersion(allocator, .{
            .mode = if (deps.allow_spawn) .probe else .cached_only,
            .provenance = "static_analysis.toolchain_version",
        })) |result| {
            lookup_status = @tagName(result.status);
            parser_version = try allocator.dupe(u8, result.parser_version);
            zig_version = if (result.version) |value| try allocator.dupe(u8, value) else null;
            unavailable_reason = if (result.unavailable_reason) |value| try allocator.dupe(u8, value) else null;
            result.deinit(allocator);
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                lookup_status = "unavailable";
                unavailable_reason = @errorName(err);
            },
        }
    }
    return .{
        .assessment = parser_toolchain.assess(.{
            .parser_version = parser_version,
            .project_version = zig_version,
            .minimum_zig_version = try readMinimumZigVersion(allocator, deps),
        }),
        .zig_path = deps.zig_path,
        .lookup_status = lookup_status,
        .unavailable_reason = unavailable_reason,
        .zig_version = zig_version,
    };
}

/// Reads build.zig.zon `minimum_zig_version`; absent or unreadable yields null.
fn readMinimumZigVersion(allocator: std.mem.Allocator, deps: Deps) error{OutOfMemory}!?[]const u8 {
    const store = deps.workspace_store orelse return null;
    const read = store.read(allocator, .{
        .path = "build.zig.zon",
        .max_bytes = build_zon_read_limit,
        .provenance = "static_analysis.toolchain_minimum",
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer read.deinit(allocator);
    const minimum = env_doctor.minimumZigVersionFromBuildZon(read.bytes) orelse return null;
    return try allocator.dupe(u8, minimum);
}

/// Spells `-Doptimize=` `mode` for the project's Zig release (Zig 0.17
/// renamed ReleaseSafe to safe, and so on). Reads the version cache and
/// build.zig.zon only, never spawns, and returns a static string; unknown
/// projects get the spelling both supported releases accept.
pub fn projectOptimizeModeName(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, mode: parser_toolchain.OptimizeMode) error{OutOfMemory}![]const u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    return parser_toolchain.optimizeModeName(mode, try cachedProjectVersion(arena.allocator(), context));
}

/// All `-Doptimize=` values joined with `|` for the project's Zig release;
/// see `projectOptimizeModeName`.
pub fn projectOptimizeModeChoices(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext) error{OutOfMemory}![]const u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    return parser_toolchain.optimizeModeChoices(try cachedProjectVersion(arena.allocator(), context));
}

/// A project Zig version and where it came from.
pub const ProjectVersion = struct {
    /// Owned by the caller's allocator when non-null.
    version: ?[]const u8,
    /// `zig_version`, `build_zon_minimum`, or `none` (static).
    source: []const u8,
};

/// Project Zig version from the version cache or build.zig.zon, with its
/// source. Never spawns; the version string is copied into `allocator`.
pub fn cachedProjectVersionInfo(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext) error{OutOfMemory}!ProjectVersion {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var deps = fromStatic(context);
    deps.allow_spawn = false;
    const assessment = (try detect(arena.allocator(), deps)).assessment;
    return .{
        .version = if (assessment.project_version) |version| try allocator.dupe(u8, version) else null,
        .source = parser_toolchain.sourceName(assessment.source),
    };
}

/// Project Zig release from the version cache or build.zig.zon, without spawning.
fn cachedProjectVersion(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext) error{OutOfMemory}!?[]const u8 {
    var deps = fromStatic(context);
    deps.allow_spawn = false;
    return (try detect(allocator, deps)).assessment.project_version;
}

/// Serializes the `toolchain` metadata object.
pub fn toolchainValue(allocator: std.mem.Allocator, detection: Detection) error{OutOfMemory}!std.json.Value {
    const assessment = detection.assessment;
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "parser_zig_version", .{ .string = assessment.parser_version });
    try obj.put(allocator, "project_zig_version", optionalString(assessment.project_version));
    try obj.put(allocator, "project_version_source", .{ .string = parser_toolchain.sourceName(assessment.source) });
    try obj.put(allocator, "minimum_zig_version", optionalString(assessment.minimum_zig_version));
    try obj.put(allocator, "match", optionalBool(assessment.match));
    try obj.put(allocator, "supported_window", try stringArray(allocator, &parser_toolchain.supported_window));
    try obj.put(allocator, "project_in_supported_window", optionalBool(assessment.in_supported_window));
    try obj.put(allocator, "zig_path", .{ .string = detection.zig_path });
    try obj.put(allocator, "version_lookup", .{ .string = detection.lookup_status });
    try obj.put(allocator, "unavailable_reason", optionalString(detection.unavailable_reason));
    return .{ .object = obj };
}

/// Detects the toolchain and stamps parser-backed metadata onto `obj`.
pub fn stamp(allocator: std.mem.Allocator, obj: *std.json.ObjectMap, deps: Deps, scope: CrossCheckScope) error{OutOfMemory}!void {
    try stampDetected(allocator, obj, deps, try detect(allocator, deps), scope);
}

/// Stamps `toolchain` and `toolchain_mismatch` onto a parser-backed result.
/// On a mismatch it also lowers `confidence` (and `evidence_basis.confidence`)
/// one tier, appends the mismatch limitation, runs the requested cross-check,
/// and appends an explicit note for every file where the in-process parser
/// and the project toolchain disagree.
pub fn stampDetected(allocator: std.mem.Allocator, obj: *std.json.ObjectMap, deps: Deps, detection: Detection, scope: CrossCheckScope) error{OutOfMemory}!void {
    try obj.put(allocator, "toolchain", try toolchainValue(allocator, detection));
    const mismatch = detection.assessment.mismatch();
    try obj.put(allocator, "toolchain_mismatch", .{ .bool = mismatch });
    if (!mismatch) return;

    downgradeConfidence(obj);
    if (obj.getPtr("evidence_basis")) |basis| switch (basis.*) {
        .object => |*basis_obj| downgradeConfidence(basis_obj),
        else => {},
    };
    const limitation = try parser_toolchain.mismatchLimitation(allocator, detection.assessment);
    try appendLimitation(allocator, obj, limitation);

    const crosscheck = try crossCheck(allocator, deps, detection, scope);
    try obj.put(allocator, "syntax_crosscheck", crosscheck.value);
    for (crosscheck.disagreement_notes) |note| try appendLimitation(allocator, obj, note);
}

/// Lowers a string `confidence` field one tier when present.
fn downgradeConfidence(obj: *std.json.ObjectMap) void {
    const slot = obj.getPtr("confidence") orelse return;
    switch (slot.*) {
        .string => |text| slot.* = .{ .string = parser_toolchain.downgradeConfidence(text) },
        else => {},
    }
}

/// Appends a limitation to `limitations` and `evidence_basis.limitations`,
/// creating the top-level array when the result has none. An evidence array
/// that shares the top-level array's buffer is not appended to twice.
fn appendLimitation(allocator: std.mem.Allocator, obj: *std.json.ObjectMap, text: []const u8) error{OutOfMemory}!void {
    const basis_limitations = evidenceLimitations(obj);
    const top_limitations: ?*std.json.Array = if (obj.getPtr("limitations")) |slot| switch (slot.*) {
        .array => |*array| array,
        else => null,
    } else null;
    const shared = basis_limitations != null and top_limitations != null and basis_limitations.?.items.ptr == top_limitations.?.items.ptr;
    if (top_limitations) |array| {
        try array.append(.{ .string = text });
    } else if (obj.get("limitations") == null) {
        var array = std.json.Array.init(allocator);
        try array.append(.{ .string = text });
        try obj.put(allocator, "limitations", .{ .array = array });
    }
    if (!shared) if (basis_limitations) |array| try array.append(.{ .string = text });
}

/// Returns `evidence_basis.limitations` when the result carries that array.
fn evidenceLimitations(obj: *std.json.ObjectMap) ?*std.json.Array {
    const basis = obj.getPtr("evidence_basis") orelse return null;
    switch (basis.*) {
        .object => |*basis_obj| {
            const slot = basis_obj.getPtr("limitations") orelse return null;
            return switch (slot.*) {
                .array => |*array| array,
                else => null,
            };
        },
        else => return null,
    }
}

/// Cross-check value plus the disagreement notes to surface as limitations.
const CrossCheck = struct {
    value: std.json.Value,
    disagreement_notes: []const []const u8 = &.{},
};

/// Runs the cross-check for `scope`, or explains why none ran.
fn crossCheck(allocator: std.mem.Allocator, deps: Deps, detection: Detection, scope: CrossCheckScope) error{OutOfMemory}!CrossCheck {
    const scope_name: []const u8 = switch (scope) {
        .skip => "none",
        .file => "file",
        .workspace => "workspace_sample",
    };
    if (scope == .skip) return .{ .value = try notRunValue(allocator, scope_name, detection, scope.skip) };
    if (!deps.allow_spawn) return .{ .value = try notRunValue(allocator, scope_name, detection, "this read never spawns processes; call the matching parser-backed tool for a `zig ast-check` cross-check") };
    if (detection.zig_version == null) return .{ .value = try notRunValue(allocator, scope_name, detection, "the configured Zig did not report a version, so `zig ast-check` cannot run") };
    if (deps.command_runner == null) return .{ .value = try notRunValue(allocator, scope_name, detection, "command runner unavailable") };
    if (deps.workspace_store == null) return .{ .value = try notRunValue(allocator, scope_name, detection, "workspace store unavailable") };
    return switch (scope) {
        .skip => unreachable,
        .file => |target| fileCrossCheck(allocator, deps, detection, target),
        .workspace => workspaceCrossCheck(allocator, deps, detection),
    };
}

/// Cross-checks one file and reports it at the top level of the value.
fn fileCrossCheck(allocator: std.mem.Allocator, deps: Deps, detection: Detection, target: FileTarget) error{OutOfMemory}!CrossCheck {
    const outcome = try checkFile(allocator, deps, detection, target);
    var obj = try baseValue(allocator, "file", detection, true);
    try obj.put(allocator, "ok", optionalBool(outcome.toolchain_ok));
    try putFileOutcome(allocator, &obj, outcome);
    var notes: std.ArrayList([]const u8) = .empty;
    if (parser_toolchain.isDisagreement(outcome.agreement)) try notes.append(allocator, outcome.note);
    return .{ .value = .{ .object = obj }, .disagreement_notes = try notes.toOwnedSlice(allocator) };
}

/// Cross-checks up to `workspace_crosscheck_budget` workspace files, putting
/// files the in-process parser rejects first.
fn workspaceCrossCheck(allocator: std.mem.Allocator, deps: Deps, detection: Detection) error{OutOfMemory}!CrossCheck {
    const candidates = try workspaceCandidates(allocator, deps);
    var files = std.json.Array.init(allocator);
    var notes: std.ArrayList([]const u8) = .empty;
    var checked: usize = 0;
    var any_rejected = false;
    var any_unknown = false;
    var first_excerpt: []const u8 = "";
    var stopped_reason: ?[]const u8 = null;
    for (candidates) |candidate| {
        if (checked >= workspace_crosscheck_budget) break;
        const outcome = try checkFile(allocator, deps, detection, candidate);
        checked += 1;
        var item = std.json.ObjectMap.empty;
        try item.put(allocator, "ok", optionalBool(outcome.toolchain_ok));
        try putFileOutcome(allocator, &item, outcome);
        try files.append(.{ .object = item });
        if (outcome.toolchain_ok) |accepted| {
            if (!accepted) {
                any_rejected = true;
                if (first_excerpt.len == 0) first_excerpt = outcome.stderr_excerpt;
            }
        } else any_unknown = true;
        if (parser_toolchain.isDisagreement(outcome.agreement)) try notes.append(allocator, outcome.note);
        // A timeout usually means every later run would time out too.
        if (outcome.timed_out) {
            stopped_reason = "stopped after a `zig ast-check` timeout";
            break;
        }
    }
    var obj = try baseValue(allocator, "workspace_sample", detection, true);
    const ok: std.json.Value = if (checked == 0 or (any_unknown and !any_rejected)) .null else .{ .bool = !any_rejected };
    try obj.put(allocator, "ok", ok);
    try obj.put(allocator, "candidate_file_count", .{ .integer = @intCast(candidates.len) });
    try obj.put(allocator, "checked_file_count", .{ .integer = @intCast(checked) });
    try obj.put(allocator, "complete", .{ .bool = checked == candidates.len });
    try obj.put(allocator, "disagreement_count", .{ .integer = @intCast(notes.items.len) });
    try obj.put(allocator, "files", .{ .array = files });
    try obj.put(allocator, "stderr_excerpt", .{ .string = first_excerpt });
    try obj.put(allocator, "stopped_reason", optionalString(stopped_reason));
    try obj.put(allocator, "note", .{ .string = try workspaceNote(allocator, checked, candidates.len, notes.items.len) });
    return .{ .value = .{ .object = obj }, .disagreement_notes = try notes.toOwnedSlice(allocator) };
}

/// Summary sentence for a workspace cross-check.
fn workspaceNote(allocator: std.mem.Allocator, checked: usize, candidates: usize, disagreements: usize) error{OutOfMemory}![]const u8 {
    if (checked == 0) return "No readable workspace Zig files were available to cross-check.";
    return std.fmt.allocPrint(
        allocator,
        "Cross-checked {d} of {d} workspace Zig files with the project toolchain (files the in-process parser rejects first); {d} disagree with the in-process parser. Files outside this sample were not cross-checked.",
        .{ checked, candidates, disagreements },
    );
}

/// Scans workspace Zig files and orders them for cross-checking: files the
/// in-process parser rejects first, then the rest in scan order.
fn workspaceCandidates(allocator: std.mem.Allocator, deps: Deps) error{OutOfMemory}![]FileTarget {
    const scanner = deps.workspace_scanner orelse return &.{};
    const store = deps.workspace_store orelse return &.{};
    const scan = scanner.scanZigFiles(allocator, .{
        .max_files = workspace_crosscheck_scan_limit,
        .provenance = "static_analysis.syntax_crosscheck",
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    defer scan.deinit(allocator);
    var rejected: std.ArrayList(FileTarget) = .empty;
    var accepted: std.ArrayList(FileTarget) = .empty;
    for (scan.files) |file| {
        if (zig_analysis.skipWorkspacePath(file.path)) continue;
        const read = store.read(allocator, .{
            .path = file.path,
            .max_bytes = source_read_limit,
            .provenance = "static_analysis.syntax_crosscheck",
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer read.deinit(allocator);
        const errors = try zig_analysis.syntaxErrorCount(allocator, read.bytes);
        const target: FileTarget = .{ .path = try allocator.dupe(u8, file.path), .parser_ok = errors == 0 };
        try (if (target.parser_ok) &accepted else &rejected).append(allocator, target);
    }
    try rejected.appendSlice(allocator, accepted.items);
    return rejected.toOwnedSlice(allocator);
}

/// Result of one `zig ast-check` run compared with the in-process verdict.
const FileOutcome = struct {
    file: []const u8,
    parser_ok: bool,
    toolchain_ok: ?bool,
    agreement: parser_toolchain.Agreement,
    exit_code: ?i64 = null,
    timed_out: bool = false,
    stderr_excerpt: []const u8 = "",
    unavailable_reason: ?[]const u8 = null,
    note: []const u8,
};

/// Runs `zig ast-check` on one workspace file (by its resolved path, so a
/// name starting with `-` cannot be read as a flag) and classifies it.
fn checkFile(allocator: std.mem.Allocator, deps: Deps, detection: Detection, target: FileTarget) error{OutOfMemory}!FileOutcome {
    const store = deps.workspace_store.?;
    const runner = deps.command_runner.?;
    var toolchain_ok: ?bool = null;
    var exit_code: ?i64 = null;
    var timed_out = false;
    var excerpt: []const u8 = "";
    var reason: ?[]const u8 = null;
    if (store.resolve(allocator, .{ .path = target.path, .provenance = "static_analysis.syntax_crosscheck" })) |resolved| {
        defer resolved.deinit(allocator);
        if (runner.run(allocator, .{
            .argv = &.{ deps.zig_path, "ast-check", resolved.path },
            .cwd = deps.workspace_root,
            .timeout_ms = @min(crosscheck_timeout_ms, @as(u64, @intCast(@max(deps.command_timeout_ms, 1)))),
            .max_stdout_bytes = crosscheck_output_limit,
            .max_stderr_bytes = crosscheck_output_limit,
            .provenance = "static_analysis.syntax_crosscheck",
        })) |result| {
            defer result.deinit(allocator);
            if (result.timed_out) {
                timed_out = true;
                reason = "Timeout";
            } else {
                const term = result.effectiveTerm();
                exit_code = term.exitCode();
                toolchain_ok = !term.failed();
                excerpt = try allocator.dupe(u8, parser_toolchain.stderrExcerpt(result.stderr, stderr_excerpt_lines, stderr_excerpt_bytes));
            }
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Timeout, error.RequestTimeout => {
                timed_out = true;
                reason = "Timeout";
            },
            else => reason = @errorName(err),
        }
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => reason = @errorName(err),
    }
    const agreement = parser_toolchain.classify(target.parser_ok, toolchain_ok);
    return .{
        .file = target.path,
        .parser_ok = target.parser_ok,
        .toolchain_ok = toolchain_ok,
        .agreement = agreement,
        .exit_code = exit_code,
        .timed_out = timed_out,
        .stderr_excerpt = excerpt,
        .unavailable_reason = reason,
        .note = try parser_toolchain.agreementNote(allocator, .{
            .file = target.path,
            .agreement = agreement,
            .parser_version = detection.assessment.parser_version,
            .project_version = detection.zig_version,
            .unavailable_reason = reason,
        }),
    };
}

/// Puts the per-file fields of a cross-check outcome.
fn putFileOutcome(allocator: std.mem.Allocator, obj: *std.json.ObjectMap, outcome: FileOutcome) error{OutOfMemory}!void {
    try obj.put(allocator, "file", .{ .string = outcome.file });
    try obj.put(allocator, "parser_status", .{ .string = if (outcome.parser_ok) "ok" else "syntax_errors" });
    try obj.put(allocator, "agreement", .{ .string = parser_toolchain.agreementName(outcome.agreement) });
    try obj.put(allocator, "exit_code", if (outcome.exit_code) |code| .{ .integer = code } else .null);
    try obj.put(allocator, "timed_out", .{ .bool = outcome.timed_out });
    try obj.put(allocator, "stderr_excerpt", .{ .string = outcome.stderr_excerpt });
    try obj.put(allocator, "unavailable_reason", optionalString(outcome.unavailable_reason));
    try obj.put(allocator, "note", .{ .string = outcome.note });
}

/// Common cross-check fields.
fn baseValue(allocator: std.mem.Allocator, scope: []const u8, detection: Detection, ran: bool) error{OutOfMemory}!std.json.ObjectMap {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "ran", .{ .bool = ran });
    try obj.put(allocator, "scope", .{ .string = scope });
    try obj.put(allocator, "tool", .{ .string = parser_toolchain.crosscheck_tool });
    try obj.put(allocator, "zig_path", .{ .string = detection.zig_path });
    try obj.put(allocator, "project_zig_version", optionalString(detection.zig_version));
    return obj;
}

/// Cross-check value for a check that did not run.
fn notRunValue(allocator: std.mem.Allocator, scope: []const u8, detection: Detection, reason: []const u8) error{OutOfMemory}!std.json.Value {
    var obj = try baseValue(allocator, scope, detection, false);
    try obj.put(allocator, "ok", .null);
    try obj.put(allocator, "reason", .{ .string = reason });
    return .{ .object = obj };
}

/// JSON string or null.
fn optionalString(value: ?[]const u8) std.json.Value {
    return if (value) |text| .{ .string = text } else .null;
}

/// JSON bool or null.
fn optionalBool(value: ?bool) std.json.Value {
    return if (value) |flag| .{ .bool = flag } else .null;
}

/// JSON array of borrowed strings.
fn stringArray(allocator: std.mem.Allocator, values: []const []const u8) error{OutOfMemory}!std.json.Value {
    var array = std.json.Array.init(allocator);
    for (values) |value| try array.append(.{ .string = value });
    return .{ .array = array };
}
