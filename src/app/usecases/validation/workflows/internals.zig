//! Internals of the validation workflows: phase planning helpers, phase
//! execution through the command port, history records with their JSONL
//! serialization (command, event, and stream fields as UTF-8-safe text),
//! history parsing and failure grouping, and the cleanup and
//! hashing helpers they use. Leaf layer: it never calls the entrypoints.
const std = @import("std");
const shell_words = @import("../../../../domain/shell_words.zig");
const test_output = @import("../../../../domain/zig/test_output.zig");

const app_context = @import("../../../context.zig");
const app_errors = @import("../../../errors.zig");
const ports = @import("../../../ports.zig");
const jsonl_log = @import("../jsonl_log.zig");
const usecase_support = @import("../../usecase_support.zig");

// Shared validation types extracted to workflows/types.zig.
const types = @import("types.zig");
const schema_version = types.schema_version;
const history_max_bytes = types.history_max_bytes;
const history_retain_bytes = types.history_retain_bytes;
const command_output_limit = types.command_output_limit;
const command_output_limit_mode = types.command_output_limit_mode;
const PhaseKind = types.PhaseKind;
const OwnedArgv = types.OwnedArgv;
const Phase = types.Phase;
const SkippedPhase = types.SkippedPhase;
const PhaseRun = types.PhaseRun;
const Preimage = types.Preimage;
const HistoryRecord = types.HistoryRecord;
const FailureRecord = types.FailureRecord;
const SlowPhase = types.SlowPhase;
const HistoryRun = types.HistoryRun;
const HistoryFailure = types.HistoryFailure;
const FailureGroup = types.FailureGroup;
const HistoryRotation = types.HistoryRotation;
const RunFailure = types.RunFailure;

/// Carries phase spec data across use case and port boundaries.
const PhaseSpec = struct {
    id: []const u8,
    kind: PhaseKind,
    tool: ?[]const u8 = null,
    argv: ?[]const []const u8 = null,
    reason: []const u8,
    required: bool,
    risk: []const u8,
};

/// Appends phase data into caller-provided storage, propagating allocation failures.
pub fn appendPhase(allocator: std.mem.Allocator, phases: *std.ArrayList(Phase), spec: PhaseSpec) !void {
    // Append in deterministic order so completion and snapshot output remain stable.
    const id = try allocator.dupe(u8, spec.id);
    errdefer allocator.free(id);
    const tool = if (spec.tool) |tool_value| try allocator.dupe(u8, tool_value) else null;
    errdefer if (tool) |tool_value| allocator.free(tool_value);
    var argv = if (spec.argv) |argv_value| try cloneArgv(allocator, argv_value) else null;
    errdefer if (argv) |*argv_value| argv_value.deinit(allocator);
    const reason = try allocator.dupe(u8, spec.reason);
    errdefer allocator.free(reason);
    const risk = try allocator.dupe(u8, spec.risk);
    errdefer allocator.free(risk);

    const phase_item = Phase{
        .id = id,
        .kind = spec.kind,
        .tool = tool,
        .argv = argv,
        .reason = reason,
        .required = spec.required,
        .risk = risk,
    };
    try phases.append(allocator, phase_item);
}

/// Appends skipped data into caller-provided storage, propagating allocation failures.
pub fn appendSkipped(allocator: std.mem.Allocator, skipped: *std.ArrayList(SkippedPhase), name: []const u8, reason: []const u8) !void {
    // Append in deterministic order so completion and snapshot output remain stable.
    const owned_name = try allocator.dupe(u8, name);
    errdefer allocator.free(owned_name);
    const owned_reason = try allocator.dupe(u8, reason);
    errdefer allocator.free(owned_reason);
    const item = SkippedPhase{
        .name = owned_name,
        .reason = owned_reason,
    };
    try skipped.append(allocator, item);
}

/// Appends owned string data into caller-provided storage, propagating allocation failures.
pub fn appendOwnedString(allocator: std.mem.Allocator, values: *std.ArrayList([]const u8), value: []const u8) !void {
    const owned = try allocator.dupe(u8, value);
    errdefer allocator.free(owned);
    try values.append(allocator, owned);
}

/// Invokes run phase with caller-owned inputs; command and allocation failures propagate.
pub fn runPhase(allocator: std.mem.Allocator, context: app_context.ValidationContext, name: []const u8, argv: []const []const u8, timeout_ms: u64) !PhaseRun {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var owned_argv = try cloneArgv(allocator, argv);
    errdefer owned_argv.deinit(allocator);
    const owned_name = try allocator.dupe(u8, name);
    errdefer allocator.free(owned_name);
    const cwd = try allocator.dupe(u8, context.workspace.root);
    errdefer allocator.free(cwd);

    var result = context.command_runner.run(allocator, .{
        .argv = argv,
        .cwd = context.workspace.root,
        .timeout_ms = timeout_ms,
        .max_stdout_bytes = command_output_limit,
        .max_stderr_bytes = command_output_limit,
        .provenance = "zigars_validation_run phase",
    }) catch |err| return .{
        .name = owned_name,
        .ok = false,
        .argv = owned_argv,
        .cwd = cwd,
        .timeout_ms = saturatingI64(timeout_ms),
        .outcome = .{ .port_error = err },
    };
    defer result.deinit(allocator);

    const stdout = try allocator.dupe(u8, result.stdout);
    errdefer allocator.free(stdout);
    const stderr = try allocator.dupe(u8, result.stderr);
    errdefer allocator.free(stderr);
    const term = result.effectiveTerm();
    return .{
        .name = owned_name,
        .ok = !term.failed() and !result.timed_out,
        .argv = owned_argv,
        .cwd = cwd,
        .timeout_ms = saturatingI64(timeout_ms),
        .outcome = .{ .result = .{
            .exit_code = result.exit_code,
            .term = term,
            .stdout = stdout,
            .stderr = stderr,
            .duration_ms = result.duration_ms,
            .timed_out = result.timed_out,
            .stdout_truncated = result.stdout_truncated,
            .stderr_truncated = result.stderr_truncated,
        } },
    };
}

/// Constructs history record data from caller-owned inputs, propagating allocation failures.
pub fn buildHistoryRecord(
    allocator: std.mem.Allocator,
    recorded_unix_ms: i64,
    plan_id_value: []const u8,
    ok: bool,
    phases: []const PhaseRun,
    skipped: []const SkippedPhase,
) !HistoryRecord {
    // Construct this value in a single path so required fields cannot drift.
    var failures = std.ArrayList(FailureRecord).empty;
    errdefer {
        for (failures.items) |*failure| failure.deinit(allocator);
        failures.deinit(allocator);
    }
    var slow = std.ArrayList(SlowPhase).empty;
    errdefer {
        for (slow.items) |*slow_item| slow_item.deinit(allocator);
        slow.deinit(allocator);
    }
    for (phases) |phase_item| {
        if (!phase_item.ok) {
            const phase = try allocator.dupe(u8, phase_item.name);
            errdefer allocator.free(phase);
            const fingerprint = try std.fmt.allocPrint(allocator, "phase:{s}", .{phase_item.name});
            errdefer allocator.free(fingerprint);
            const failure = FailureRecord{
                .phase = phase,
                .fingerprint = fingerprint,
            };
            try failures.append(allocator, failure);
        }
        const duration_ms = phaseDurationMs(phase_item);
        if (duration_ms > 1000) {
            const phase = try allocator.dupe(u8, phase_item.name);
            errdefer allocator.free(phase);
            const item = SlowPhase{
                .phase = phase,
                .duration_ms = duration_ms,
            };
            try slow.append(allocator, item);
        }
    }
    const failure_items = try failures.toOwnedSlice(allocator);
    errdefer deinitFailureRecords(allocator, failure_items);
    const slow_items = try slow.toOwnedSlice(allocator);
    errdefer deinitSlowPhases(allocator, slow_items);
    const owned_plan_id = try allocator.dupe(u8, plan_id_value);
    errdefer allocator.free(owned_plan_id);
    // A run without a command phase checked nothing; it is not a pass.
    const no_evidence = phases.len == 0;
    return .{
        .recorded_unix_ms = recorded_unix_ms,
        .ok = ok and !no_evidence,
        .no_evidence = no_evidence,
        .plan_id = owned_plan_id,
        .phase_count = phases.len,
        .skipped_count = skipped.len,
        .failures = failure_items,
        .slow_phases = slow_items,
    };
}

/// Reads the history file once for a run. The same bytes give the preimage
/// identity and the text a new record is appended to, so the two cannot
/// disagree. Only a missing file is an empty history; the caller owns the
/// result. The read stays inside the workspace.
pub fn readHistoryFile(allocator: std.mem.Allocator, context: app_context.ValidationContext, path: []const u8) error{OutOfMemory}!jsonl_log.Existing {
    return jsonl_log.readExisting(allocator, context.workspace_store, path, history_max_bytes, "zigars_validation_run history preimage");
}

/// Builds preimage identity metadata from what the history read found. A file
/// that could not be read has an unknown identity and names the read error.
pub fn preimageOf(allocator: std.mem.Allocator, existing: jsonl_log.Existing) error{OutOfMemory}!Preimage {
    return switch (existing) {
        .absent => .{ .exists = false, .bytes = 0 },
        .present => |bytes| .{
            .exists = true,
            .bytes = bytes.len,
            .sha256 = try sha256Hex(allocator, bytes),
        },
        .unreadable => |err| .{
            // These errors come from a file that is there: too large for the
            // read bound, or not readable by this process.
            .exists = err == error.StreamTooLong or err == error.AccessDenied or err == error.PermissionDenied,
            .bytes = 0,
            .read_error = @errorName(err),
        },
    };
}

/// What appending one run to the history file did.
pub const HistoryWrite = union(enum) {
    written: Written,
    /// Nothing was appended; the caller returns this failure.
    failed: RunFailure,

    pub const Written = struct {
        /// Set when the oldest records moved to an archive; caller-owned.
        rotation: ?HistoryRotation = null,
        /// True when the stored record carries bounded output tails only.
        output_elided: bool = false,
    };
};

/// Appends the run to the history file at `path`, whose current content is
/// `existing`. A file that could not be read is never rewritten: that returns
/// a `history_unreadable` failure and leaves the file as it is. When the file
/// would outgrow `history_max_bytes` the oldest records move to an archive
/// next to it, so no append drops a record.
pub fn appendHistory(
    allocator: std.mem.Allocator,
    context: app_context.ValidationContext,
    path: []const u8,
    existing: jsonl_log.Existing,
    recorded_unix_ms: i64,
    record: HistoryRecord,
    phases: []const PhaseRun,
    skipped: []const SkippedPhase,
) error{OutOfMemory}!HistoryWrite {
    const old_bytes = switch (existing) {
        .absent => "",
        .present => |bytes| bytes,
        .unreadable => |err| return .{ .failed = .{ .history_unreadable = .{
            .error_info = app_errors.toolFailure(
                "validation_workflow",
                "read_history",
                "validation_history_unreadable",
                @errorName(err),
                "The existing validation history could not be read, so nothing was written and the file is untouched. Move or trim it, or choose another output path.",
            ),
            .err = err,
            .path = path,
        } } },
    };

    var written: HistoryWrite.Written = .{};
    var line = try historyLineForRun(allocator, record, phases, skipped, .full);
    defer allocator.free(line);
    if (line.len + 1 > history_retain_bytes) {
        // One record must fit the live file with room left for older ones.
        const compact = try historyLineForRun(allocator, record, phases, skipped, .elided);
        allocator.free(line);
        line = compact;
        written.output_elided = true;
    }

    const rotation = jsonl_log.append(allocator, context.workspace_store, .{
        .path = path,
        .existing = old_bytes,
        .record = line,
        .limits = .{ .max_bytes = history_max_bytes, .retain_bytes = history_retain_bytes },
        .stamp_ms = recorded_unix_ms,
        .provenance = "zigars_validation_run history",
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = .{ .history_write_failed = .{
            .error_info = app_errors.toolFailure(
                "validation_workflow",
                "write_history",
                "validation_history_write_failed",
                @errorName(err),
                "Choose a writable validation history path inside the workspace or run with apply=false.",
            ),
            .err = err,
            .path = path,
        } } },
    };
    if (rotation) |rotated| written.rotation = .{
        .archive_path = rotated.archive_path,
        .archived_bytes = rotated.archived_bytes,
        .retained_bytes = rotated.retained_bytes,
    };
    return .{ .written = written };
}

/// Reports whether Zig build source declares a top-level step called `name`
/// (`b.step("name", ...)`). A static reading: a step declared through a
/// helper in another file is not seen.
pub fn buildSourceDeclaresStep(source: []const u8, name: []const u8) bool {
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, source, pos, ".step(")) |at| {
        pos = at + ".step(".len;
        const line_start = if (std.mem.lastIndexOfScalar(u8, source[0..at], '\n')) |newline| newline + 1 else 0;
        if (std.mem.indexOf(u8, source[line_start..at], "//") != null) continue;
        const args = std.mem.trimStart(u8, source[pos..], " \t\r\n");
        if (args.len < name.len + 2 or args[0] != '"') continue;
        if (std.mem.startsWith(u8, args[1..], name) and args[1 + name.len] == '"') return true;
    }
    return false;
}

/// Reports whether the workspace `build.zig` declares the build step `name`.
/// A missing or unreadable `build.zig` declares none.
pub fn buildDeclaresStep(allocator: std.mem.Allocator, context: app_context.ValidationContext, name: []const u8) error{OutOfMemory}!bool {
    const read_result = context.workspace_store.read(allocator, .{
        .path = "build.zig",
        .max_bytes = build_source_max_bytes,
        .provenance = "zigars_validation_plan build steps",
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer read_result.deinit(allocator);
    return buildSourceDeclaresStep(read_result.bytes, name);
}

/// Most bytes of `build.zig` read to look for a step declaration.
pub const build_source_max_bytes: usize = 4 * 1024 * 1024;

/// Reports whether the requested workspace path exists.
pub fn workspacePathExists(allocator: std.mem.Allocator, context: app_context.ValidationContext, path: []const u8) bool {
    // Normalize and constrain path handling here before any downstream filesystem action.
    const result = context.workspace_store.read(allocator, .{
        .path = path,
        .max_bytes = 0,
        .provenance = "zigars_validation_plan path probe",
    }) catch return false;
    result.deinit(allocator);
    return true;
}

/// The newest runs of a history source and how much of it they cover.
pub const ParsedHistory = struct {
    /// The newest `limit` runs, oldest first; caller-owned.
    runs: []HistoryRun,
    /// Runs in the source, including those older than `runs`.
    total: usize,
    /// Lines or array items that are not a JSON object; they are skipped.
    malformed: usize,
};

/// Parses history text: JSONL (one run per line, as the run tool writes it) or
/// one JSON array of runs. A history is appended to, so the newest runs are
/// the last ones: this returns the last `limit` of them in file order. A line
/// or item that is not a JSON object (a torn write, a stray value) is skipped
/// and counted instead of failing the whole read.
pub fn parseHistoryRuns(allocator: std.mem.Allocator, text: []const u8, limit: usize) error{OutOfMemory}!ParsedHistory {
    var out = std.ArrayList(HistoryRun).empty;
    errdefer {
        for (out.items) |*item| item.deinit(allocator);
        out.deinit(allocator);
    }
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len > 0 and trimmed[0] == '[') array: {
        var parsed = std.json.parseFromSlice(std.json.Value, allocator, trimmed, history_parse_options) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Not one JSON array after all: read it line by line.
            else => break :array,
        };
        defer parsed.deinit();
        const items = switch (parsed.value) {
            .array => |array| array.items,
            else => break :array,
        };
        // A run nested deeper than `max_record_depth` is skipped and counted
        // as malformed, as `jsonl_log.scanLines` does for a JSONL line.
        var total: usize = 0;
        for (items) |item| total += @intFromBool(isHistoryRecord(item));
        var skip = total -| limit;
        for (items) |item| {
            if (!isHistoryRecord(item)) continue;
            if (skip > 0) {
                skip -= 1;
                continue;
            }
            var run_item = try historyRunFromValue(allocator, item);
            errdefer run_item.deinit(allocator);
            try out.append(allocator, run_item);
        }
        return .{ .runs = try out.toOwnedSlice(allocator), .total = total, .malformed = items.len - total };
    }

    var lines = try jsonl_log.scanLines(allocator, text);
    defer lines.deinit(allocator);
    for (lines.newest(limit)) |line| {
        var parsed = std.json.parseFromSlice(std.json.Value, allocator, line, history_parse_options) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // `scanLines` validated the syntax, so this is not expected.
            else => continue,
        };
        defer parsed.deinit();
        var run_item = try historyRunFromValue(allocator, parsed.value);
        errdefer run_item.deinit(allocator);
        // Keep the stored line byte for byte rather than a re-serialization.
        const raw_line = try allocator.dupe(u8, line);
        allocator.free(run_item.raw_json);
        run_item.raw_json = raw_line;
        try out.append(allocator, run_item);
    }
    return .{ .runs = try out.toOwnedSlice(allocator), .total = lines.records.len, .malformed = lines.malformed };
}

/// A syntactically valid record always parses: a repeated key keeps its last value.
const history_parse_options: std.json.ParseOptions = .{ .duplicate_field_behavior = .use_last };

/// True for an item of a history array that is a run record: a JSON object
/// nested at most `jsonl_log.max_record_depth` levels deep.
fn isHistoryRecord(item: std.json.Value) bool {
    return item == .object and usecase_support.valueDepthWithin(item, jsonl_log.max_record_depth);
}

/// Builds a HistoryRun from one parsed JSON record, preserving its serialized
/// form in raw_json and extracting ok plus per-failure fingerprints (falling
/// back to the phase name, then "unknown"). Returns allocator-owned data.
fn historyRunFromValue(allocator: std.mem.Allocator, value: std.json.Value) !HistoryRun {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const raw_json = try serializeJsonValueAlloc(allocator, value);
    errdefer allocator.free(raw_json);
    const obj = switch (value) {
        .object => |object| object,
        else => return .{
            .raw_json = raw_json,
            .ok = false,
            .failures = try allocator.alloc(HistoryFailure, 0),
        },
    };
    const failures_value = obj.get("failures") orelse .null;
    const failures_array = switch (failures_value) {
        .array => |array| array,
        else => std.json.Array.init(allocator),
    };
    var failures = std.ArrayList(HistoryFailure).empty;
    errdefer {
        for (failures.items) |*failure| failure.deinit(allocator);
        failures.deinit(allocator);
    }
    for (failures_array.items) |failure_value| {
        const failure_obj = switch (failure_value) {
            .object => |failure_object| failure_object,
            else => continue,
        };
        const fingerprint = stringField(failure_obj, "fingerprint") orelse stringField(failure_obj, "phase") orelse "unknown";
        const owned_fingerprint = try allocator.dupe(u8, fingerprint);
        errdefer allocator.free(owned_fingerprint);
        const sample_json = try serializeJsonValueAlloc(allocator, failure_value);
        errdefer allocator.free(sample_json);
        const item = HistoryFailure{
            .fingerprint = owned_fingerprint,
            .sample_json = sample_json,
        };
        try failures.append(allocator, item);
    }
    return .{
        .raw_json = raw_json,
        .ok = boolField(obj, "ok") orelse false,
        .failures = try failures.toOwnedSlice(allocator),
    };
}

/// Constructs failure groups data from caller-owned inputs, propagating allocation failures.
pub fn buildFailureGroups(allocator: std.mem.Allocator, runs: []const HistoryRun) ![]FailureGroup {
    // Construct this value in a single path so required fields cannot drift.
    var groups = std.ArrayList(FailureGroup).empty;
    errdefer {
        for (groups.items) |*group| group.deinit(allocator);
        groups.deinit(allocator);
    }
    for (runs) |run_item| {
        for (run_item.failures) |failure| {
            var found = false;
            for (groups.items) |*group| {
                if (!std.mem.eql(u8, group.fingerprint, failure.fingerprint)) continue;
                group.count += 1;
                found = true;
                break;
            }
            if (found) continue;
            const fingerprint = try allocator.dupe(u8, failure.fingerprint);
            errdefer allocator.free(fingerprint);
            const sample_json = try allocator.dupe(u8, failure.sample_json);
            errdefer allocator.free(sample_json);
            const group = FailureGroup{
                .fingerprint = fingerprint,
                .count = 1,
                .sample_json = sample_json,
            };
            try groups.append(allocator, group);
        }
    }
    return groups.toOwnedSlice(allocator);
}

/// How much command output one history line carries.
pub const HistoryDetail = enum {
    /// The complete captured streams and every line event.
    full,
    /// The tail of each stream and the event counts, for a run whose full
    /// record would not fit the history file.
    elided,
};

/// Most bytes of one stream an elided history line keeps.
const elided_stream_tail_bytes: usize = 16 * 1024;

/// Bytes of each stream an elided line keeps for a run of `phase_count`
/// phases, so that all tails together stay a small part of the history file.
fn elidedStreamLimit(phase_count: usize) usize {
    const budget = history_retain_bytes / 8;
    return @min(elided_stream_tail_bytes, budget / (2 * @max(1, phase_count)));
}

/// Serializes one run as a single JSONL history line; the caller owns it.
/// Each phase's command and output are stored once, under `phases`.
pub fn historyLineForRun(
    allocator: std.mem.Allocator,
    record: HistoryRecord,
    phases: []const PhaseRun,
    skipped: []const SkippedPhase,
    detail: HistoryDetail,
) ![]const u8 {
    const stream_limit: ?usize = switch (detail) {
        .full => null,
        .elided => elidedStreamLimit(phases.len),
    };
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '{');
    try jsonFieldInt(allocator, &out, "schema_version", schema_version, true);
    try jsonFieldInt(allocator, &out, "recorded_unix_ms", record.recorded_unix_ms, false);
    try jsonFieldBool(allocator, &out, "ok", record.ok, false);
    try jsonFieldString(allocator, &out, "status", record.status().name(), false);
    try jsonFieldString(allocator, &out, "plan_id", record.plan_id, false);
    try jsonFieldInt(allocator, &out, "phase_count", @intCast(record.phase_count), false);
    try jsonFieldInt(allocator, &out, "skipped_count", @intCast(record.skipped_count), false);
    // A failure names its phase and how to run it again. The command's output
    // is under `phases` and is not repeated here.
    try out.appendSlice(allocator, ",\"failures\":[");
    for (record.failures, 0..) |failure, index| {
        if (index > 0) try out.append(allocator, ',');
        try out.append(allocator, '{');
        try jsonFieldString(allocator, &out, "phase", failure.phase, true);
        try jsonFieldString(allocator, &out, "fingerprint", failure.fingerprint, false);
        if (phaseByName(phases, failure.phase)) |phase_item| {
            try jsonFieldStringArray(allocator, &out, "argv", phase_item.argv.items, false);
            try out.append(allocator, ',');
            try serializeJsonString(allocator, &out, "rerun_command");
            try out.append(allocator, ':');
            try writeCommandString(allocator, &out, phase_item.argv.items);
        }
        try out.append(allocator, '}');
    }
    try out.appendSlice(allocator, "],\"slow_phases\":[");
    for (record.slow_phases, 0..) |slow, index| {
        if (index > 0) try out.append(allocator, ',');
        try out.append(allocator, '{');
        try jsonFieldString(allocator, &out, "phase", slow.phase, true);
        try jsonFieldInt(allocator, &out, "duration_ms", slow.duration_ms, false);
        try out.append(allocator, '}');
    }
    try out.appendSlice(allocator, "],\"phases\":[");
    for (phases, 0..) |*phase_item, index| {
        if (index > 0) try out.append(allocator, ',');
        try out.append(allocator, '{');
        try jsonFieldString(allocator, &out, "name", phase_item.name, true);
        try jsonFieldBool(allocator, &out, "ok", phase_item.ok, false);
        try out.append(allocator, ',');
        try serializeJsonString(allocator, &out, "command");
        try out.append(allocator, ':');
        try writeCommandObject(allocator, &out, phase_item, stream_limit);
        try out.append(allocator, ',');
        try serializeJsonString(allocator, &out, "events");
        try out.append(allocator, ':');
        try writeEventsObject(allocator, &out, phase_item, detail);
        try out.append(allocator, '}');
    }
    try out.appendSlice(allocator, "],\"skipped_phases\":[");
    for (skipped, 0..) |skipped_item, index| {
        if (index > 0) try out.append(allocator, ',');
        try out.append(allocator, '{');
        try jsonFieldString(allocator, &out, "name", skipped_item.name, true);
        try jsonFieldString(allocator, &out, "reason", skipped_item.reason, false);
        try out.append(allocator, '}');
    }
    try out.append(allocator, ']');
    if (detail == .elided) try jsonFieldBool(allocator, &out, "output_elided", true, false);
    try out.append(allocator, '}');
    return out.toOwnedSlice(allocator);
}

/// Writes command object fields to the provided JSON stream and propagates writer failures.
/// With a `stream_limit`, only that many trailing bytes of each stream are stored.
fn writeCommandObject(allocator: std.mem.Allocator, out: *std.ArrayList(u8), phase_item: *const PhaseRun, stream_limit: ?usize) !void {
    try out.append(allocator, '{');
    switch (phase_item.outcome) {
        .result => |result| {
            // Keep the command object self-contained: execution metadata,
            // bounded streams, and rerun hints live under one JSON node.
            try jsonFieldString(allocator, out, "kind", "command", true);
            try jsonFieldString(allocator, out, "title", phase_item.name, false);
            try jsonFieldBool(allocator, out, "ok", phase_item.ok, false);
            try jsonFieldString(allocator, out, "cwd", phase_item.cwd, false);
            try jsonFieldStringArray(allocator, out, "argv", phase_item.argv.items, false);
            try jsonFieldInt(allocator, out, "timeout_ms", phase_item.timeout_ms, false);
            try jsonFieldInt(allocator, out, "duration_ms", @intCast(result.duration_ms), false);
            try out.append(allocator, ',');
            try serializeJsonString(allocator, out, "term");
            try out.append(allocator, ':');
            try writeCommandTerm(allocator, out, result.term);
            try jsonStreamFields(allocator, out, "stdout", result.stdout, stream_limit, false);
            try jsonStreamFields(allocator, out, "stderr", result.stderr, stream_limit, false);
            try jsonFieldBool(allocator, out, "stdout_truncated", result.stdout_truncated, false);
            try jsonFieldBool(allocator, out, "stderr_truncated", result.stderr_truncated, false);
            try jsonFieldInt(allocator, out, "stdout_limit", @intCast(command_output_limit), false);
            try jsonFieldInt(allocator, out, "stderr_limit", @intCast(command_output_limit), false);
            try jsonFieldString(allocator, out, "output_limit_mode", command_output_limit_mode, false);
            try jsonFieldBool(allocator, out, "output_limit_exceeded", result.stdout_truncated or result.stderr_truncated, false);
            try out.append(allocator, ',');
            try serializeJsonString(allocator, out, "failure_summary");
            try out.appendSlice(allocator, ":{");
            try jsonFieldBool(allocator, out, "ok", phase_item.ok, true);
            try out.append(allocator, ',');
            try serializeJsonString(allocator, out, "primary");
            try out.appendSlice(allocator, ":null");
            try jsonFieldString(allocator, out, "error_class", if (phase_item.ok) "none" else "workspace_or_build", false);
            try out.append(allocator, ',');
            try serializeJsonString(allocator, out, "rerun_command");
            try out.append(allocator, ':');
            try writeCommandString(allocator, out, phase_item.argv.items);
            try jsonFieldStringArray(allocator, out, "suggested_tools", if (phase_item.ok) &.{} else &.{ "zigars_failure_fusion", "zigars_impact" }, false);
            try jsonFieldString(allocator, out, "likely_scope", if (phase_item.ok) "none" else "workspace_or_build", false);
            try out.append(allocator, '}');
        },
        .port_error => |err| {
            const error_kind = commandErrorKind(err);
            try jsonFieldString(allocator, out, "kind", "command_error", true);
            try jsonFieldString(allocator, out, "title", phase_item.name, false);
            try jsonFieldBool(allocator, out, "ok", false, false);
            try jsonFieldString(allocator, out, "cwd", phase_item.cwd, false);
            try jsonFieldStringArray(allocator, out, "argv", phase_item.argv.items, false);
            try jsonFieldInt(allocator, out, "timeout_ms", phase_item.timeout_ms, false);
            try jsonFieldString(allocator, out, "error", @errorName(err), false);
            try jsonFieldString(allocator, out, "error_kind", error_kind, false);
            try jsonFieldInt(allocator, out, "stdout_limit", @intCast(command_output_limit), false);
            try jsonFieldInt(allocator, out, "stderr_limit", @intCast(command_output_limit), false);
            try jsonFieldString(allocator, out, "output_limit_mode", command_output_limit_mode, false);
            try jsonFieldBool(allocator, out, "output_limit_exceeded", isOutputLimitError(err), false);
            try jsonFieldBool(allocator, out, "stdout_truncated", false, false);
            try jsonFieldBool(allocator, out, "stderr_truncated", false, false);
            try out.append(allocator, ',');
            try serializeJsonString(allocator, out, "failure_summary");
            try out.appendSlice(allocator, ":{");
            try jsonFieldBool(allocator, out, "ok", false, true);
            try out.append(allocator, ',');
            try serializeJsonString(allocator, out, "primary");
            try out.appendSlice(allocator, ":null");
            try jsonFieldString(allocator, out, "error_class", error_kind, false);
            try out.append(allocator, ',');
            try serializeJsonString(allocator, out, "rerun_command");
            try out.append(allocator, ':');
            try writeCommandString(allocator, out, phase_item.argv.items);
            try jsonFieldStringArray(allocator, out, "suggested_tools", &.{ "zigars_doctor", "zigars_context_pack" }, false);
            try jsonFieldString(allocator, out, "likely_scope", if (isTimeoutError(err)) "command_timeout" else "tool_or_backend_configuration", false);
            try out.append(allocator, '}');
        },
    }
    try out.append(allocator, '}');
}

/// Writes events object fields to the provided JSON stream and propagates writer failures.
/// An elided record keeps the counts and leaves the event list empty.
fn writeEventsObject(allocator: std.mem.Allocator, out: *std.ArrayList(u8), phase_item: *const PhaseRun, detail: HistoryDetail) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    try out.append(allocator, '{');
    try jsonFieldString(allocator, out, "kind", "validation_phase", true);
    try jsonFieldInt(allocator, out, "schema_version", schema_version, false);
    try jsonFieldBool(allocator, out, "ok", phase_item.ok, false);
    switch (phase_item.outcome) {
        .result => |result| {
            try jsonFieldStringArray(allocator, out, "argv", phase_item.argv.items, false);
            try jsonFieldString(allocator, out, "parsing_basis", "executed_command", false);
            try out.append(allocator, ',');
            try serializeJsonString(allocator, out, "events");
            try out.append(allocator, ':');
            var counts = EventCounts{};
            try out.append(allocator, '[');
            var first = true;
            const events_out: ?*std.ArrayList(u8) = if (detail == .full) out else null;
            try writeLineEvents(allocator, events_out, result.stderr, "stderr", &first, &counts);
            try writeLineEvents(allocator, events_out, result.stdout, "stdout", &first, &counts);
            try out.append(allocator, ']');
            // Test totals are the runner's own, not a count of matching lines.
            const report = test_output.scan(&.{ result.stderr, result.stdout });
            try out.append(allocator, ',');
            try serializeJsonString(allocator, out, "compiler");
            try out.append(allocator, ':');
            try writeCompilerSummary(allocator, out, counts);
            try out.append(allocator, ',');
            try serializeJsonString(allocator, out, "tests");
            try out.append(allocator, ':');
            try writeTestSummary(allocator, out, report);
            try out.appendSlice(allocator, ",\"timings\":[]");
            try out.append(allocator, ',');
            try serializeJsonString(allocator, out, "summary");
            try out.appendSlice(allocator, ":{");
            try jsonFieldInt(allocator, out, "event_count", counts.event_count, true);
            try jsonFieldInt(allocator, out, "compiler_error_count", counts.compiler_error_count, false);
            try jsonFieldInt(allocator, out, "test_failure_count", saturatingI64(report.counts.notPassed()), false);
            try jsonFieldInt(allocator, out, "test_pass_count", saturatingI64(report.counts.passed), false);
            try jsonFieldInt(allocator, out, "test_skip_count", saturatingI64(report.counts.skipped), false);
            try jsonFieldInt(allocator, out, "test_leak_count", saturatingI64(report.leaked), false);
            try jsonFieldString(allocator, out, "test_count_source", @tagName(report.source), false);
            try jsonFieldInt(allocator, out, "timing_count", 0, false);
            try out.append(allocator, '}');
            // The exit status is known. A failure is explained only when the
            // output holds a compiler diagnostic or test-runner line; zero
            // counts otherwise mean "nothing recognised", not "nothing failed".
            const explained = counts.compiler_error_count > 0 or report.source != .none;
            const low = !phase_item.ok and !explained;
            try jsonFieldString(allocator, out, "confidence", if (low) "low" else "high", false);
            try jsonFieldString(allocator, out, "limitations", if (low)
                "No Zig compiler diagnostic or test-runner line was recognised in the output, so the counts are zero because nothing matched, not because nothing failed; read the raw command output."
            else
                "Event parsing is best-effort over Zig stdout/stderr; raw command output remains the audit source.", false);
        },
        .port_error => |err| {
            // The command error itself is stored once, as the phase's `command`.
            try out.appendSlice(allocator, ",\"events\":[]");
            try jsonFieldString(allocator, out, "error_kind", commandErrorKind(err), false);
            try jsonFieldString(allocator, out, "resolution", "Confirm the configured Zig executable and workspace command can run, or pass captured output as text.", false);
        },
    }
    try out.append(allocator, '}');
}

/// Writes command term fields to the provided JSON stream and propagates writer failures.
fn writeCommandTerm(allocator: std.mem.Allocator, out: *std.ArrayList(u8), term: ports.CommandTerm) !void {
    try out.append(allocator, '{');
    try jsonFieldString(allocator, out, "kind", term.name(), true);
    if (term.exitCode()) |code| try jsonFieldInt(allocator, out, "code", code, false);
    try out.append(allocator, '}');
}

/// Writes command string fields to the provided JSON stream and propagates writer failures.
fn writeCommandString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), argv: []const []const u8) !void {
    // Each argument is one shell word, so the rerun command pastes as the same argv.
    const command = try shell_words.joinArgv(allocator, argv);
    defer allocator.free(command);
    try serializeJsonString(allocator, out, command);
}

/// Appends a `"key":[...]` string-array member to the manual JSON builder `out`;
/// `first` controls whether a leading comma separator is written.
fn jsonFieldStringArray(allocator: std.mem.Allocator, out: *std.ArrayList(u8), key: []const u8, values: []const []const u8, first: bool) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (!first) try out.append(allocator, ',');
    try serializeJsonString(allocator, out, key);
    try out.append(allocator, ':');
    try out.append(allocator, '[');
    for (values, 0..) |value, index| {
        if (index > 0) try out.append(allocator, ',');
        try serializeJsonString(allocator, out, value);
    }
    try out.append(allocator, ']');
}

/// Appends a captured command stream to `out` as `<name>` plus sibling
/// `<name>_invalid_utf8`/`_encoding`/`_byte_count` fields, sanitizing invalid
/// UTF-8 to U+FFFD so the JSONL history line stays valid and reports the
/// original byte count even when bytes were replaced.
///
/// With a `tail_limit` only the stream's last lines within that many bytes are
/// stored; `<name>_byte_count` still reports the whole stream and
/// `<name>_elided_bytes` says how many leading bytes were left out.
fn jsonStreamFields(allocator: std.mem.Allocator, out: *std.ArrayList(u8), name: []const u8, bytes: []const u8, tail_limit: ?usize, first: bool) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const stored = if (tail_limit) |limit| streamTail(bytes, limit) else bytes;
    var safe = try safeTextAlloc(allocator, stored);
    defer safe.deinit(allocator);
    try jsonFieldString(allocator, out, name, safe.text, first);
    try out.append(allocator, ',');
    try writeStreamKey(allocator, out, name, "invalid_utf8");
    try out.appendSlice(allocator, if (safe.invalid_utf8) "true" else "false");
    try out.append(allocator, ',');
    try writeStreamKey(allocator, out, name, "encoding");
    try serializeJsonString(allocator, out, safe.encoding);
    try out.append(allocator, ',');
    try writeStreamKey(allocator, out, name, "byte_count");
    try out.print(allocator, "{d}", .{bytes.len});
    if (stored.len != bytes.len) {
        try out.append(allocator, ',');
        try writeStreamKey(allocator, out, name, "elided_bytes");
        try out.print(allocator, "{d}", .{bytes.len - stored.len});
    }
}

/// The last `limit` bytes of `bytes`, moved forward to the start of a line
/// (or, without one, of a UTF-8 sequence) so the tail does not open mid-way.
fn streamTail(bytes: []const u8, limit: usize) []const u8 {
    if (bytes.len <= limit) return bytes;
    var start = bytes.len - limit;
    if (std.mem.indexOfScalarPos(u8, bytes, start, '\n')) |newline| {
        if (newline + 1 < bytes.len) return bytes[newline + 1 ..];
    }
    while (start < bytes.len and (bytes[start] & 0xc0) == 0x80) start += 1;
    return bytes[start..];
}

/// Writes stream key fields to the provided JSON stream and propagates writer failures.
fn writeStreamKey(allocator: std.mem.Allocator, out: *std.ArrayList(u8), name: []const u8, suffix: []const u8) !void {
    try out.append(allocator, '"');
    try out.appendSlice(allocator, name);
    try out.append(allocator, '_');
    try out.appendSlice(allocator, suffix);
    try out.appendSlice(allocator, "\":");
}

/// Carries safe text data across use case and port boundaries.
const SafeText = struct {
    text: []const u8,
    invalid_utf8: bool,
    encoding: []const u8,
    byte_count: usize,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *SafeText, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
        self.* = undefined;
    }
};

/// Copies bounded text into allocator-owned storage for result payloads.
pub fn safeTextAlloc(allocator: std.mem.Allocator, bytes: []const u8) !SafeText {
    // Keep this logic centralized so callers observe one consistent behavior path.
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

/// Carries event counts data across use case and port boundaries.
const EventCounts = struct {
    event_count: i64 = 0,
    compiler_error_count: i64 = 0,
    compiler_warning_count: i64 = 0,
};

/// Counts the line events of one stream and, when `out` is set, writes them to
/// the JSON stream as array items; writer failures propagate.
fn writeLineEvents(allocator: std.mem.Allocator, out: ?*std.ArrayList(u8), text: []const u8, stream: []const u8, first: *bool, counts: *EventCounts) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var lines = std.mem.splitScalar(u8, text, '\n');
    var line_no: usize = 1;
    while (lines.next()) |raw| : (line_no += 1) {
        // Leading whitespace is kept for classification: the compiler and the
        // test runner start their lines at column 0, and an indented line is
        // a source echo or a test's own output.
        const anchored = std.mem.trimEnd(u8, raw, " \t\r");
        const line = std.mem.trimStart(u8, anchored, " \t");
        if (line.len == 0) continue;
        const kind = test_output.classifyLine(anchored);
        if (kind == .output) continue;
        counts.event_count += 1;
        if (kind == .compiler_error) counts.compiler_error_count += 1;
        if (kind == .compiler_warning) counts.compiler_warning_count += 1;
        const events = out orelse continue;
        if (!first.*) try events.append(allocator, ',');
        first.* = false;
        try events.append(allocator, '{');
        try jsonFieldInt(allocator, events, "line", @intCast(line_no), true);
        try jsonFieldString(allocator, events, "stream", stream, false);
        try jsonFieldString(allocator, events, "event", kind.eventName(), false);
        try jsonFieldString(allocator, events, "message", line, false);
        try events.append(allocator, '}');
    }
}

/// Writes compiler summary fields to the provided JSON stream and propagates writer failures.
fn writeCompilerSummary(allocator: std.mem.Allocator, out: *std.ArrayList(u8), counts: EventCounts) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    try out.append(allocator, '{');
    try jsonFieldInt(allocator, out, "finding_count", counts.compiler_error_count + counts.compiler_warning_count, true);
    try jsonFieldInt(allocator, out, "error_count", counts.compiler_error_count, false);
    try jsonFieldInt(allocator, out, "warning_count", counts.compiler_warning_count, false);
    try jsonFieldInt(allocator, out, "note_count", 0, false);
    try out.appendSlice(allocator, ",\"findings\":[]");
    try out.appendSlice(allocator, ",\"primary\":null");
    try jsonFieldString(allocator, out, "category", if (counts.compiler_error_count > 0) "compile_error" else "none", false);
    try out.appendSlice(allocator, ",\"next_command\":null,\"next_actions\":[]");
    try out.append(allocator, '}');
}

/// Writes test summary fields to the provided JSON stream and propagates writer failures.
/// The counts are the test runner's own totals (`count_source` names the
/// line they come from; `none` when the output has no test-runner line).
fn writeTestSummary(allocator: std.mem.Allocator, out: *std.ArrayList(u8), report: test_output.Report) !void {
    try out.append(allocator, '{');
    try jsonFieldInt(allocator, out, "failure_count", saturatingI64(report.counts.notPassed()), true);
    try jsonFieldInt(allocator, out, "passed_count", saturatingI64(report.counts.passed), false);
    try jsonFieldInt(allocator, out, "skipped_count", saturatingI64(report.counts.skipped), false);
    try jsonFieldInt(allocator, out, "leak_count", saturatingI64(report.leaked), false);
    try jsonFieldString(allocator, out, "count_source", @tagName(report.source), false);
    try out.appendSlice(allocator, ",\"failures\":[]");
    try out.append(allocator, '}');
}

/// Classifies a command output line for validation event summaries with the
/// compiler and test-runner grammars (src/domain/zig/test_output.zig). Event
/// names: `compiler_error`, `compiler_warning`, `test_failure`, `test_pass`,
/// `test_skip`, `test_leak`, `test_summary`, `build_summary`, `build_step`,
/// and `output` for everything else. A test named "FAIL token" or a build
/// runner's `failed command:` line is not a test failure.
pub fn classifyEventLine(line: []const u8) []const u8 {
    return test_output.classifyLine(line).eventName();
}

/// Classifies command failures into stable result categories.
pub fn commandErrorKind(err: ports.PortError) []const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return switch (err) {
        error.Timeout, error.RequestTimeout => "timeout",
        error.StreamTooLong, error.OutputLimitExceeded => "output_limit",
        error.FileNotFound, error.NotFound => "executable_not_found",
        error.AccessDenied, error.PermissionDenied => "permission",
        else => "execution",
    };
}

/// Reports whether output limit error matches the caller-provided data.
pub fn isOutputLimitError(err: ports.PortError) bool {
    return err == error.StreamTooLong or err == error.OutputLimitExceeded;
}

/// Reports whether timeout error matches the caller-provided data.
pub fn isTimeoutError(err: ports.PortError) bool {
    return err == error.Timeout or err == error.RequestTimeout;
}

/// Appends a `"key":"value"` member to the manual JSON builder `out` (both key
/// and value escaped); `first` controls the leading comma separator.
fn jsonFieldString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), key: []const u8, value: []const u8, first: bool) !void {
    if (!first) try out.append(allocator, ',');
    try serializeJsonString(allocator, out, key);
    try out.append(allocator, ':');
    try serializeJsonString(allocator, out, value);
}

/// Appends a `"key":true|false` member to the manual JSON builder `out`; `first`
/// controls the leading comma separator.
fn jsonFieldBool(allocator: std.mem.Allocator, out: *std.ArrayList(u8), key: []const u8, value: bool, first: bool) !void {
    if (!first) try out.append(allocator, ',');
    try serializeJsonString(allocator, out, key);
    try out.append(allocator, ':');
    try out.appendSlice(allocator, if (value) "true" else "false");
}

/// Appends a `"key":<int>` member to the manual JSON builder `out`; `first`
/// controls the leading comma separator.
fn jsonFieldInt(allocator: std.mem.Allocator, out: *std.ArrayList(u8), key: []const u8, value: i64, first: bool) !void {
    if (!first) try out.append(allocator, ',');
    try serializeJsonString(allocator, out, key);
    try out.append(allocator, ':');
    try out.print(allocator, "{d}", .{value});
}

/// Serializes a JSON value to a freshly allocated, caller-owned UTF-8 string.
pub fn serializeJsonValueAlloc(allocator: std.mem.Allocator, value: std.json.Value) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try serializeJsonValue(allocator, &out, value);
    return out.toOwnedSlice(allocator);
}

/// Recursively serializes a JSON value into the builder `out`. Object keys are
/// emitted in iterator order, which is insertion order, keeping output stable.
/// The recursion is bounded: a container nested past
/// `usecase_support.max_value_depth` is written as its placeholder string.
fn serializeJsonValue(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: std.json.Value) !void {
    return serializeJsonValueAt(allocator, out, value, 0);
}

fn serializeJsonValueAt(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: std.json.Value, depth: usize) !void {
    // Keep serialization centralized so output formatting stays consistent across call sites.
    if (depth >= usecase_support.max_value_depth and (value == .array or value == .object)) {
        return serializeJsonString(allocator, out, usecase_support.depth_placeholder);
    }
    switch (value) {
        .null => try out.appendSlice(allocator, "null"),
        .bool => |b| try out.appendSlice(allocator, if (b) "true" else "false"),
        .integer => |i| try out.print(allocator, "{d}", .{i}),
        .float => |f| try out.print(allocator, "{d}", .{f}),
        .number_string => |s| try out.appendSlice(allocator, s),
        .string => |s| try serializeJsonString(allocator, out, s),
        .array => |array| {
            try out.append(allocator, '[');
            for (array.items, 0..) |item, index| {
                if (index > 0) try out.append(allocator, ',');
                try serializeJsonValueAt(allocator, out, item, depth + 1);
            }
            try out.append(allocator, ']');
        },
        .object => |object| {
            try out.append(allocator, '{');
            var it = object.iterator();
            var first = true;
            while (it.next()) |entry| {
                if (!first) try out.append(allocator, ',');
                first = false;
                try serializeJsonString(allocator, out, entry.key_ptr.*);
                try out.append(allocator, ':');
                try serializeJsonValueAt(allocator, out, entry.value_ptr.*, depth + 1);
            }
            try out.append(allocator, '}');
        },
    }
}

/// Serializes json string data into allocator-owned JSON text.
pub fn serializeJsonString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: []const u8) !void {
    // Keep serialization centralized so output formatting stays consistent across call sites.
    const hex = "0123456789abcdef";
    try out.append(allocator, '"');
    for (value) |c| {
        switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            0x08 => try out.appendSlice(allocator, "\\b"),
            0x0c => try out.appendSlice(allocator, "\\f"),
            0x00...0x07, 0x0b, 0x0e...0x1f => {
                try out.appendSlice(allocator, "\\u00");
                try out.append(allocator, hex[c >> 4]);
                try out.append(allocator, hex[c & 0x0f]);
            },
            else => try out.append(allocator, c),
        }
    }
    try out.append(allocator, '"');
}

/// Converts timing input into the duration unit used by result payloads.
fn phaseDurationMs(phase_item: PhaseRun) i64 {
    return switch (phase_item.outcome) {
        .result => |result| @intCast(result.duration_ms),
        .port_error => 0,
    };
}

/// Returns the phase run with the given name, or null; lets the history writer
/// attach full command details to each failure record by name.
pub fn phaseByName(phases: []const PhaseRun, name: []const u8) ?*const PhaseRun {
    for (phases) |*phase_item| {
        if (std.mem.eql(u8, phase_item.name, name)) return phase_item;
    }
    return null;
}

/// Returns the index of the most recent passing run (last ok=true), or null if
/// none passed; used to surface the last-known-good run in history views.
pub fn lastGoodIndex(runs: []const HistoryRun) ?usize {
    var out: ?usize = null;
    for (runs, 0..) |run_item, index| {
        if (run_item.ok) out = index;
    }
    return out;
}

/// Normalizes numeric input into the bounded value used by this workflow.
pub fn normalizedTimeout(timeout_ms: i64) u64 {
    if (timeout_ms <= 0) return 1;
    return @intCast(timeout_ms);
}

/// Normalizes numeric input into the bounded value used by this workflow.
pub fn saturatingI64(value: u64) i64 {
    const max_i64: u64 = @intCast(std.math.maxInt(i64));
    if (value > max_i64) return std.math.maxInt(i64);
    return @intCast(value);
}

/// Clones argv data into allocator-owned storage.
pub fn cloneArgv(allocator: std.mem.Allocator, argv: []const []const u8) !OwnedArgv {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const items = try allocator.alloc([]const u8, argv.len);
    var filled: usize = 0;
    errdefer {
        for (items[0..filled]) |item| allocator.free(item);
        allocator.free(items);
    }
    for (argv, 0..) |arg, index| {
        items[index] = try allocator.dupe(u8, arg);
        filled += 1;
    }
    return .{ .items = items };
}

/// Releases string list allocations; callers must not reuse freed items.
fn freeStringList(allocator: std.mem.Allocator, items: []const []const u8) void {
    for (items) |item| allocator.free(item);
    allocator.free(items);
}

/// Releases failure records allocations; callers must not reuse freed items.
pub fn deinitFailureRecords(allocator: std.mem.Allocator, items: []FailureRecord) void {
    for (items) |*item| item.deinit(allocator);
    allocator.free(items);
}

/// Releases slow phases allocations; callers must not reuse freed items.
pub fn deinitSlowPhases(allocator: std.mem.Allocator, items: []SlowPhase) void {
    for (items) |*item| item.deinit(allocator);
    allocator.free(items);
}

/// Releases history runs allocations; callers must not reuse freed items.
pub fn deinitHistoryRuns(allocator: std.mem.Allocator, items: []HistoryRun) void {
    for (items) |*item| item.deinit(allocator);
    allocator.free(items);
}

/// Releases failure groups allocations; callers must not reuse freed items.
pub fn deinitFailureGroups(allocator: std.mem.Allocator, items: []FailureGroup) void {
    for (items) |*item| item.deinit(allocator);
    allocator.free(items);
}

/// Releases string items allocations; callers must not reuse freed items.
pub fn freeStringItems(allocator: std.mem.Allocator, items: []const []const u8) void {
    for (items) |item| allocator.free(item);
}

/// Extracts bool field data from JSON input without taking ownership of borrowed values.
fn boolField(obj: std.json.ObjectMap, field: []const u8) ?bool {
    return switch (obj.get(field) orelse .null) {
        .bool => |b| b,
        else => null,
    };
}

/// Extracts string field data from JSON input without taking ownership of borrowed values.
fn stringField(obj: std.json.ObjectMap, field: []const u8) ?[]const u8 {
    return switch (obj.get(field) orelse .null) {
        .string => |s| s,
        else => null,
    };
}

/// Derives a deterministic plan id by hashing the mode and changed-file set, so
/// the same inputs always yield the same `validation-<hex>` identifier.
pub fn planId(allocator: std.mem.Allocator, files: []const []const u8, mode: []const u8) ![]const u8 {
    var hasher = std.hash.Wyhash.init(4);
    hasher.update(mode);
    for (files) |file| hasher.update(file);
    return std.fmt.allocPrint(allocator, "validation-{x}", .{hasher.final()});
}

/// Computes a lowercase SHA-256 hex digest in allocator-owned storage.
fn sha256Hex(allocator: std.mem.Allocator, data: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return allocator.dupe(u8, &hex);
}
