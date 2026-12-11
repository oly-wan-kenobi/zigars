//! Patch-session source mutation: preview, apply, and revert with rollback
//! history. Writes are gated on `apply=true`; every apply re-reads and
//! re-verifies each file against its expected preimage before touching it, and
//! all paths flow through the workspace store so they resolve under the
//! sandbox. Every target is reduced to its canonical workspace-relative path
//! first, and edit policy, duplicate detection, reads, and writes all use that
//! one spelling.
//!
//! An apply validates everything, archives the preimages, and appends its
//! history record before the first source write, then rolls the written files
//! back if a later write fails. Revert trusts nothing but that server-written
//! history: it re-checks the canonical path and edit policy of every recorded
//! file, reads preimages only from the session's own archive directory, and
//! verifies them against the recorded identity before restoring anything.
//!
//! The source writes of an apply or a revert are a critical section. The call
//! may be cancelled up to the first of them (the history append is the last
//! cancellable step of an apply); from then on every write, rollback, and
//! history marker goes through the store's `writeCommitted` and
//! `deleteCommitted`, so a cancelled call never stops halfway with some files
//! written and others not, and never cancels its own rollback.
const std = @import("std");

const app_context = @import("../../context.zig");
const ports = @import("../../ports.zig");
const path_policy = @import("../../../domain/editing/path_policy.zig");
const session_domain = @import("../../../domain/editing/patch_session.zig");
const syntax_guard = @import("../../../domain/editing/syntax_guard.zig");
const validation_usecase = @import("../validation/workflows.zig");

/// Schema version written into this module's structured payloads.
pub const schema_version: i64 = 1;
/// Workspace directory of the history file and the preimage archives.
pub const sessions_dir = session_domain.sessions_dir;
/// Server-side history file; the only place revert looks for session records.
pub const history_path_default = sessions_dir ++ "/history.jsonl";
/// Maximum session file bytes accepted by this workflow module.
pub const max_session_file_bytes: usize = 10 * 1024 * 1024;
/// Upper bound of the history file; the oldest lines are dropped to stay under
/// it, and a truncation marker then opens the file.
pub const history_max_bytes: usize = 8 * 1024 * 1024;
/// Longest accepted goal; a longer one is refused with `GoalTooLong`.
pub const max_goal_len = session_domain.max_goal_len;

/// `kind` of a history line that records one apply.
const record_kind = "zigars_patch_session_record";
/// `kind` of a history line that closes applies which were reverted or rolled back.
const revert_kind = "zigars_patch_session_revert_record";
/// `kind` of the first line of a history whose oldest lines were dropped.
const truncated_kind = "zigars_patch_session_history_truncated";

/// Path-policy type used to classify editable workspace paths.
pub const PathPolicy = path_policy.PathPolicy;
/// Preimage identity type used to verify replacement sessions.
pub const Identity = session_domain.Identity;
/// Preimage identity type used to verify replacement sessions.
pub const ExpectedPreimage = session_domain.ExpectedPreimage;
/// Longest accepted session id.
pub const max_session_id_len = session_domain.max_session_id_len;
/// Reports whether a session id is a single safe path component; every entry
/// point here refuses one that is not with `InvalidSessionId`.
pub const isValidSessionId = session_domain.isValidSessionId;
/// Outcome of the parse comparison between a file and its replacement.
pub const SyntaxCheck = syntax_guard.Check;

/// Carries replacement data across use case and port boundaries.
pub const Replacement = struct {
    file: []const u8,
    content: []const u8,
};

/// Carries create request data across use case and port boundaries.
pub const CreateRequest = struct {
    session_id: []const u8,
    goal: ?[]const u8 = null,
    paths: []const []const u8,
};

/// Carries session file state data across use case and port boundaries.
pub const SessionFileState = struct {
    file: []const u8,
    preimage_identity: Identity,
    policy: PathPolicy,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *SessionFileState, allocator: std.mem.Allocator) void {
        allocator.free(self.file);
        self.preimage_identity.deinit(allocator);
        self.* = undefined;
    }
};

/// Carries file failure data across use case and port boundaries.
pub const FileFailure = struct {
    file: []const u8,
    error_name: []const u8,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *FileFailure, allocator: std.mem.Allocator) void {
        allocator.free(self.file);
        self.* = undefined;
    }
};

/// Represents create file alternatives carried across the workflow boundary.
pub const CreateFile = union(enum) {
    ok: SessionFileState,
    err: FileFailure,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *CreateFile, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .ok => |*state| state.deinit(allocator),
            .err => |*failure| failure.deinit(allocator),
        }
        self.* = undefined;
    }
};

/// Carries create result data across use case and port boundaries.
pub const CreateResult = struct {
    session_id: []const u8,
    goal: ?[]const u8,
    safe_to_edit: bool,
    files: []CreateFile,
    expected_preimages: []ExpectedPreimage,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *CreateResult, allocator: std.mem.Allocator) void {
        allocator.free(self.session_id);
        if (self.goal) |goal| allocator.free(goal);
        for (self.files) |*file| file.deinit(allocator);
        allocator.free(self.files);
        freeExpectedPreimages(allocator, self.expected_preimages);
        self.* = undefined;
    }
};

/// Defines the allowed replacement operation variants accepted by this workflow.
pub const ReplacementOperation = enum {
    preview,
    apply,

    /// Returns the stable tool-kind string embedded in structured payloads for this operation.
    pub fn kind(self: ReplacementOperation) []const u8 {
        return switch (self) {
            .preview => "zigars_patch_session_preview",
            .apply => "zigars_patch_session_apply",
        };
    }
};

/// Carries replacement request data across use case and port boundaries.
pub const ReplacementRequest = struct {
    operation: ReplacementOperation,
    session_id: []const u8,
    goal: ?[]const u8 = null,
    replacements: []const Replacement,
    /// Optional caller-supplied preimage identities. When `apply` is set, each
    /// replacement's freshly read bytes must match the matching entry here or
    /// the apply is refused, so concurrently edited files are never overwritten.
    expected_preimages: []const ExpectedPreimage = &.{},
    /// Write gate: previews report intent only; writes happen exclusively when
    /// this is true and every file passes policy and expected-preimage checks.
    apply: bool,
};

/// Carries replacement file data across use case and port boundaries.
pub const ReplacementFile = struct {
    /// Canonical workspace-relative path of the target.
    file: []const u8,
    changed: bool,
    preimage_identity: Identity,
    updated_identity: Identity,
    policy: PathPolicy,
    expected_preimage_matched: bool,
    /// Whether the replacement still parses as well as the file did. The
    /// content is the caller's own, so this is reported and never refused.
    syntax: SyntaxCheck = .{ .status = .not_checked },
    diff: []const u8,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *ReplacementFile, allocator: std.mem.Allocator) void {
        allocator.free(self.file);
        self.preimage_identity.deinit(allocator);
        self.updated_identity.deinit(allocator);
        allocator.free(self.diff);
        self.* = undefined;
    }
};

/// Carries history file record data across use case and port boundaries.
pub const HistoryFileRecord = struct {
    file: []const u8,
    preimage_identity: Identity,
    updated_identity: Identity,
    preimage_content_path: ?[]const u8,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *HistoryFileRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.file);
        self.preimage_identity.deinit(allocator);
        self.updated_identity.deinit(allocator);
        if (self.preimage_content_path) |path| allocator.free(path);
        self.* = undefined;
    }

    /// Clones this value with caller-provided storage; allocation failures are propagated and partial copies are cleaned up.
    pub fn clone(self: HistoryFileRecord, allocator: std.mem.Allocator) !HistoryFileRecord {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const file = try allocator.dupe(u8, self.file);
        errdefer allocator.free(file);
        var preimage_identity = try self.preimage_identity.clone(allocator);
        errdefer preimage_identity.deinit(allocator);
        var updated_identity = try self.updated_identity.clone(allocator);
        errdefer updated_identity.deinit(allocator);
        const preimage_content_path = if (self.preimage_content_path) |path| try allocator.dupe(u8, path) else null;
        errdefer if (preimage_content_path) |path| allocator.free(path);
        return .{
            .file = file,
            .preimage_identity = preimage_identity,
            .updated_identity = updated_identity,
            .preimage_content_path = preimage_content_path,
        };
    }
};

/// One apply as recorded in the history file.
pub const SessionRecord = struct {
    session_id: []const u8,
    /// Number of this apply within its session, starting at 1. Preimages live
    /// under `<session>/apply-<seq>/`, so a repeated session id never
    /// overwrites the archive an earlier apply needs. 0 marks a record written
    /// before applies were numbered.
    apply_seq: u64 = 0,
    goal: ?[]const u8,
    recorded_unix_ms: i64,
    files: []HistoryFileRecord,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *SessionRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.session_id);
        if (self.goal) |goal| allocator.free(goal);
        for (self.files) |*file| file.deinit(allocator);
        allocator.free(self.files);
        self.* = undefined;
    }

    /// Clones this value with caller-provided storage; allocation failures are propagated and partial copies are cleaned up.
    pub fn clone(self: SessionRecord, allocator: std.mem.Allocator) !SessionRecord {
        const files = try allocator.alloc(HistoryFileRecord, self.files.len);
        var initialized: usize = 0;
        errdefer {
            for (files[0..initialized]) |*file| file.deinit(allocator);
            allocator.free(files);
        }
        for (self.files, files) |file, *slot| {
            slot.* = try file.clone(allocator);
            initialized += 1;
        }
        const session_id = try allocator.dupe(u8, self.session_id);
        errdefer allocator.free(session_id);
        const goal = if (self.goal) |text| try allocator.dupe(u8, text) else null;
        return .{
            .session_id = session_id,
            .apply_seq = self.apply_seq,
            .goal = goal,
            .recorded_unix_ms = self.recorded_unix_ms,
            .files = files,
        };
    }
};

/// Carries replacement result data across use case and port boundaries.
pub const ReplacementResult = struct {
    operation: ReplacementOperation,
    session_id: []const u8,
    goal: ?[]const u8,
    applied: bool,
    requires_apply: bool,
    safe_to_apply: bool,
    changed_file_count: usize,
    blocked: bool,
    files: []ReplacementFile,
    expected_preimages: []ExpectedPreimage,
    history_path: []const u8 = history_path_default,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *ReplacementResult, allocator: std.mem.Allocator) void {
        allocator.free(self.session_id);
        if (self.goal) |goal| allocator.free(goal);
        for (self.files) |*file| file.deinit(allocator);
        allocator.free(self.files);
        freeExpectedPreimages(allocator, self.expected_preimages);
        self.* = undefined;
    }
};

/// Carries revert request data across use case and port boundaries. The
/// session is looked up in the server-side history only; callers cannot
/// supply records of their own.
pub const RevertRequest = struct {
    session_id: []const u8,
    apply: bool = false,
};

/// What a revert does, or would do, to one file.
pub const RevertAction = enum {
    /// The file already holds the content the revert leads to.
    none,
    /// The file is rewritten from an archived preimage.
    restore,
    /// The session created the file, so reverting removes it.
    delete,

    /// Stable JSON spelling.
    pub fn text(self: RevertAction) []const u8 {
        return switch (self) {
            .none => "none",
            .restore => "restore",
            .delete => "delete",
        };
    }
};

/// Carries revert file data across use case and port boundaries.
pub const RevertFile = struct {
    file: []const u8,
    safe_to_revert: bool,
    current_matches_session_output: bool,
    /// Null when the record entry was refused before the file was read.
    current_identity: ?Identity,
    target_preimage_identity: Identity,
    /// Archive the restored bytes come from; null when nothing is restored.
    preimage_content_path: ?[]const u8,
    would_delete: bool,
    action: RevertAction,
    /// Static reason token when this file blocks the revert.
    blocked_reason: ?[]const u8 = null,
    diff: []const u8,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *RevertFile, allocator: std.mem.Allocator) void {
        allocator.free(self.file);
        if (self.current_identity) |*identity| identity.deinit(allocator);
        self.target_preimage_identity.deinit(allocator);
        if (self.preimage_content_path) |path| allocator.free(path);
        allocator.free(self.diff);
        self.* = undefined;
    }
};

/// Carries revert result data across use case and port boundaries.
pub const RevertResult = struct {
    session_id: []const u8,
    applied: bool,
    requires_apply: bool,
    safe_to_revert: bool,
    files: []RevertFile,
    /// Applies this result is about, newest first: the ones a revert undoes,
    /// or the newest apply alone when that one cannot be reverted.
    records: []SessionRecord,
    /// Older applies of the session that stay in place because one of their
    /// files can no longer be reverted safely.
    remaining_records: usize = 0,
    /// Static reason token for the first remaining apply, when there is one.
    remaining_reason: ?[]const u8 = null,
    /// File that keeps the first remaining apply in place.
    remaining_file: ?[]const u8 = null,
    /// The bounded history has dropped old lines and this session's earliest
    /// applies may have gone with them: reverting what is left may not get
    /// back to the content the session started from.
    history_truncated: bool = false,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *RevertResult, allocator: std.mem.Allocator) void {
        allocator.free(self.session_id);
        for (self.files) |*file| file.deinit(allocator);
        allocator.free(self.files);
        for (self.records) |*record| record.deinit(allocator);
        allocator.free(self.records);
        if (self.remaining_file) |file| allocator.free(file);
        self.* = undefined;
    }
};

/// Represents revert failure alternatives carried across the workflow boundary.
pub const RevertFailure = union(enum) {
    /// The server-side history holds no apply for the session id.
    not_found: Unrevertible,
    /// Every recorded apply of the session was already reverted or rolled back.
    already_reverted: Unrevertible,

    /// Whether the session's earliest applies may have been dropped from the
    /// bounded history (see `RevertResult.history_truncated`).
    pub fn historyTruncated(self: RevertFailure) bool {
        return switch (self) {
            inline else => |detail| detail.history_truncated,
        };
    }
};

/// What is known about a session revert has nothing to do for.
pub const Unrevertible = struct {
    /// See `RevertResult.history_truncated`.
    history_truncated: bool = false,
};

/// Represents revert outcome alternatives carried across the workflow boundary.
pub const RevertOutcome = union(enum) {
    ok: RevertResult,
    err: RevertFailure,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *RevertOutcome, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .ok => |*result| result.deinit(allocator),
            .err => {},
        }
        self.* = undefined;
    }
};

/// Classifies a workspace-relative path against the edit policy (generated,
/// cache, vendored, VCS metadata, etc.) so callers can refuse direct edits to
/// derived files. Pass the canonical path from `canonicalPath`; a raw caller
/// spelling such as `./vendor/x.zig` or a symlink would dodge the rules.
pub fn classifyPath(path: []const u8) PathPolicy {
    return path_policy.classify(path);
}

/// Resolves a caller path through the workspace sandbox and returns its
/// canonical workspace-relative form: symlinks, `.` and `..` are resolved, so
/// two spellings of one file compare equal and edit policy sees the real
/// target. The target need not exist. Caller owns the returned slice.
pub fn canonicalPath(allocator: std.mem.Allocator, context: app_context.EditingContext, path: []const u8, provenance: []const u8) ![]u8 {
    return canonicalPathIn(allocator, context.workspace_store, context.workspace.root, path, provenance);
}

/// `canonicalPath` for callers that hold a store and root rather than an editing context.
pub fn canonicalPathIn(allocator: std.mem.Allocator, store: ports.WorkspaceStore, root: []const u8, path: []const u8, provenance: []const u8) ![]u8 {
    const resolved = try store.resolve(allocator, .{ .path = path, .for_output = true, .provenance = provenance });
    defer resolved.deinit(allocator);
    return workspaceRelative(allocator, root, resolved.path);
}

/// Returns the workspace-relative form of the canonical absolute path
/// `absolute` as an allocator-owned slice, `.` for the root itself. The root
/// must be a whole-component prefix: `/repo-other/x` is not under `/repo`.
/// Anything else is `PathOutsideWorkspace`, never passed through unchanged.
/// Under a Windows-style root the comparison folds ASCII case and the result
/// uses `/`, which is what the edit policy rules are keyed on; on other roots
/// a backslash is an ordinary file name character and is left alone.
pub fn workspaceRelative(allocator: std.mem.Allocator, root: []const u8, absolute: []const u8) error{ OutOfMemory, PathOutsideWorkspace }![]u8 {
    const windows = isWindowsStyleRoot(root);
    const base = std.mem.trimEnd(u8, root, if (windows) "/\\" else "/");
    if (absolute.len < base.len) return error.PathOutsideWorkspace;
    const head = absolute[0..base.len];
    const same = std.mem.eql(u8, head, base) or (windows and std.ascii.eqlIgnoreCase(head, base));
    if (!same) return error.PathOutsideWorkspace;
    var rest = absolute[base.len..];
    if (rest.len > 0 and !isSeparator(rest[0], windows)) return error.PathOutsideWorkspace;
    while (rest.len > 0 and isSeparator(rest[0], windows)) rest = rest[1..];
    if (rest.len == 0) return allocator.dupe(u8, ".");
    const owned = try allocator.dupe(u8, rest);
    if (windows) std.mem.replaceScalar(u8, owned, '\\', '/');
    return owned;
}

/// True for a drive-letter (`C:\repo`) or UNC (`\\host\share`) root.
fn isWindowsStyleRoot(root: []const u8) bool {
    if (root.len >= 2 and root[1] == ':' and std.ascii.isAlphabetic(root[0])) return true;
    return std.mem.startsWith(u8, root, "\\\\");
}

/// True when `ch` separates path components under the given root style.
fn isSeparator(ch: u8, windows: bool) bool {
    return ch == '/' or (windows and ch == '\\');
}

/// Opens a session: snapshots each requested path and records its preimage
/// identity so later applies can detect drift. `safe_to_edit` is false if any
/// path is unreadable, outside the workspace, or blocked by edit policy.
/// Never writes the workspace. Files are reported under their canonical
/// workspace-relative path. Caller owns the returned result and must deinit it.
pub fn create(allocator: std.mem.Allocator, context: app_context.EditingContext, request: CreateRequest) !CreateResult {
    if (!session_domain.isValidSessionId(request.session_id)) return error.InvalidSessionId;

    var files = std.ArrayList(CreateFile).empty;
    errdefer {
        for (files.items) |*file| file.deinit(allocator);
        files.deinit(allocator);
    }
    var expected = std.ArrayList(ExpectedPreimage).empty;
    errdefer {
        freeExpectedPreimageItems(allocator, expected.items);
        expected.deinit(allocator);
    }

    var safe = true;
    for (request.paths) |path| {
        const canonical = canonicalPath(allocator, context, path, "patch_session_resolve") catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                safe = false;
                try files.ensureUnusedCapacity(allocator, 1);
                files.appendAssumeCapacity(try createFileError(allocator, path, @errorName(err)));
                continue;
            },
        };
        defer allocator.free(canonical);

        var snapshot = readSnapshot(allocator, context, canonical) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                safe = false;
                try files.ensureUnusedCapacity(allocator, 1);
                files.appendAssumeCapacity(try createFileError(allocator, canonical, @errorName(err)));
                continue;
            },
        };
        defer snapshot.deinit(allocator);

        const policy = classifyPath(canonical);
        if (!policy.direct_edit_allowed) safe = false;
        var preimage = try session_domain.identityFromBytes(allocator, snapshot.exists, snapshot.bytes);
        defer preimage.deinit(allocator);
        try expected.ensureUnusedCapacity(allocator, 1);
        expected.appendAssumeCapacity(try expectedPreimageFromIdentity(allocator, canonical, preimage));

        try files.ensureUnusedCapacity(allocator, 1);
        files.appendAssumeCapacity(try createFileOk(allocator, canonical, preimage, policy));
    }

    const owned_files = try files.toOwnedSlice(allocator);
    errdefer {
        for (owned_files) |*file| file.deinit(allocator);
        allocator.free(owned_files);
    }
    const owned_expected = try expected.toOwnedSlice(allocator);
    errdefer freeExpectedPreimages(allocator, owned_expected);
    const session_id = try allocator.dupe(u8, request.session_id);
    errdefer allocator.free(session_id);
    const goal = if (request.goal) |text| try allocator.dupe(u8, text) else null;
    return .{
        .session_id = session_id,
        .goal = goal,
        .safe_to_edit = safe,
        .files = owned_files,
        .expected_preimages = owned_expected,
    };
}

/// One replacement while a session is being planned. Slices live in the
/// call's arena, except `content`, which the request owns.
const Target = struct {
    /// Canonical workspace-relative path.
    file: []const u8,
    content: []const u8,
    policy: PathPolicy,
    preimage: Identity = .{ .exists = false, .bytes = 0 },
    updated: Identity = .{ .exists = false, .bytes = 0 },
    changed: bool = false,
    expected_ok: bool = false,
    syntax: SyntaxCheck = .{ .status = .not_checked },
    diff: []const u8 = "",
    /// Bytes the apply pass re-read and verified: what gets archived, and
    /// what a rollback writes back.
    fresh_exists: bool = false,
    fresh_bytes: []const u8 = "",
    archive_path: ?[]const u8 = null,
};

/// Previews or applies a replacement session while preserving preimage
/// evidence. An apply validates every file, archives the preimages, and
/// appends the history record before the first source write; if a source
/// write then fails, the files already written are restored and the record is
/// closed, so the workspace is left as it was. `PatchSessionPartiallyApplied`
/// means that restore itself failed: the record stays open and
/// `zigars_patch_session_revert` finishes the job.
pub fn replacementSession(allocator: std.mem.Allocator, context: app_context.EditingContext, request: ReplacementRequest) !ReplacementResult {
    if (!session_domain.isValidSessionId(request.session_id)) return error.InvalidSessionId;
    if (request.goal) |goal| if (goal.len > max_goal_len) return error.GoalTooLong;

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Resolve every target before reading anything. Two edits that reach the
    // same file under different spellings (`src/a.zig`, `./src/a.zig`, a
    // symlink) would let the second read the first's output, drop the earlier
    // edit, and record an intermediate preimage that revert cannot undo.
    const targets = try arena.alloc(Target, request.replacements.len);
    for (request.replacements, targets) |replacement, *target| {
        const file = try canonicalPath(arena, context, replacement.file, "patch_session_resolve");
        target.* = .{ .file = file, .content = replacement.content, .policy = classifyPath(file) };
    }
    for (targets, 0..) |target, index| {
        for (targets[index + 1 ..]) |other| {
            if (std.mem.eql(u8, target.file, other.file)) return error.DuplicateEditTarget;
        }
    }

    const expected_canonical = try arena.alloc(?[]const u8, request.expected_preimages.len);
    @memset(expected_canonical, null);

    // First pass builds preview metadata and preimage identities without mutating the workspace.
    var safe = true;
    for (targets) |*target| {
        var snapshot = try readSnapshot(allocator, context, target.file);
        defer snapshot.deinit(allocator);
        target.preimage = try session_domain.identityFromBytes(arena, snapshot.exists, snapshot.bytes);
        target.updated = try session_domain.identityFromBytes(arena, true, target.content);
        target.changed = !snapshot.exists or !std.mem.eql(u8, snapshot.bytes, target.content);
        target.expected_ok = !request.apply or try expectedMatches(arena, context, request.expected_preimages, expected_canonical, target.file, target.preimage);
        if (!target.policy.direct_edit_allowed or !target.expected_ok) safe = false;
        target.syntax = try syntax_guard.checkRewrite(allocator, target.file, snapshot.bytes, target.content);
        target.diff = try session_domain.unifiedDiff(arena, target.file, snapshot.bytes, target.content);
    }

    if (!request.apply) return buildReplacementResult(allocator, request, targets, false, true, safe, false);
    // Unsafe apply requests return the preview and write nothing, history included.
    if (!safe) return buildReplacementResult(allocator, request, targets, false, false, false, true);

    // Re-read every file once and hold the fresh bytes, so the apply archives
    // and replaces exactly what it verified. A file that changed since the
    // preview read aborts the whole apply before any write.
    for (targets) |*target| {
        const fresh = try readSnapshot(arena, context, target.file);
        const fresh_identity = try session_domain.identityFromBytes(arena, fresh.exists, fresh.bytes);
        if (!try expectedMatches(arena, context, request.expected_preimages, expected_canonical, target.file, fresh_identity)) {
            target.expected_ok = false;
            return buildReplacementResult(allocator, request, targets, false, false, false, true);
        }
        target.preimage = fresh_identity;
        target.fresh_exists = fresh.exists;
        target.fresh_bytes = fresh.bytes;
        target.changed = !fresh.exists or !std.mem.eql(u8, fresh.bytes, target.content);
    }

    // Everything the write phase needs is prepared up front, so no lookup,
    // clock read, or allocation can fail once the workspace starts to change.
    const history = try readHistory(arena, context);
    const apply_seq = try freshApplySeq(arena, context, history, request.session_id);
    const now = try context.clock_and_ids.now();
    const record_files = try arena.alloc(HistoryFileRecord, targets.len);
    for (targets, record_files, 0..) |*target, *record_file, index| {
        if (target.changed) target.archive_path = try session_domain.preimageArchivePath(arena, request.session_id, apply_seq, index, target.file);
        record_file.* = .{
            .file = target.file,
            .preimage_identity = target.preimage,
            .updated_identity = target.updated,
            .preimage_content_path = target.archive_path,
        };
    }
    const record_line = try recordJsonLine(arena, .{
        .session_id = request.session_id,
        .apply_seq = apply_seq,
        .goal = request.goal,
        .recorded_unix_ms = now.unix_ms,
        .files = record_files,
    });
    const rollback_line = try revertMarkerJsonLine(arena, request.session_id, &.{apply_seq}, "apply_rolled_back", now.unix_ms);
    const history_applied = try composeHistory(arena, history, &.{record_line}, now.unix_ms);
    const history_rolled_back = try composeHistory(arena, history, &.{ record_line, rollback_line }, now.unix_ms);
    var result = try buildReplacementResult(allocator, request, targets, true, false, true, false);
    errdefer result.deinit(allocator);

    // Archive, then history, then source: from the first source write on, the
    // server-side record and every preimage it names already exist. Archives
    // are copies of source, so they are readable by their owner only.
    for (targets) |target| {
        const archive_path = target.archive_path orelse continue;
        _ = try context.workspace_store.write(.{
            .path = archive_path,
            .bytes = target.fresh_bytes,
            .provenance = "patch_session_preimage",
            .owner_only = true,
        });
    }
    // The last step a cancelled call stops at: after it, the source writes
    // run to the end, or roll back, whatever the cancellation token says.
    _ = try context.workspace_store.write(.{
        .path = history_path_default,
        .bytes = history_applied,
        .provenance = "patch_session_history_append",
    });
    for (targets, 0..) |target, index| {
        if (!target.changed) continue;
        _ = context.workspace_store.writeCommitted(.{
            .path = target.file,
            .bytes = target.content,
            .provenance = "patch_session_apply",
            .intent = .source_mutation,
        }) catch |err| {
            if (!rollbackTargets(context, targets[0..index])) return error.PatchSessionPartiallyApplied;
            // The files are back to their preimages. Closing the record is
            // best effort: left open, a later revert finds nothing to undo
            // and closes it then.
            _ = context.workspace_store.writeCommitted(.{
                .path = history_path_default,
                .bytes = history_rolled_back,
                .provenance = "patch_session_history_append",
            }) catch {};
            return err;
        };
    }
    return result;
}

/// Restores the targets an interrupted apply already wrote, newest first.
/// Returns false when any of them could not be put back.
fn rollbackTargets(context: app_context.EditingContext, written: []const Target) bool {
    var restored = true;
    var index = written.len;
    while (index > 0) {
        index -= 1;
        const target = written[index];
        if (!target.changed) continue;
        if (!restoreFile(context, target.file, target.fresh_exists, target.fresh_bytes)) restored = false;
    }
    return restored;
}

/// Puts one file back to the state captured before a failed apply or revert:
/// rewrites the captured bytes, or removes a file that did not exist then.
/// Part of the critical section, so a cancelled call still restores.
fn restoreFile(context: app_context.EditingContext, file: []const u8, existed: bool, bytes: []const u8) bool {
    if (existed) {
        _ = context.workspace_store.writeCommitted(.{
            .path = file,
            .bytes = bytes,
            .provenance = "patch_session_rollback",
            .intent = .source_mutation,
        }) catch return false;
    } else {
        _ = context.workspace_store.deleteCommitted(.{
            .path = file,
            .missing_ok = true,
            .provenance = "patch_session_rollback_delete",
        }) catch return false;
    }
    return true;
}

/// Reports whether the expected-preimage set vouches for `actual` as the
/// current state of the canonical path `file`. Entries normally carry the
/// canonical path already, since that is what create and preview report; an
/// entry spelled differently is canonicalized once, on demand, and compared
/// again. An entry that cannot be resolved matches nothing.
fn expectedMatches(
    arena: std.mem.Allocator,
    context: app_context.EditingContext,
    expected: []const ExpectedPreimage,
    canonical_cache: []?[]const u8,
    file: []const u8,
    actual: Identity,
) !bool {
    for (expected) |item| {
        if (std.mem.eql(u8, item.file, file)) return item.identity.matches(actual);
    }
    for (expected, canonical_cache) |item, *cached| {
        if (cached.* == null) {
            cached.* = canonicalPath(arena, context, item.file, "patch_session_expected_preimage") catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => "",
            };
        }
        if (std.mem.eql(u8, cached.*.?, file)) return item.identity.matches(actual);
    }
    return false;
}

/// State of one file while a revert is planned.
const RevertState = struct {
    file: []const u8,
    current_exists: bool,
    current_bytes: []const u8,
    current_identity: Identity,
    /// Content the file would hold once the applies accepted so far are undone.
    planned_identity: Identity,
    planned_bytes: []const u8,
    /// Archive `planned_bytes` came from, when a restore is planned.
    archive_path: ?[]const u8 = null,
    /// Output identity recorded by the newest apply that lists the file.
    session_output: Identity,
    /// Set once an apply that lists the file has been accepted for revert.
    covered: bool = false,

    /// What the accepted applies amount to for this file.
    fn action(self: RevertState) RevertAction {
        if (self.planned_identity.matches(self.current_identity)) return .none;
        return if (self.planned_identity.exists) .restore else .delete;
    }
};

/// Content one recorded file change is undone to.
const RevertStep = struct {
    identity: Identity,
    bytes: []const u8,
    archive_path: ?[]const u8,
};

/// Verdict on one file entry of one recorded apply.
const RevertEntry = struct {
    record_file: HistoryFileRecord,
    blocked_reason: ?[]const u8 = null,
    state_index: ?usize = null,
    step: ?RevertStep = null,
};

/// Reverts a session's recorded applies back to their archived preimages,
/// newest first. Previews unless `request.apply` is set. Only the server-side
/// history is consulted, and every recorded file is checked again before
/// anything is written: its path must still be the canonical path of an
/// editable source file, its current content must be what the apply produced
/// (so a revert never clobbers later edits), and its archived preimage must
/// lie in the session's archive directory and match the recorded size and
/// hash. A file is deleted only when the record shows the session created it.
///
/// A session applied several times is undone as a stack. The walk stops at the
/// first apply that can no longer be reverted; if that is the newest one the
/// revert is unsafe and nothing is written, otherwise the newer applies are
/// reverted and the rest is reported as remaining.
///
/// Returns `.err = .not_found` when history has no apply for the session id
/// and `.err = .already_reverted` when all of them are already closed. Caller
/// owns the outcome and must deinit it.
pub fn revert(allocator: std.mem.Allocator, context: app_context.EditingContext, request: RevertRequest) !RevertOutcome {
    if (!session_domain.isValidSessionId(request.session_id)) return error.InvalidSessionId;

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const history = try readHistory(arena, context);
    const session = try parseSessionHistory(arena, history, request.session_id);
    const truncated = sessionMayBeTruncated(history, session);
    if (session.open.len == 0) {
        const detail: Unrevertible = .{ .history_truncated = truncated };
        return .{ .err = if (session.closed_count > 0) .{ .already_reverted = detail } else .{ .not_found = detail } };
    }

    // Plan newest to oldest. Nothing is written until the plan is complete,
    // so a preview and an apply reach the same verdict from the same checks.
    var states = std.ArrayList(RevertState).empty;
    var covered_count: usize = 0;
    var newest_entries: []const RevertEntry = &.{};
    var remaining_reason: ?[]const u8 = null;
    var remaining_file: ?[]const u8 = null;
    while (covered_count < session.open.len) {
        const record = session.open[session.open.len - 1 - covered_count];
        const entries = try planRecord(arena, context, &states, request.session_id, record);
        if (covered_count == 0) newest_entries = entries;
        if (firstBlockedEntry(entries)) |blocked| {
            remaining_reason = blocked.blocked_reason;
            remaining_file = blocked.record_file.file;
            break;
        }
        for (entries) |entry| {
            const state = &states.items[entry.state_index.?];
            state.covered = true;
            if (entry.step) |step| {
                state.planned_identity = step.identity;
                state.planned_bytes = step.bytes;
                state.archive_path = step.archive_path;
            }
        }
        covered_count += 1;
    }

    const safe = covered_count > 0;
    const applied = request.apply and safe;
    var result = try buildRevertResult(allocator, request, session.open, covered_count, states.items, newest_entries, applied, remaining_reason, remaining_file);
    errdefer result.deinit(allocator);
    result.history_truncated = truncated;
    if (!applied) return .{ .ok = result };

    const now = try context.clock_and_ids.now();
    const closed = try arena.alloc(u64, covered_count);
    for (closed, 0..) |*seq, index| seq.* = session.open[session.open.len - 1 - index].apply_seq;
    const marker_line = try revertMarkerJsonLine(arena, request.session_id, closed, "revert", now.unix_ms);
    const history_reverted = try composeHistory(arena, history, &.{marker_line}, now.unix_ms);

    // A cancelled call stops here. Past this point the revert, or its
    // rollback, runs to the end through the committed store calls.
    try context.workspace_store.checkCancelled();
    for (states.items, 0..) |state, index| {
        if (!state.covered) continue;
        applyRevertState(context, state) catch |err| {
            if (!rollbackRevert(context, states.items[0..index])) return error.PatchSessionPartiallyReverted;
            return err;
        };
    }
    // The files are reverted. If closing the records fails they stay open,
    // and the next revert finds every file at its preimage and closes them.
    _ = try context.workspace_store.writeCommitted(.{
        .path = history_path_default,
        .bytes = history_reverted,
        .provenance = "patch_session_history_append",
    });
    return .{ .ok = result };
}

/// Checks every file entry of one recorded apply against the plan so far and
/// works out what undoing it takes. Read-only. An entry that cannot be
/// reverted gets a `blocked_reason`; the caller accepts the record only when
/// no entry has one.
fn planRecord(
    arena: std.mem.Allocator,
    context: app_context.EditingContext,
    states: *std.ArrayList(RevertState),
    session_id: []const u8,
    record: SessionRecord,
) ![]RevertEntry {
    const entries = try arena.alloc(RevertEntry, record.files.len);
    for (record.files, entries, 0..) |record_file, *entry, index| {
        entry.* = .{ .record_file = record_file };
        entry.blocked_reason = try planRecordFile(arena, context, states, session_id, record, index, entry);
    }
    return entries;
}

/// Plans one file entry; returns the reason it blocks the revert, or null.
fn planRecordFile(
    arena: std.mem.Allocator,
    context: app_context.EditingContext,
    states: *std.ArrayList(RevertState),
    session_id: []const u8,
    record: SessionRecord,
    index: usize,
    entry: *RevertEntry,
) !?[]const u8 {
    const record_file = record.files[index];
    for (record.files[0..index]) |earlier| {
        if (std.mem.eql(u8, earlier.file, record_file.file)) return "duplicate_record_file";
    }
    // Apply records canonical paths. A recorded path that is not, or no
    // longer, canonical (a symlink planted since, a hand-written record)
    // names some other file and is refused before it is read.
    const canonical = canonicalPath(arena, context, record_file.file, "patch_session_revert_resolve") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return "path_unresolvable",
    };
    if (!std.mem.eql(u8, canonical, record_file.file)) return "path_not_canonical";
    if (!classifyPath(canonical).direct_edit_allowed) return "edit_policy_blocked";

    const state_index = try revertStateIndex(arena, context, states, record_file);
    entry.state_index = state_index;
    const state = states.items[state_index];

    // A file the apply listed but did not change needs no undoing.
    if (record_file.preimage_identity.matches(record_file.updated_identity)) return null;
    // Already at this apply's preimage: an interrupted revert or rollback, or
    // a manual restore, got here first.
    if (!state.planned_identity.matches(record_file.updated_identity)) {
        return if (state.planned_identity.matches(record_file.preimage_identity)) null else "current_content_differs";
    }
    if (!record_file.preimage_identity.exists) {
        entry.step = .{ .identity = .{ .exists = false, .bytes = 0 }, .bytes = "", .archive_path = null };
        return null;
    }

    // The archive location follows from the session id, the apply number, and
    // the file. It is recomputed, never taken from the record, so preimage
    // bytes can only come from the session's own archive directory. Records
    // written before archive directories were keyed by the exact id name the
    // earlier layout, which is recomputed the same way.
    const recorded_path = record_file.preimage_content_path orelse return "archive_path_mismatch";
    var archive_path = try session_domain.preimageArchivePath(arena, session_id, record.apply_seq, index, record_file.file);
    if (!std.mem.eql(u8, recorded_path, archive_path)) {
        archive_path = try session_domain.unhashedPreimageArchivePath(arena, session_id, record.apply_seq, index, record_file.file);
        if (!std.mem.eql(u8, recorded_path, archive_path)) return "archive_path_mismatch";
    }
    const archive = context.workspace_store.read(arena, .{
        .path = archive_path,
        .max_bytes = max_session_file_bytes,
        .provenance = "patch_session_revert_preimage",
    }) catch |err| switch (err) {
        error.FileNotFound, error.NotFound => return "archive_missing",
        else => return err,
    };
    const archive_identity = try session_domain.identityFromBytes(arena, true, archive.bytes);
    if (!archive_identity.matches(record_file.preimage_identity)) return "archive_mismatch";
    entry.step = .{ .identity = archive_identity, .bytes = archive.bytes, .archive_path = archive_path };
    return null;
}

/// Returns the plan state for a recorded file, reading its current content the first time it is seen.
fn revertStateIndex(
    arena: std.mem.Allocator,
    context: app_context.EditingContext,
    states: *std.ArrayList(RevertState),
    record_file: HistoryFileRecord,
) !usize {
    for (states.items, 0..) |state, index| {
        if (std.mem.eql(u8, state.file, record_file.file)) return index;
    }
    const snapshot = try readSnapshot(arena, context, record_file.file);
    const identity = try session_domain.identityFromBytes(arena, snapshot.exists, snapshot.bytes);
    try states.append(arena, .{
        .file = record_file.file,
        .current_exists = snapshot.exists,
        .current_bytes = snapshot.bytes,
        .current_identity = identity,
        .planned_identity = identity,
        .planned_bytes = snapshot.bytes,
        .session_output = record_file.updated_identity,
    });
    return states.items.len - 1;
}

/// Returns the first entry that blocks its record from being reverted.
fn firstBlockedEntry(entries: []const RevertEntry) ?RevertEntry {
    for (entries) |entry| {
        if (entry.blocked_reason != null) return entry;
    }
    return null;
}

/// Carries out the planned action for one file. All IO goes through the
/// workspace store, so the path stays inside the sandbox; it is part of the
/// revert's critical section, so the committed store calls are used.
fn applyRevertState(context: app_context.EditingContext, state: RevertState) !void {
    switch (state.action()) {
        .none => {},
        .restore => _ = try context.workspace_store.writeCommitted(.{
            .path = state.file,
            .bytes = state.planned_bytes,
            .provenance = "patch_session_revert",
            .intent = .source_mutation,
        }),
        // The record shows the session created this file; missing_ok keeps the
        // revert idempotent if it disappears between the check and here.
        .delete => _ = try context.workspace_store.deleteCommitted(.{
            .path = state.file,
            .missing_ok = true,
            .provenance = "patch_session_revert_delete",
        }),
    }
}

/// Puts the files an interrupted revert already changed back to their
/// pre-revert content, newest first. Returns false when one could not be.
fn rollbackRevert(context: app_context.EditingContext, changed: []const RevertState) bool {
    var restored = true;
    var index = changed.len;
    while (index > 0) {
        index -= 1;
        const state = changed[index];
        if (!state.covered or state.action() == .none) continue;
        if (!restoreFile(context, state.file, state.current_exists, state.current_bytes)) restored = false;
    }
    return restored;
}

/// Delegates to the validation workflow; exposed here so MCP adapters that
/// already depend on patch_sessions don't need a separate import. Caller owns
/// the returned outcome and must deinit it.
pub fn validate(
    allocator: std.mem.Allocator,
    context: app_context.ValidationContext,
    request: validation_usecase.RunRequest,
) !validation_usecase.RunOutcome {
    return validation_usecase.run(allocator, context, request);
}

/// Assembles the caller-owned ReplacementResult from the planned targets.
/// `changed_file_count` counts the targets whose content differs.
fn buildReplacementResult(
    allocator: std.mem.Allocator,
    request: ReplacementRequest,
    targets: []const Target,
    applied: bool,
    requires_apply: bool,
    safe: bool,
    blocked: bool,
) !ReplacementResult {
    var files = try std.ArrayList(ReplacementFile).initCapacity(allocator, targets.len);
    errdefer {
        for (files.items) |*file| file.deinit(allocator);
        files.deinit(allocator);
    }
    var expected = try std.ArrayList(ExpectedPreimage).initCapacity(allocator, targets.len);
    errdefer {
        freeExpectedPreimageItems(allocator, expected.items);
        expected.deinit(allocator);
    }
    var changed_count: usize = 0;
    for (targets) |target| {
        if (target.changed) changed_count += 1;
        files.appendAssumeCapacity(try replacementFileFromTarget(allocator, target));
        expected.appendAssumeCapacity(try expectedPreimageFromIdentity(allocator, target.file, target.preimage));
    }

    const owned_files = try files.toOwnedSlice(allocator);
    errdefer {
        for (owned_files) |*file| file.deinit(allocator);
        allocator.free(owned_files);
    }
    const owned_expected = try expected.toOwnedSlice(allocator);
    errdefer freeExpectedPreimages(allocator, owned_expected);
    const session_id = try allocator.dupe(u8, request.session_id);
    errdefer allocator.free(session_id);
    const goal = if (request.goal) |text| try allocator.dupe(u8, text) else null;
    return .{
        .operation = request.operation,
        .session_id = session_id,
        .goal = goal,
        .applied = applied,
        .requires_apply = requires_apply,
        .safe_to_apply = safe,
        .changed_file_count = changed_count,
        .blocked = blocked,
        .files = owned_files,
        .expected_preimages = owned_expected,
    };
}

/// Allocates an owned copy of `file` and clones `preimage` into a `.ok` CreateFile.
fn createFileOk(allocator: std.mem.Allocator, file: []const u8, preimage: Identity, policy: PathPolicy) !CreateFile {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const owned_file = try allocator.dupe(u8, file);
    errdefer allocator.free(owned_file);
    var owned_identity = try preimage.clone(allocator);
    errdefer owned_identity.deinit(allocator);
    return .{ .ok = .{
        .file = owned_file,
        .preimage_identity = owned_identity,
        .policy = policy,
    } };
}

/// Allocates an owned copy of `file` and wraps the error name into a `.err` CreateFile.
/// `error_name` is borrowed; its lifetime must exceed the returned value's use.
fn createFileError(allocator: std.mem.Allocator, file: []const u8, error_name: []const u8) !CreateFile {
    const owned_file = try allocator.dupe(u8, file);
    errdefer allocator.free(owned_file);
    return .{ .err = .{
        .file = owned_file,
        .error_name = error_name,
    } };
}

/// Copies one planned target into a caller-owned ReplacementFile.
fn replacementFileFromTarget(allocator: std.mem.Allocator, target: Target) !ReplacementFile {
    const owned_file = try allocator.dupe(u8, target.file);
    errdefer allocator.free(owned_file);
    var owned_preimage = try target.preimage.clone(allocator);
    errdefer owned_preimage.deinit(allocator);
    var owned_updated = try target.updated.clone(allocator);
    errdefer owned_updated.deinit(allocator);
    const owned_diff = try allocator.dupe(u8, target.diff);
    return .{
        .file = owned_file,
        .changed = target.changed,
        .preimage_identity = owned_preimage,
        .updated_identity = owned_updated,
        .policy = target.policy,
        .expected_preimage_matched = target.expected_ok,
        .syntax = target.syntax,
        .diff = owned_diff,
    };
}

/// Assembles the caller-owned RevertResult. With accepted applies it reports
/// one entry per file they touch; with none it reports the newest apply's
/// entries so the caller sees which file blocks the revert and why.
fn buildRevertResult(
    allocator: std.mem.Allocator,
    request: RevertRequest,
    open: []const SessionRecord,
    covered_count: usize,
    states: []const RevertState,
    newest_entries: []const RevertEntry,
    applied: bool,
    remaining_reason: ?[]const u8,
    remaining_file: ?[]const u8,
) !RevertResult {
    var files = std.ArrayList(RevertFile).empty;
    errdefer {
        for (files.items) |*file| file.deinit(allocator);
        files.deinit(allocator);
    }
    if (covered_count > 0) {
        for (states) |state| {
            if (!state.covered) continue;
            try files.ensureUnusedCapacity(allocator, 1);
            files.appendAssumeCapacity(try revertFileFromState(allocator, state));
        }
    } else {
        for (newest_entries) |entry| {
            try files.ensureUnusedCapacity(allocator, 1);
            files.appendAssumeCapacity(try revertFileFromEntry(allocator, states, entry));
        }
    }

    const reported = @max(covered_count, 1);
    const records = try allocator.alloc(SessionRecord, reported);
    var initialized: usize = 0;
    errdefer {
        for (records[0..initialized]) |*record| record.deinit(allocator);
        allocator.free(records);
    }
    for (records, 0..) |*record, index| {
        record.* = try open[open.len - 1 - index].clone(allocator);
        initialized += 1;
    }

    const remaining = open.len - covered_count;
    const owned_remaining_file = if (remaining > 0) if (remaining_file) |file| try allocator.dupe(u8, file) else null else null;
    errdefer if (owned_remaining_file) |file| allocator.free(file);
    const session_id = try allocator.dupe(u8, request.session_id);
    errdefer allocator.free(session_id);
    const owned_files = try files.toOwnedSlice(allocator);
    return .{
        .session_id = session_id,
        .applied = applied,
        .requires_apply = !request.apply,
        .safe_to_revert = covered_count > 0,
        .files = owned_files,
        .records = records,
        .remaining_records = remaining,
        .remaining_reason = if (remaining > 0) remaining_reason else null,
        .remaining_file = owned_remaining_file,
    };
}

/// Reports one file the accepted applies touch.
fn revertFileFromState(allocator: std.mem.Allocator, state: RevertState) !RevertFile {
    const action = state.action();
    const file = try allocator.dupe(u8, state.file);
    errdefer allocator.free(file);
    var current_identity = try state.current_identity.clone(allocator);
    errdefer current_identity.deinit(allocator);
    var target_identity = try state.planned_identity.clone(allocator);
    errdefer target_identity.deinit(allocator);
    const archive_path = if (action == .restore) if (state.archive_path) |path| try allocator.dupe(u8, path) else null else null;
    errdefer if (archive_path) |path| allocator.free(path);
    const diff = try session_domain.unifiedDiff(allocator, state.file, state.current_bytes, state.planned_bytes);
    return .{
        .file = file,
        .safe_to_revert = true,
        .current_matches_session_output = state.current_exists and state.session_output.matches(state.current_identity),
        .current_identity = current_identity,
        .target_preimage_identity = target_identity,
        .preimage_content_path = archive_path,
        .would_delete = action == .delete,
        .action = action,
        .diff = diff,
    };
}

/// Reports one file entry of an apply that cannot be reverted as a whole.
fn revertFileFromEntry(allocator: std.mem.Allocator, states: []const RevertState, entry: RevertEntry) !RevertFile {
    const record_file = entry.record_file;
    const state: ?RevertState = if (entry.state_index) |index| states[index] else null;
    const file = try allocator.dupe(u8, record_file.file);
    errdefer allocator.free(file);
    var current_identity: ?Identity = if (state) |known| try known.current_identity.clone(allocator) else null;
    errdefer if (current_identity) |*identity| identity.deinit(allocator);
    var target_identity = try (if (entry.step) |step| step.identity else record_file.preimage_identity).clone(allocator);
    errdefer target_identity.deinit(allocator);
    const recorded_path = if (entry.step) |step| step.archive_path else record_file.preimage_content_path;
    const archive_path = if (recorded_path) |path| try allocator.dupe(u8, path) else null;
    errdefer if (archive_path) |path| allocator.free(path);
    const action: RevertAction = if (entry.step) |step| (if (step.identity.exists) .restore else .delete) else .none;
    const diff = if (state != null and entry.step != null)
        try session_domain.unifiedDiff(allocator, record_file.file, state.?.current_bytes, entry.step.?.bytes)
    else
        try allocator.dupe(u8, "");
    return .{
        .file = file,
        .safe_to_revert = entry.blocked_reason == null,
        .current_matches_session_output = if (state) |known| known.current_exists and record_file.updated_identity.matches(known.current_identity) else false,
        .current_identity = current_identity,
        .target_preimage_identity = target_identity,
        .preimage_content_path = archive_path,
        .would_delete = action == .delete,
        .action = action,
        .blocked_reason = entry.blocked_reason,
        .diff = diff,
    };
}

/// Carries file snapshot data across use case and port boundaries.
const FileSnapshot = struct {
    file: []const u8,
    bytes: []const u8,
    exists: bool,
    read_result: ?ports.WorkspaceReadResult = null,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    fn deinit(self: *FileSnapshot, allocator: std.mem.Allocator) void {
        if (self.read_result) |result| result.deinit(allocator);
        self.* = undefined;
    }
};

/// Reads the file at a canonical workspace-relative path; a missing file is
/// an empty snapshot with `exists = false`.
fn readSnapshot(allocator: std.mem.Allocator, context: app_context.EditingContext, path: []const u8) !FileSnapshot {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const result = context.workspace_store.read(allocator, .{
        .path = path,
        .max_bytes = max_session_file_bytes,
        .provenance = "patch_session_snapshot",
    }) catch |err| switch (err) {
        error.FileNotFound, error.NotFound => return .{
            .file = path,
            .bytes = "",
            .exists = false,
            .read_result = null,
        },
        else => return err,
    };
    return .{
        .file = path,
        .bytes = result.bytes,
        .exists = true,
        .read_result = result,
    };
}

/// Builds preimage identity metadata for the requested workspace path.
fn expectedPreimageFromIdentity(allocator: std.mem.Allocator, file: []const u8, identity: Identity) !ExpectedPreimage {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const owned_file = try allocator.dupe(u8, file);
    errdefer allocator.free(owned_file);
    var owned_identity = try identity.clone(allocator);
    errdefer owned_identity.deinit(allocator);
    return .{
        .file = owned_file,
        .identity = owned_identity,
    };
}

/// Releases expected preimage allocations; callers must not reuse freed items.
fn deinitExpectedPreimage(allocator: std.mem.Allocator, expected: ExpectedPreimage) void {
    allocator.free(expected.file);
    var identity = expected.identity;
    identity.deinit(allocator);
}

/// Releases expected preimages allocations; callers must not reuse freed items.
fn freeExpectedPreimages(allocator: std.mem.Allocator, expected: []const ExpectedPreimage) void {
    freeExpectedPreimageItems(allocator, expected);
    allocator.free(expected);
}

/// Releases expected preimage items allocations; callers must not reuse freed items.
fn freeExpectedPreimageItems(allocator: std.mem.Allocator, expected: []const ExpectedPreimage) void {
    for (expected) |item| {
        deinitExpectedPreimage(allocator, item);
    }
}

/// Reads the server-side history file; a missing file is an empty history.
fn readHistory(arena: std.mem.Allocator, context: app_context.EditingContext) ![]const u8 {
    const result = context.workspace_store.read(arena, .{
        .path = history_path_default,
        .max_bytes = history_max_bytes,
        .provenance = "patch_session_history_read",
    }) catch |err| switch (err) {
        error.FileNotFound, error.NotFound => return "",
        else => return err,
    };
    return result.bytes;
}

/// Returns `existing` history followed by `lines`, one per line, as the new
/// content of the history file. The file is bounded: when the result would
/// exceed `history_max_bytes`, whole lines are dropped from the front, oldest
/// first, and a truncation marker becomes the first line, so revert can tell
/// that a session's earliest records may be gone. A marker already at the
/// front stays there. Markers only ever close applies recorded before them,
/// so dropping a prefix cannot reopen or misattribute a surviving record.
fn composeHistory(arena: std.mem.Allocator, existing: []const u8, lines: []const []const u8, unix_ms: i64) ![]const u8 {
    var added: usize = 0;
    for (lines) |line| added += line.len + 1;
    var header = existing[0..truncationMarkerLen(existing)];
    var kept = existing[header.len..];
    if (header.len + terminatedLen(kept) + added > history_max_bytes) {
        header = try std.fmt.allocPrint(arena, "{{\"kind\":\"" ++ truncated_kind ++ "\",\"schema_version\":{d},\"recorded_unix_ms\":{d}}}\n", .{ schema_version, unix_ms });
        if (header.len + added > history_max_bytes) return error.PatchSessionHistoryTooLarge;
        while (kept.len > 0 and header.len + terminatedLen(kept) + added > history_max_bytes) {
            const newline = std.mem.indexOfScalar(u8, kept, '\n') orelse kept.len - 1;
            kept = kept[newline + 1 ..];
        }
    }
    var out = try std.ArrayList(u8).initCapacity(arena, header.len + terminatedLen(kept) + added);
    out.appendSliceAssumeCapacity(header);
    out.appendSliceAssumeCapacity(kept);
    if (kept.len > 0 and kept[kept.len - 1] != '\n') out.appendAssumeCapacity('\n');
    for (lines) |line| {
        out.appendSliceAssumeCapacity(line);
        out.appendAssumeCapacity('\n');
    }
    return out.items;
}

/// Length of `text` once it ends with a newline (empty text stays empty).
fn terminatedLen(text: []const u8) usize {
    return text.len + @intFromBool(text.len > 0 and text[text.len - 1] != '\n');
}

/// Length, newline included, of the truncation marker that opens `history`;
/// 0 when the history has never dropped lines.
fn truncationMarkerLen(history: []const u8) usize {
    if (!std.mem.startsWith(u8, history, "{\"kind\":\"" ++ truncated_kind ++ "\"")) return 0;
    const newline = std.mem.indexOfScalar(u8, history, '\n') orelse return 0;
    return newline + 1;
}

/// Whether the session's earliest applies may have been dropped: the history
/// has been truncated, and the oldest record it still holds for the session
/// is not the session's first apply (or there is none at all).
fn sessionMayBeTruncated(history: []const u8, session: SessionHistory) bool {
    if (truncationMarkerLen(history) == 0) return false;
    return session.first_apply_seq != 1;
}

/// A session's applies as the history file records them.
const SessionHistory = struct {
    /// Applies not yet reverted or rolled back, oldest first.
    open: []SessionRecord,
    /// Applies a later marker closed.
    closed_count: usize,
    /// Apply number of the oldest record of the session, open or closed;
    /// null when the history holds none.
    first_apply_seq: ?u64 = null,
};

/// Iterates the history lines that are JSON objects for one session id.
const SessionLines = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    session_id: []const u8,

    /// Starts at the first line of `text`.
    fn init(text: []const u8, session_id: []const u8) SessionLines {
        return .{ .lines = std.mem.splitScalar(u8, text, '\n'), .session_id = session_id };
    }

    /// Returns the next object whose `session_id` matches, parsed into
    /// `arena`. Lines that are not JSON objects are skipped: one damaged line
    /// must not take every other session's history with it. Session ids are
    /// restricted to characters JSON never escapes, so a line that does not
    /// contain the id verbatim cannot match and is not parsed at all.
    fn next(self: *SessionLines, arena: std.mem.Allocator) !?std.json.ObjectMap {
        while (self.lines.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0 or std.mem.indexOf(u8, line, self.session_id) == null) continue;
            const value = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            const obj = switch (value) {
                .object => |object| object,
                else => continue,
            };
            const found = stringField(obj, "session_id") orelse continue;
            if (std.mem.eql(u8, found, self.session_id)) return obj;
        }
        return null;
    }
};

/// What a history line for the session is.
const LineKind = enum { record, revert_marker, other };

/// Classifies a history object by its `kind`; early records carry none.
fn lineKind(obj: std.json.ObjectMap) LineKind {
    const kind = stringField(obj, "kind") orelse return .record;
    if (std.mem.eql(u8, kind, record_kind)) return .record;
    if (std.mem.eql(u8, kind, revert_kind)) return .revert_marker;
    return .other;
}

/// Reads the non-negative apply number of a record; absent or invalid is 0.
fn applySeqField(obj: std.json.ObjectMap) u64 {
    return std.math.cast(u64, integerField(obj, "apply_seq") orelse 0) orelse 0;
}

/// Returns the number the next apply under `session_id` gets according to the
/// history: one more than the highest recorded so far. Records with a damaged
/// file list still count. See `freshApplySeq` for the number actually used.
fn nextApplySeq(arena: std.mem.Allocator, history: []const u8, session_id: []const u8) !u64 {
    var highest: u64 = 0;
    var lines = SessionLines.init(history, session_id);
    while (try lines.next(arena)) |obj| {
        if (lineKind(obj) == .record) highest = @max(highest, applySeqField(obj));
    }
    return std.math.add(u64, highest, 1) catch return error.CorruptSessionHistory;
}

/// Returns the number the next apply under `session_id` gets: the history's
/// `nextApplySeq`, moved past every apply archive directory already on disk.
/// The bounded history drops its oldest records, so the history alone could
/// hand out a number whose directory still holds the only copy of an evicted
/// apply's preimages; an existing archive directory is never reused.
fn freshApplySeq(arena: std.mem.Allocator, context: app_context.EditingContext, history: []const u8, session_id: []const u8) !u64 {
    var seq = try nextApplySeq(arena, history, session_id);
    while (true) {
        const dir = try session_domain.applyArchiveDir(arena, session_id, seq);
        const found = try context.workspace_store.exists(arena, .{
            .path = dir,
            .for_output = true,
            .provenance = "patch_session_archive_probe",
        });
        if (!found.exists) return seq;
        seq = std.math.add(u64, seq, 1) catch return error.CorruptSessionHistory;
    }
}

/// Replays the history for one session: records push, revert markers close
/// the applies they name. A record of the session whose shape cannot be read
/// fails with `CorruptSessionHistory` rather than being guessed at.
fn parseSessionHistory(arena: std.mem.Allocator, history: []const u8, session_id: []const u8) !SessionHistory {
    var open = std.ArrayList(SessionRecord).empty;
    var closed_count: usize = 0;
    var first_apply_seq: ?u64 = null;
    var lines = SessionLines.init(history, session_id);
    while (try lines.next(arena)) |obj| {
        switch (lineKind(obj)) {
            .record => {
                const record = try recordFromObject(arena, obj, session_id);
                if (first_apply_seq == null) first_apply_seq = record.apply_seq;
                try open.append(arena, record);
            },
            .revert_marker => {
                const closed = switch (obj.get("closed_apply_seqs") orelse .null) {
                    .array => |array| array.items,
                    else => continue,
                };
                for (closed) |item| {
                    const seq = switch (item) {
                        .integer => |value| std.math.cast(u64, value) orelse continue,
                        else => continue,
                    };
                    // Close the newest open apply with this number.
                    var index = open.items.len;
                    while (index > 0) {
                        index -= 1;
                        if (open.items[index].apply_seq != seq) continue;
                        _ = open.orderedRemove(index);
                        closed_count += 1;
                        break;
                    }
                }
            },
            .other => {},
        }
    }
    return .{ .open = open.items, .closed_count = closed_count, .first_apply_seq = first_apply_seq };
}

/// Decodes one history record into `arena`-owned storage.
fn recordFromObject(arena: std.mem.Allocator, obj: std.json.ObjectMap, session_id: []const u8) !SessionRecord {
    const files_value = switch (obj.get("files") orelse .null) {
        .array => |array| array,
        else => return error.CorruptSessionHistory,
    };
    const files = try arena.alloc(HistoryFileRecord, files_value.items.len);
    for (files_value.items, files) |item, *file| file.* = try historyFileFromValue(arena, item);
    return .{
        .session_id = session_id,
        .apply_seq = applySeqField(obj),
        .goal = if (stringField(obj, "goal")) |goal| try arena.dupe(u8, goal) else null,
        .recorded_unix_ms = integerField(obj, "recorded_unix_ms") orelse 0,
        .files = files,
    };
}

/// Decodes one history file record from a persisted JSON object into
/// `arena`-owned storage; malformed objects yield CorruptSessionHistory.
fn historyFileFromValue(arena: std.mem.Allocator, value: std.json.Value) !HistoryFileRecord {
    const obj = switch (value) {
        .object => |object| object,
        else => return error.CorruptSessionHistory,
    };
    return .{
        .file = try arena.dupe(u8, stringField(obj, "file") orelse return error.CorruptSessionHistory),
        .preimage_identity = try identityFromValue(arena, obj.get("preimage_identity") orelse .null),
        .updated_identity = try identityFromValue(arena, obj.get("updated_identity") orelse .null),
        .preimage_content_path = if (stringField(obj, "preimage_content_path")) |path| try arena.dupe(u8, path) else null,
    };
}

/// Decodes a preimage Identity from a persisted history JSON object. A negative
/// `bytes` count (corrupt or hostile history) is clamped to 0 so the unsigned
/// conversion cannot trap. The sha256 string is duped into allocator-owned storage.
fn identityFromValue(allocator: std.mem.Allocator, value: std.json.Value) !Identity {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const obj = switch (value) {
        .object => |object| object,
        else => return error.CorruptSessionHistory,
    };
    return .{
        .exists = boolField(obj, "exists") orelse false,
        .bytes = std.math.cast(usize, integerField(obj, "bytes") orelse 0) orelse 0,
        .sha256 = if (stringField(obj, "sha256")) |hash| try allocator.dupe(u8, hash) else null,
    };
}

/// Serializes `record` into a single-line JSON object suitable for JSONL
/// append. The result is allocator-owned; caller frees it. JSON strings are
/// escaped through `writeJsonString` so they are safe for embedding in MCP
/// payloads without additional sanitization.
fn recordJsonLine(allocator: std.mem.Allocator, record: SessionRecord) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    // Emit a stable field order so JSONL records are byte-deterministic for diffing.
    try out.writer.print(
        "{{\"kind\":\"" ++ record_kind ++ "\",\"schema_version\":{d},\"session_id\":",
        .{schema_version},
    );
    try writeJsonString(&out, record.session_id);
    try out.writer.print(",\"apply_seq\":{d},\"goal\":", .{record.apply_seq});
    if (record.goal) |goal| {
        try writeJsonString(&out, goal);
    } else {
        try out.writer.writeAll("null");
    }
    try out.writer.print(",\"recorded_unix_ms\":{d},\"files\":[", .{record.recorded_unix_ms});
    for (record.files, 0..) |file, index| {
        if (index > 0) try out.writer.writeAll(",");
        try out.writer.writeAll("{\"file\":");
        try writeJsonString(&out, file.file);
        try out.writer.writeAll(",\"preimage_identity\":");
        try writeIdentityJson(&out, file.preimage_identity);
        try out.writer.writeAll(",\"updated_identity\":");
        try writeIdentityJson(&out, file.updated_identity);
        try out.writer.writeAll(",\"preimage_content_path\":");
        if (file.preimage_content_path) |path| {
            try writeJsonString(&out, path);
        } else {
            try out.writer.writeAll("null");
        }
        try out.writer.writeAll("}");
    }
    try out.writer.writeAll("]}");
    return try out.toOwnedSlice();
}

/// Serializes the history line that closes the applies numbered in
/// `closed_apply_seqs`: `reason` is `revert` for a client revert and
/// `apply_rolled_back` when an apply undid its own partial writes.
fn revertMarkerJsonLine(allocator: std.mem.Allocator, session_id: []const u8, closed_apply_seqs: []const u64, reason: []const u8, recorded_unix_ms: i64) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.print(
        "{{\"kind\":\"" ++ revert_kind ++ "\",\"schema_version\":{d},\"session_id\":",
        .{schema_version},
    );
    try writeJsonString(&out, session_id);
    try out.writer.writeAll(",\"closed_apply_seqs\":[");
    for (closed_apply_seqs, 0..) |seq, index| {
        if (index > 0) try out.writer.writeAll(",");
        try out.writer.print("{d}", .{seq});
    }
    try out.writer.writeAll("],\"reason\":");
    try writeJsonString(&out, reason);
    try out.writer.print(",\"recorded_unix_ms\":{d}}}", .{recorded_unix_ms});
    return try out.toOwnedSlice();
}

/// Emits the three identity fields (exists, bytes, sha256) as a JSON object
/// inline into `out`. sha256 is emitted as null when absent.
fn writeIdentityJson(out: *std.Io.Writer.Allocating, identity: Identity) !void {
    try out.writer.print("{{\"exists\":{},\"bytes\":{d},\"sha256\":", .{ identity.exists, identity.bytes });
    if (identity.sha256) |hash| {
        // Preserve null-vs-string distinction so restores can tell unknown hash from known digest.
        try writeJsonString(out, hash);
    } else {
        try out.writer.writeAll("null");
    }
    try out.writer.writeAll("}");
}

/// Emits `text` as a quoted, escaped JSON string via std.json.Stringify.
fn writeJsonString(out: *std.Io.Writer.Allocating, text: []const u8) !void {
    try std.json.Stringify.value(text, .{}, &out.writer);
}

/// Returns a borrowed slice into the parsed JSON string at `field`, or null
/// if the field is absent or not a string. The slice lifetime is bounded by
/// `obj`'s arena; callers must dupe before the parsed value is freed.
fn stringField(obj: std.json.ObjectMap, field: []const u8) ?[]const u8 {
    return switch (obj.get(field) orelse .null) {
        .string => |s| s,
        else => null,
    };
}

/// Returns the bool at `field`, or null if absent or not a bool.
fn boolField(obj: std.json.ObjectMap, field: []const u8) ?bool {
    return switch (obj.get(field) orelse .null) {
        .bool => |b| b,
        else => null,
    };
}

/// Returns the i64 at `field`, or null if absent or not an integer.
fn integerField(obj: std.json.ObjectMap, field: []const u8) ?i64 {
    return switch (obj.get(field) orelse .null) {
        .integer => |value| value,
        else => null,
    };
}

test "patch history identity clamps negative persisted byte counts" {
    const allocator = std.testing.allocator;
    var obj = std.json.ObjectMap.empty;
    defer obj.deinit(allocator);
    try obj.put(allocator, "exists", .{ .bool = true });
    try obj.put(allocator, "bytes", .{ .integer = -1 });

    var identity = try identityFromValue(allocator, .{ .object = obj });
    defer identity.deinit(allocator);

    try std.testing.expect(identity.exists);
    try std.testing.expectEqual(@as(usize, 0), identity.bytes);
}

test "workspaceRelative accepts only whole-component descendants of the root" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { root: []const u8, absolute: []const u8, relative: ?[]const u8 }{
        .{ .root = "/repo", .absolute = "/repo/src/main.zig", .relative = "src/main.zig" },
        .{ .root = "/repo/", .absolute = "/repo/src/main.zig", .relative = "src/main.zig" },
        .{ .root = "/repo", .absolute = "/repo", .relative = "." },
        .{ .root = "/", .absolute = "/etc/hosts", .relative = "etc/hosts" },
        // A sibling that merely shares the prefix is outside, not `-other/x`.
        .{ .root = "/repo", .absolute = "/repo-other/x.zig", .relative = null },
        .{ .root = "/repo", .absolute = "/other/x.zig", .relative = null },
        .{ .root = "/repo", .absolute = "/rep", .relative = null },
        // A backslash is an ordinary name character below a POSIX root.
        .{ .root = "/repo", .absolute = "/repo/a\\b.zig", .relative = "a\\b.zig" },
        .{ .root = "C:\\repo", .absolute = "c:\\repo\\vendor\\dep.zig", .relative = "vendor/dep.zig" },
        .{ .root = "C:\\repo", .absolute = "C:\\repository\\x.zig", .relative = null },
    };
    for (cases) |case| {
        if (case.relative) |expected| {
            const actual = try workspaceRelative(allocator, case.root, case.absolute);
            defer allocator.free(actual);
            try std.testing.expectEqualStrings(expected, actual);
        } else {
            try std.testing.expectError(error.PathOutsideWorkspace, workspaceRelative(allocator, case.root, case.absolute));
        }
    }
}

test "composeHistory drops the oldest lines to stay within the history bound" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    try std.testing.expectEqualStrings("a\nb\n", try composeHistory(allocator, "a", &.{"b"}, 1));
    try std.testing.expectEqualStrings("a\nb\nc\n", try composeHistory(allocator, "a\n", &.{ "b", "c" }, 1));
    try std.testing.expectEqualStrings("b\n", try composeHistory(allocator, "", &.{"b"}, 1));

    // Ten lines of 1 KiB short of a tenth of the bound each: the history is
    // nearly full, so a 20 KiB append drops the oldest line, and a marker
    // at the front says so.
    const line_len = history_max_bytes / 10 - 1024;
    const old = try allocator.alloc(u8, 10 * line_len);
    @memset(old, 'x');
    for (0..10) |index| old[(index + 1) * line_len - 1] = '\n';
    old[0] = '0';
    old[line_len] = '1';
    old[2 * line_len] = '2';
    const big = try allocator.alloc(u8, 20 * 1024);
    @memset(big, 'n');
    const bounded = try composeHistory(allocator, old, &.{big}, 77);
    try std.testing.expect(bounded.len <= history_max_bytes);
    const marker_len = truncationMarkerLen(bounded);
    try std.testing.expect(marker_len > 0);
    try std.testing.expect(std.mem.endsWith(u8, bounded[0..marker_len], "\"recorded_unix_ms\":77}\n"));
    // The first (oldest) line went; the second line and everything after it stayed.
    const body = bounded[marker_len..];
    try std.testing.expectEqual(@as(u8, '1'), body[0]);
    try std.testing.expectEqual(9 * line_len + big.len + 1, body.len);

    // An append that still fits keeps that marker as it is.
    const fits = try composeHistory(allocator, bounded, &.{"small"}, 78);
    try std.testing.expect(std.mem.startsWith(u8, fits, bounded[0..marker_len]));
    // One that does not fit drops the next oldest line and renews the marker;
    // there is only ever one, at the front.
    const again = try composeHistory(allocator, bounded, &.{old[0 .. line_len - 1]}, 79);
    try std.testing.expect(again.len <= history_max_bytes);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, again, truncated_kind));
    try std.testing.expect(std.mem.endsWith(u8, again[0..truncationMarkerLen(again)], "\"recorded_unix_ms\":79}\n"));
    try std.testing.expectEqual(@as(u8, '2'), again[truncationMarkerLen(again)]);
    // A history that fits is left alone, marker included.
    try std.testing.expectEqualStrings("{\"kind\":\"" ++ truncated_kind ++ "\"}\na\nb\n", try composeHistory(allocator, "{\"kind\":\"" ++ truncated_kind ++ "\"}\na\n", &.{"b"}, 79));

    const huge = try allocator.alloc(u8, history_max_bytes);
    @memset(huge, 'y');
    try std.testing.expectError(error.PatchSessionHistoryTooLarge, composeHistory(allocator, "a\n", &.{huge}, 1));
}

test "revert reports a truncated history when a session's first apply is gone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const marker = "{\"kind\":\"" ++ truncated_kind ++ "\",\"schema_version\":1,\"recorded_unix_ms\":5}\n";
    const second =
        \\{"kind":"zigars_patch_session_record","schema_version":1,"session_id":"s","apply_seq":2,"goal":null,"recorded_unix_ms":6,"files":[]}
        \\
    ;
    const first =
        \\{"kind":"zigars_patch_session_record","schema_version":1,"session_id":"s","apply_seq":1,"goal":null,"recorded_unix_ms":4,"files":[]}
        \\
    ;
    const cases = [_]struct { history: []const u8, truncated: bool }{
        // Never truncated: whatever the numbers, nothing was dropped.
        .{ .history = second, .truncated = false },
        // Truncated, but the session's first apply survived.
        .{ .history = marker ++ first ++ second, .truncated = false },
        // Truncated, and the oldest surviving apply is not the first one.
        .{ .history = marker ++ second, .truncated = true },
        // Truncated, and nothing of the session is left.
        .{ .history = marker, .truncated = true },
    };
    for (cases) |case| {
        const session = try parseSessionHistory(allocator, case.history, "s");
        try std.testing.expectEqual(case.truncated, sessionMayBeTruncated(case.history, session));
    }
}

test "session history replay closes exactly the applies a marker names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const history =
        \\{"kind":"zigars_patch_session_record","schema_version":1,"session_id":"s","goal":null,"recorded_unix_ms":1,"files":[]}
        \\not json at all, mentions s
        \\{"kind":"zigars_patch_session_record","schema_version":1,"session_id":"s","apply_seq":1,"goal":null,"recorded_unix_ms":2,"files":[]}
        \\{"kind":"zigars_patch_session_record","schema_version":1,"session_id":"other","apply_seq":7,"goal":null,"recorded_unix_ms":3,"files":[]}
        \\{"kind":"zigars_patch_session_record","schema_version":1,"session_id":"s","apply_seq":2,"goal":null,"recorded_unix_ms":4,"files":[]}
        \\{"kind":"zigars_patch_session_revert_record","schema_version":1,"session_id":"s","closed_apply_seqs":[2],"reason":"revert","recorded_unix_ms":5}
        \\{"kind":"zigars_patch_session_record","schema_version":1,"session_id":"s","apply_seq":3,"goal":null,"recorded_unix_ms":6,"files":[]}
        \\
    ;
    const session = try parseSessionHistory(allocator, history, "s");
    try std.testing.expectEqual(@as(usize, 1), session.closed_count);
    try std.testing.expectEqual(@as(usize, 3), session.open.len);
    // Oldest first: the unnumbered early record, then applies 1 and 3.
    try std.testing.expectEqual(@as(u64, 0), session.open[0].apply_seq);
    try std.testing.expectEqual(@as(u64, 1), session.open[1].apply_seq);
    try std.testing.expectEqual(@as(u64, 3), session.open[2].apply_seq);
    try std.testing.expectEqual(@as(u64, 4), try nextApplySeq(allocator, history, "s"));
    try std.testing.expectEqual(@as(u64, 8), try nextApplySeq(allocator, history, "other"));
    try std.testing.expectEqual(@as(u64, 1), try nextApplySeq(allocator, history, "unseen"));

    const none = try parseSessionHistory(allocator, history, "unseen");
    try std.testing.expectEqual(@as(usize, 0), none.open.len);
    try std.testing.expectEqual(@as(usize, 0), none.closed_count);

    // A record of the session that cannot be read is an error, not a guess.
    try std.testing.expectError(error.CorruptSessionHistory, parseSessionHistory(allocator, "{\"session_id\":\"s\",\"files\":7}\n", "s"));
}
