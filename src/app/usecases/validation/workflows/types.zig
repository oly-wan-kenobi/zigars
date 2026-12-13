//! Request, result, and history types of the validation workflows, with the
//! schema version, history path and size limits, and command output limits
//! they share. Leaf layer: it never imports the workflow entrypoints.
const std = @import("std");

const app_errors = @import("../../../errors.zig");
const ports = @import("../../../ports.zig");

/// Schema version written into this module's structured payloads.
pub const schema_version: i64 = 1;
/// Default history path used when the caller omits an explicit value.
pub const history_path_default = ".zigars-cache/validation/history.jsonl";
/// Most bytes the live history file may hold. History reads use the same
/// bound, so a file the run tool wrote can always be read back.
pub const history_max_bytes: usize = 8 * 1024 * 1024;
/// Most bytes left in the live history file when it is rotated, the new
/// record included; the older lines move to an archive file next to it.
pub const history_retain_bytes: usize = history_max_bytes / 2;
/// Command output limit applied when collecting workflow evidence.
pub const command_output_limit: usize = 1024 * 1024;
/// Command output limit mode applied when collecting workflow evidence.
pub const command_output_limit_mode = "truncate_on_limit";

/// Defines the allowed phase kind variants accepted by this workflow.
pub const PhaseKind = enum {
    tool_only,
    command,

    /// Returns the stable wire name for this enum variant.
    pub fn name(self: PhaseKind) []const u8 {
        return switch (self) {
            .tool_only => "tool_only",
            .command => "command",
        };
    }
};

/// Carries owned string list data across use case and port boundaries.
pub const OwnedStringList = struct {
    items: []const []const u8,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *OwnedStringList, allocator: std.mem.Allocator) void {
        for (self.items) |item| allocator.free(item);
        allocator.free(self.items);
        self.* = undefined;
    }
};

/// Carries owned argv data across use case and port boundaries.
pub const OwnedArgv = struct {
    items: []const []const u8,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *OwnedArgv, allocator: std.mem.Allocator) void {
        for (self.items) |item| allocator.free(item);
        allocator.free(self.items);
        self.* = undefined;
    }
};

/// Carries phase data across use case and port boundaries.
pub const Phase = struct {
    id: []const u8,
    kind: PhaseKind,
    tool: ?[]const u8 = null,
    argv: ?OwnedArgv = null,
    reason: []const u8,
    required: bool,
    risk: []const u8,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *Phase, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        if (self.tool) |tool| allocator.free(tool);
        if (self.argv) |*argv| argv.deinit(allocator);
        allocator.free(self.reason);
        allocator.free(self.risk);
        self.* = undefined;
    }
};

/// Carries skipped phase data across use case and port boundaries.
pub const SkippedPhase = struct {
    name: []const u8,
    reason: []const u8,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *SkippedPhase, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.reason);
        self.* = undefined;
    }
};

/// Carries risk data across use case and port boundaries.
pub const Risk = struct {
    changed_file_count: usize,
    touches_zig_source: bool,
    touches_build_config: bool,
    touches_docs: bool,
    level: []const u8,
};

/// Carries plan request data across use case and port boundaries.
pub const PlanRequest = struct {
    mode: []const u8 = "standard",
    goal: ?[]const u8 = null,
    changed_paths: []const []const u8 = &.{},
    include_semantic: bool = true,
};

/// Carries plan result data across use case and port boundaries.
pub const PlanResult = struct {
    schema_version: i64 = 1,
    plan_id: []const u8,
    mode: []const u8,
    goal: ?[]const u8,
    facts: OwnedStringList,
    risk: Risk,
    phases: []Phase,
    skipped_phases: []SkippedPhase,
    unknowns: OwnedStringList,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *PlanResult, allocator: std.mem.Allocator) void {
        // Only release owned state here to avoid invalidating borrowed data.
        allocator.free(self.plan_id);
        allocator.free(self.mode);
        if (self.goal) |goal| allocator.free(goal);
        self.facts.deinit(allocator);
        for (self.phases) |*phase| phase.deinit(allocator);
        allocator.free(self.phases);
        for (self.skipped_phases) |*skipped| skipped.deinit(allocator);
        allocator.free(self.skipped_phases);
        self.unknowns.deinit(allocator);
        self.* = undefined;
    }
};

/// Carries run request data across use case and port boundaries.
pub const RunRequest = struct {
    plan: PlanRequest,
    output: []const u8 = history_path_default,
    apply: bool = false,
    stop_on_failure: bool = false,
    timeout_ms: ?u64 = null,
};

/// Represents command outcome alternatives carried across the workflow boundary.
pub const CommandOutcome = union(enum) {
    result: CommandResult,
    port_error: ports.PortError,
};

/// Carries command result data across use case and port boundaries.
pub const CommandResult = struct {
    exit_code: i32,
    term: ports.CommandTerm,
    stdout: []const u8,
    stderr: []const u8,
    duration_ms: u64,
    timed_out: bool,
    stdout_truncated: bool,
    stderr_truncated: bool,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *CommandResult, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
        self.* = undefined;
    }
};

/// Carries phase run data across use case and port boundaries.
pub const PhaseRun = struct {
    name: []const u8,
    ok: bool,
    argv: OwnedArgv,
    cwd: []const u8,
    timeout_ms: i64,
    outcome: CommandOutcome,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *PhaseRun, allocator: std.mem.Allocator) void {
        // Only release owned state here to avoid invalidating borrowed data.
        allocator.free(self.name);
        self.argv.deinit(allocator);
        allocator.free(self.cwd);
        switch (self.outcome) {
            .result => |*result| result.deinit(allocator),
            .port_error => {},
        }
        self.* = undefined;
    }
};

/// Outcome of one validation run.
pub const RunStatus = enum {
    /// At least one command phase ran and every one passed.
    passed,
    /// A command phase failed.
    failed,
    /// No command phase ran, so the run is evidence of nothing.
    no_evidence,

    /// Returns the stable wire name for this enum variant.
    pub fn name(self: RunStatus) []const u8 {
        return @tagName(self);
    }

    /// Derives the status from a result's `ok` and `no_evidence` fields.
    pub fn of(ok: bool, no_evidence: bool) RunStatus {
        if (no_evidence) return .no_evidence;
        return if (ok) .passed else .failed;
    }
};

/// Carries preimage data across use case and port boundaries.
pub const Preimage = struct {
    exists: bool,
    bytes: usize,
    sha256: ?[]const u8 = null,
    /// Name of the error that kept an existing file from being read (for
    /// example `StreamTooLong` for a file over the read bound). The identity
    /// is then unknown: `bytes` is 0 and `sha256` is null. Static string.
    read_error: ?[]const u8 = null,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *Preimage, allocator: std.mem.Allocator) void {
        if (self.sha256) |hash| allocator.free(hash);
        self.* = undefined;
    }
};

/// Carries history record data across use case and port boundaries.
pub const HistoryRecord = struct {
    recorded_unix_ms: i64,
    /// True only when a command phase ran and all of them passed.
    ok: bool,
    /// True when no command phase ran; `ok` is then false.
    no_evidence: bool = false,
    plan_id: []const u8,
    phase_count: usize,
    skipped_count: usize,
    failures: []FailureRecord,
    slow_phases: []SlowPhase,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *HistoryRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.plan_id);
        for (self.failures) |*failure| failure.deinit(allocator);
        allocator.free(self.failures);
        for (self.slow_phases) |*slow| slow.deinit(allocator);
        allocator.free(self.slow_phases);
        self.* = undefined;
    }

    /// Passed, failed, or no evidence.
    pub fn status(self: HistoryRecord) RunStatus {
        return RunStatus.of(self.ok, self.no_evidence);
    }
};

/// Carries failure record data across use case and port boundaries.
pub const FailureRecord = struct {
    phase: []const u8,
    fingerprint: []const u8,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *FailureRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.phase);
        allocator.free(self.fingerprint);
        self.* = undefined;
    }
};

/// Carries slow phase data across use case and port boundaries.
pub const SlowPhase = struct {
    phase: []const u8,
    duration_ms: i64,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *SlowPhase, allocator: std.mem.Allocator) void {
        allocator.free(self.phase);
        self.* = undefined;
    }
};

/// A rotation of the history file done by one applied run.
pub const HistoryRotation = struct {
    /// Workspace path of the archive that now holds the oldest records.
    archive_path: []const u8,
    archived_bytes: usize,
    /// Bytes of older records left in the live file ahead of the new one.
    retained_bytes: usize,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *HistoryRotation, allocator: std.mem.Allocator) void {
        allocator.free(self.archive_path);
        self.* = undefined;
    }
};

/// Carries run report data across use case and port boundaries.
pub const RunReport = struct {
    schema_version: i64 = 1,
    /// True only when a command phase ran and all of them passed.
    ok: bool,
    /// True when the plan selected no command phase; `ok` is then false.
    no_evidence: bool = false,
    plan: PlanResult,
    phases: []PhaseRun,
    skipped_phases: []SkippedPhase,
    history_record: HistoryRecord,
    history_path: []const u8,
    history_applied: bool,
    requires_apply_for_history: bool,
    preimage_identity: Preimage,
    /// Set when the applied write moved the oldest records to an archive.
    history_rotation: ?HistoryRotation = null,
    /// True when the stored record leaves out command output and line events
    /// because the full record would not fit the history file.
    history_output_elided: bool = false,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *RunReport, allocator: std.mem.Allocator) void {
        // Only release owned state here to avoid invalidating borrowed data.
        self.plan.deinit(allocator);
        for (self.phases) |*phase| phase.deinit(allocator);
        allocator.free(self.phases);
        for (self.skipped_phases) |*skipped| skipped.deinit(allocator);
        allocator.free(self.skipped_phases);
        self.history_record.deinit(allocator);
        allocator.free(self.history_path);
        self.preimage_identity.deinit(allocator);
        if (self.history_rotation) |*rotation| rotation.deinit(allocator);
        self.* = undefined;
    }

    /// Passed, failed, or no evidence.
    pub fn status(self: RunReport) RunStatus {
        return RunStatus.of(self.ok, self.no_evidence);
    }
};

/// Carries workspace failure data across use case and port boundaries.
pub const WorkspaceFailure = struct {
    error_info: app_errors.AppError,
    err: ports.PortError,
    path: []const u8,
};

/// Represents run failure alternatives carried across the workflow boundary.
pub const RunFailure = union(enum) {
    history_write_failed: WorkspaceFailure,
    /// The existing history file could not be read (any error other than the
    /// file being absent), so it was left untouched and nothing was written.
    history_unreadable: WorkspaceFailure,
};

/// Represents run outcome alternatives carried across the workflow boundary.
pub const RunOutcome = union(enum) {
    ok: RunReport,
    err: RunFailure,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *RunOutcome, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .ok => |*report| report.deinit(allocator),
            .err => {},
        }
        self.* = undefined;
    }
};

/// Defines the allowed history view variants accepted by this workflow.
pub const HistoryView = enum {
    runs,
    flakes,
    failures,
};

/// Carries history request data across use case and port boundaries.
pub const HistoryRequest = struct {
    view: HistoryView,
    history_text: ?[]const u8 = null,
    path: []const u8 = history_path_default,
    limit: usize = 50,
};

/// Carries history run data across use case and port boundaries.
pub const HistoryRun = struct {
    raw_json: []const u8,
    ok: bool,
    failures: []HistoryFailure,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *HistoryRun, allocator: std.mem.Allocator) void {
        allocator.free(self.raw_json);
        for (self.failures) |*failure| failure.deinit(allocator);
        allocator.free(self.failures);
        self.* = undefined;
    }
};

/// Carries history failure data across use case and port boundaries.
pub const HistoryFailure = struct {
    fingerprint: []const u8,
    sample_json: []const u8,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *HistoryFailure, allocator: std.mem.Allocator) void {
        allocator.free(self.fingerprint);
        allocator.free(self.sample_json);
        self.* = undefined;
    }
};

/// Carries failure group data across use case and port boundaries.
pub const FailureGroup = struct {
    fingerprint: []const u8,
    count: usize,
    sample_json: []const u8,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *FailureGroup, allocator: std.mem.Allocator) void {
        allocator.free(self.fingerprint);
        allocator.free(self.sample_json);
        self.* = undefined;
    }
};

/// Carries history result data across use case and port boundaries.
pub const HistoryResult = struct {
    schema_version: i64 = 1,
    view: HistoryView,
    history_available: bool,
    /// The newest `limit` records of the source, oldest first.
    runs: []HistoryRun,
    /// Index in `runs` of the newest record of the source.
    last_run_index: ?usize = null,
    /// Index in `runs` of the newest passing run among them.
    last_good_index: ?usize = null,
    failure_groups: []FailureGroup,
    /// Records in the source, including those older than `runs`.
    total_runs: usize = 0,
    /// Lines or array items of the source that are not a JSON object; they
    /// are skipped.
    malformed_records: usize = 0,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *HistoryResult, allocator: std.mem.Allocator) void {
        for (self.runs) |*run_item| run_item.deinit(allocator);
        allocator.free(self.runs);
        for (self.failure_groups) |*group| group.deinit(allocator);
        allocator.free(self.failure_groups);
        self.* = undefined;
    }
};

/// Carries history failure result data across use case and port boundaries.
pub const HistoryFailureResult = struct {
    error_info: app_errors.AppError,
    err: ports.PortError,
    path: []const u8,
};

/// Represents history outcome alternatives carried across the workflow boundary.
pub const HistoryOutcome = union(enum) {
    ok: HistoryResult,
    err: HistoryFailureResult,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *HistoryOutcome, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .ok => |*result| result.deinit(allocator),
            .err => {},
        }
        self.* = undefined;
    }
};
