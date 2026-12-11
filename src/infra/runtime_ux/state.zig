//! Bounded, allocation-free in-memory state for runtime jobs, events,
//! subscriptions, and workspace roots. All arrays are fixed-size; once full,
//! the oldest entry is overwritten using the same monotonic ring index so
//! newer data always replaces older data without any heap involvement.
//!
//! Jobs and their events belong to the client whose call started them (see
//! `State.caller_key`): a lookup, list, or cancel made for another client
//! does not see them.

const std = @import("std");
const cancellation = @import("cancellation");

/// Maximum active job snapshots retained in memory.
pub const max_jobs = 32;
/// Maximum runtime events retained in the ring.
pub const max_events = 256;
/// Maximum subscriptions retained in memory.
pub const max_subscriptions = 64;
/// Maximum workspace roots retained in memory.
pub const max_roots = 16;
/// Maximum tail bytes retained from command output.
pub const max_text_tail = 4096;
/// Maximum event text bytes retained per event.
pub const max_event_text = 512;
/// Maximum label bytes retained for job/root/subscription fields.
pub const max_label = 160;

/// Runtime job lifecycle state exposed through RuntimeSession snapshots.
pub const JobStatus = enum {
    queued,
    running,
    completed,
    failed,
    cancelled,

    /// Stable text used in runtime event names.
    pub fn text(self: JobStatus) []const u8 {
        return @tagName(self);
    }

    /// True when no further command execution is expected for this job.
    pub fn terminal(self: JobStatus) bool {
        return switch (self) {
            .completed, .failed, .cancelled => true,
            else => false,
        };
    }
};

/// Wall-clock source used to stamp job creation and update times. `io` reads
/// the process real-time clock; `fixed_unix_ms` pins a deterministic value for
/// tests. A `State` without a clock leaves the timestamps at 0 (the epoch).
pub const WallClock = union(enum) {
    io: std.Io,
    fixed_unix_ms: i64,

    /// Returns the current Unix time in milliseconds.
    pub fn nowUnixMs(self: WallClock) i64 {
        return switch (self) {
            .io => |io| @intCast(@divTrunc(std.Io.Clock.now(.real, io).nanoseconds, std.time.ns_per_ms)),
            .fixed_unix_ms => |ms| ms,
        };
    }

    /// Returns a monotonic reading in milliseconds, for measuring how long a
    /// job ran; a fixed clock reads its fixed value.
    pub fn monotonicMs(self: WallClock) i64 {
        return switch (self) {
            .io => |io| @intCast(@divTrunc(std.Io.Clock.now(.awake, io).nanoseconds, std.time.ns_per_ms)),
            .fixed_unix_ms => |ms| ms,
        };
    }
};

/// Names the client of the call running on the calling thread: a nonzero
/// key per HTTP session, 0 for stdio and for requests outside any session.
pub const CallerKeyFn = *const fn () u64;

/// Fixed-size record for one runtime command job.
/// `created_sequence` and `updated_sequence` are global event counters, not
/// per-job counters; they enable stable oldest-first ordering across the ring.
/// `created_unix_ms` and `updated_unix_ms` are the matching wall-clock stamps
/// (Unix milliseconds) taken from `State.wall_clock` at the same transitions;
/// they are for display (MCP task timestamps), never for ordering.
pub const JobRecord = struct {
    id: FixedString(32) = .{},
    /// Client whose call started the job (`State.caller_key`); only that
    /// client sees it.
    client_key: u64 = 0,
    /// Monotonic reading when the job started, for its duration when the
    /// command reports none.
    started_monotonic_ms: i64 = 0,
    label: FixedString(max_label) = .{},
    command: FixedString(max_label) = .{},
    status: JobStatus = .queued,
    ok: bool = false,
    created_sequence: u64 = 0,
    updated_sequence: u64 = 0,
    created_unix_ms: i64 = 0,
    updated_unix_ms: i64 = 0,
    duration_ms: i64 = 0,
    timeout_ms: i64 = 0,
    term: FixedString(32) = .{},
    exit_code: ?i64 = null,
    stdout_tail: FixedString(max_text_tail) = .{},
    stderr_tail: FixedString(max_text_tail) = .{},
    stdout_truncated: bool = false,
    stderr_truncated: bool = false,
    cancellation_requested: bool = false,
    cancellation_reason: FixedString(max_label) = .{},
    /// Cancellation token of the call that is running this job's command.
    /// Borrowed: it is set only while the job is `running` and cleared when the
    /// job reaches a terminal state, which the owning call always does before
    /// it returns. `cancelJob` trips it so the command runner stops the child.
    owner: cancellation.Token = .{},

    /// Returns the current job id slice without exposing the backing buffer.
    pub fn idSlice(self: *const JobRecord) []const u8 {
        return self.id.slice();
    }
};

/// Fixed-size record for one job or runtime event.
pub const EventRecord = struct {
    sequence: u64 = 0,
    /// Client that sees the event: the job's client, or the caller's for an
    /// event of no job.
    client_key: u64 = 0,
    job_id: FixedString(32) = .{},
    event: FixedString(32) = .{},
    stream: FixedString(16) = .{},
    message: FixedString(max_label) = .{},
    text: FixedString(max_event_text) = .{},
    elapsed_ms: i64 = 0,
};

/// Fixed-size record for an active or inactive runtime subscription.
pub const Subscription = struct {
    id: FixedString(32) = .{},
    uri: FixedString(max_label) = .{},
    active: bool = false,
    created_sequence: u64 = 0,
};

/// Fixed-size record for a workspace root known to the runtime session.
pub const WorkspaceRoot = struct {
    id: FixedString(32) = .{},
    path: FixedString(std.fs.max_path_bytes) = .{},
    uri: FixedString(std.fs.max_path_bytes + "file://".len) = .{},
    name: FixedString(80) = .{},
    selected: bool = false,
};

/// In-memory runtime UX state with bounded job, event, subscription, and root storage.
pub const State = struct {
    /// Clock that stamps job creation/update times; bootstrap wires the
    /// process `std.Io`. Null (tests that do not care) records 0.
    wall_clock: ?WallClock = null,
    /// Names the client each call serves; the MCP tasks bridge installs it.
    /// Null: every call is client 0, so all jobs are shared (one client).
    caller_key: ?CallerKeyFn = null,
    next_job_number: u64 = 1,
    next_subscription_number: u64 = 1,
    sequence: u64 = 0,
    job_count: usize = 0,
    event_count: u64 = 0,
    subscription_count: usize = 0,
    root_count: usize = 0,
    selected_root: usize = 0,
    jobs: [max_jobs]JobRecord = @splat(.{}),
    events: [max_events]EventRecord = @splat(.{}),
    subscriptions: [max_subscriptions]Subscription = @splat(.{}),
    roots: [max_roots]WorkspaceRoot = @splat(.{}),

    /// Ensures at least one selected root exists, using the process workspace root.
    pub fn ensureDefaultRoot(self: *State, workspace_root: []const u8) void {
        if (self.root_count > 0) return;
        _ = self.setRoot(0, "root-1", workspace_root, "default", true);
        self.root_count = 1;
        self.selected_root = 0;
    }

    /// Starts a job, assigns a monotonic id, and emits a started event.
    pub fn startJob(self: *State, label: []const u8, command_text: []const u8, timeout_ms: i64) *JobRecord {
        return self.startOwnedJob(label, command_text, timeout_ms, .{});
    }

    /// Starts a job on behalf of the call that holds `owner`. Cancelling the
    /// job while it runs requests cancellation through that token; the caller
    /// must finish or fail the job before the token's backing state goes away.
    pub fn startOwnedJob(self: *State, label: []const u8, command_text: []const u8, timeout_ms: i64, owner: cancellation.Token) *JobRecord {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const slot = self.reserveJobSlot();
        const job_number = self.next_job_number;
        self.next_job_number += 1;
        self.sequence += 1;
        slot.* = .{};
        var id_buf: [32]u8 = undefined;
        const id = std.fmt.bufPrint(&id_buf, "job-{d}", .{job_number}) catch "job";
        slot.id.set(id);
        slot.client_key = self.callerKey();
        slot.label.set(label);
        slot.command.set(command_text);
        slot.status = .running;
        slot.owner = owner;
        slot.timeout_ms = timeout_ms;
        slot.created_sequence = self.sequence;
        slot.updated_sequence = self.sequence;
        const now_ms = self.nowUnixMs();
        slot.created_unix_ms = now_ms;
        slot.updated_unix_ms = now_ms;
        slot.started_monotonic_ms = self.monotonicMs();
        self.appendJobEvent(slot, "started", "status", "job started", command_text, 0);
        return slot;
    }

    /// Finalizes a job and records bounded stdout/stderr tails as events.
    /// A job that was cancelled while it ran stays `cancelled`: the command's
    /// own outcome is recorded (duration, term, tails) but never replaces the
    /// terminal cancelled status.
    pub fn finishJob(self: *State, job: *JobRecord, status: JobStatus, ok: bool, duration_ms: i64, term: []const u8, exit_code: ?i64, stdout_tail: []const u8, stderr_tail: []const u8, stdout_truncated: bool, stderr_truncated: bool) void {
        // Keep this logic centralized so callers observe one consistent behavior path.
        self.sequence += 1;
        job.owner = .{};
        if (job.status != .cancelled) {
            job.status = status;
            job.ok = ok;
        }
        job.duration_ms = duration_ms;
        job.term.set(term);
        job.exit_code = exit_code;
        job.stdout_tail.setTail(stdout_tail);
        job.stderr_tail.setTail(stderr_tail);
        job.stdout_truncated = stdout_truncated or stdout_tail.len > job.stdout_tail.capacity();
        job.stderr_truncated = stderr_truncated or stderr_tail.len > job.stderr_tail.capacity();
        job.updated_sequence = self.sequence;
        job.updated_unix_ms = self.nowUnixMs();
        self.appendJobEvent(job, job.status.text(), "status", if (job.status == .cancelled) "cancelled job command ended" else "job finished", job.command.slice(), duration_ms);
        if (stdout_tail.len > 0) self.appendJobEvent(job, "stdout", "stdout", "stdout tail captured", stdout_tail, duration_ms);
        if (stderr_tail.len > 0) self.appendJobEvent(job, "stderr", "stderr", "stderr tail captured", stderr_tail, duration_ms);
    }

    /// Marks a job failed from an infra error name. A job that was cancelled
    /// while it ran stays `cancelled`; the error name (typically `Cancelled`,
    /// from the stopped command) is still recorded. A `duration_ms` of 0
    /// (a command that failed without reporting one, such as a stopped one)
    /// is replaced by the time since the job started.
    pub fn failJob(self: *State, job: *JobRecord, err_name: []const u8, duration_ms: i64) void {
        // Keep this logic centralized so callers observe one consistent behavior path.
        self.sequence += 1;
        job.owner = .{};
        const cancelled = job.status == .cancelled;
        if (!cancelled) job.status = .failed;
        job.ok = false;
        job.duration_ms = if (duration_ms > 0) duration_ms else @max(0, self.monotonicMs() - job.started_monotonic_ms);
        job.term.set("error");
        job.stderr_tail.set(err_name);
        job.updated_sequence = self.sequence;
        job.updated_unix_ms = self.nowUnixMs();
        self.appendJobEvent(job, job.status.text(), "status", if (cancelled) "cancelled job command stopped" else "job command failed", err_name, job.duration_ms);
    }

    /// Records cancellation intent and transitions non-terminal jobs to
    /// cancelled. A job whose command is still running is also stopped: the
    /// cancellation token of the call that owns it is tripped, so the command
    /// runner kills the child process tree instead of letting it run on.
    pub fn cancelJob(self: *State, id: []const u8, reason: []const u8) ?*JobRecord {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const job = self.jobById(id) orelse return null;
        job.cancellation_requested = true;
        job.cancellation_reason.set(reason);
        if (!job.status.terminal()) {
            self.sequence += 1;
            job.status = .cancelled;
            job.ok = false;
            job.updated_sequence = self.sequence;
            job.updated_unix_ms = self.nowUnixMs();
            self.appendJobEvent(job, "cancelled", "status", "job cancellation requested", reason, job.duration_ms);
            // The status is terminal before the owner is told, so the owner's
            // finishJob/failJob can only add the command outcome to it.
            const owner = job.owner;
            job.owner = .{};
            _ = owner.request(reason);
        } else {
            self.appendJobEvent(job, "cancel_requested", "status", "cancellation recorded for terminal job", reason, job.duration_ms);
        }
        return job;
    }

    /// Reads the configured wall clock, or 0 when none is wired.
    fn nowUnixMs(self: *const State) i64 {
        const clock = self.wall_clock orelse return 0;
        return clock.nowUnixMs();
    }

    /// Reads the configured clock's monotonic time, or 0 when none is wired.
    fn monotonicMs(self: *const State) i64 {
        const clock = self.wall_clock orelse return 0;
        return clock.monotonicMs();
    }

    /// The client of the call running on this thread (0 without `caller_key`).
    pub fn callerKey(self: *const State) u64 {
        const key_fn = self.caller_key orelse return 0;
        return key_fn();
    }

    /// Finds a retained job by id among the calling client's jobs.
    pub fn jobById(self: *State, id: []const u8) ?*JobRecord {
        const key = self.callerKey();
        for (self.jobs[0..self.job_count]) |*job| {
            if (job.client_key == key and std.mem.eql(u8, job.id.slice(), id)) return job;
        }
        return null;
    }

    /// Number of retained jobs the calling client sees.
    pub fn visibleJobCount(self: *const State) usize {
        const key = self.callerKey();
        var count: usize = 0;
        for (self.jobs[0..self.job_count]) |*job| {
            if (job.client_key == key) count += 1;
        }
        return count;
    }

    /// The `index`-th retained job the calling client sees, in slot order.
    pub fn visibleJobAt(self: *State, index: usize) ?*JobRecord {
        const key = self.callerKey();
        var seen: usize = 0;
        for (self.jobs[0..self.job_count]) |*job| {
            if (job.client_key != key) continue;
            if (seen == index) return job;
            seen += 1;
        }
        return null;
    }

    /// The retained event with this sequence when the calling client sees it.
    pub fn visibleEventAt(self: *State, sequence: u64) ?*EventRecord {
        if (sequence == 0 or sequence > self.event_count) return null;
        if (self.event_count > max_events and sequence <= self.event_count - max_events) return null;
        const event = &self.events[ringIndex(sequence, max_events)];
        return if (event.client_key == self.callerKey()) event else null;
    }

    /// Creates a subscription, overwriting the oldest slot after capacity.
    pub fn subscribe(self: *State, uri: []const u8) *Subscription {
        // Rotate slots via the about-to-be-assigned monotonic number so the
        // oldest subscription is evicted once the buffer fills (same ring as jobs).
        const slot = &self.subscriptions[ringIndex(self.next_subscription_number, max_subscriptions)];
        if (self.subscription_count < self.subscriptions.len) self.subscription_count += 1;
        const sub_number = self.next_subscription_number;
        self.next_subscription_number += 1;
        self.sequence += 1;
        slot.* = .{};
        var id_buf: [32]u8 = undefined;
        const id = std.fmt.bufPrint(&id_buf, "sub-{d}", .{sub_number}) catch "sub";
        slot.id.set(id);
        slot.uri.set(uri);
        slot.active = true;
        slot.created_sequence = self.sequence;
        return slot;
    }

    /// Marks inactive the subscription with this id and, when a uri is given,
    /// every active subscription for that uri (a client may have subscribed to
    /// one resource more than once). Returns the first subscription this call
    /// deactivated; when the id or uri matches only subscriptions that were
    /// already inactive, returns the first of those; null when nothing matches.
    pub fn unsubscribe(self: *State, id: []const u8, uri: ?[]const u8) ?*Subscription {
        // Keep this logic centralized so callers observe one consistent behavior path.
        var deactivated: ?*Subscription = null;
        var already_inactive: ?*Subscription = null;
        for (self.subscriptions[0..self.subscription_count]) |*sub| {
            const matches = std.mem.eql(u8, sub.id.slice(), id) or (uri != null and std.mem.eql(u8, sub.uri.slice(), uri.?));
            if (!matches) continue;
            if (!sub.active) {
                if (already_inactive == null) already_inactive = sub;
                continue;
            }
            sub.active = false;
            self.sequence += 1;
            if (deactivated == null) deactivated = sub;
        }
        return deactivated orelse already_inactive;
    }

    /// Replaces roots with `paths` when `apply` is true: one root per entry,
    /// stored exactly as given (the roots use case has already decoded URIs,
    /// so a path may hold spaces, newlines, or a literal `file://`). Empty
    /// entries are skipped; at most `max_roots` are kept.
    pub fn syncRoots(self: *State, workspace_root: []const u8, paths: []const []const u8, apply: bool) void {
        if (!apply) return;
        self.root_count = 0;
        self.selected_root = 0;
        for (paths) |path| {
            if (self.root_count >= self.roots.len) break;
            if (path.len == 0) continue;
            var id_buf: [32]u8 = undefined;
            const id = std.fmt.bufPrint(&id_buf, "root-{d}", .{self.root_count + 1}) catch "root";
            _ = self.setRoot(self.root_count, id, path, std.fs.path.basename(path), self.root_count == 0);
            self.root_count += 1;
        }
        if (self.root_count == 0) {
            _ = self.setRoot(0, "root-1", workspace_root, "default", true);
            self.root_count = 1;
        }
    }

    /// Selects a root by id or path; preview calls return a match without mutation.
    pub fn selectRoot(self: *State, root_id: []const u8, apply: bool) ?*WorkspaceRoot {
        // Keep this logic centralized so callers observe one consistent behavior path.
        for (self.roots[0..self.root_count], 0..) |*root, index| {
            if (std.mem.eql(u8, root.id.slice(), root_id) or std.mem.eql(u8, root.path.slice(), root_id)) {
                if (apply) {
                    for (self.roots[0..self.root_count]) |*other| other.selected = false;
                    root.selected = true;
                    self.selected_root = index;
                    self.sequence += 1;
                }
                return root;
            }
        }
        return null;
    }

    /// Appends an event, seen by the calling client, to the bounded event ring.
    pub fn appendEvent(self: *State, job_id: []const u8, event: []const u8, stream: []const u8, message: []const u8, text: []const u8, elapsed_ms: i64) void {
        self.appendEventFor(self.callerKey(), job_id, event, stream, message, text, elapsed_ms);
    }

    /// Appends an event of `job`, seen by the job's client.
    fn appendJobEvent(self: *State, job: *const JobRecord, event: []const u8, stream: []const u8, message: []const u8, text: []const u8, elapsed_ms: i64) void {
        self.appendEventFor(job.client_key, job.id.slice(), event, stream, message, text, elapsed_ms);
    }

    fn appendEventFor(self: *State, client_key: u64, job_id: []const u8, event: []const u8, stream: []const u8, message: []const u8, text: []const u8, elapsed_ms: i64) void {
        // Append in deterministic order so completion and snapshot output remain stable.
        const sequence = self.event_count + 1;
        const index = ringIndex(sequence, max_events);
        self.events[index] = .{};
        self.events[index].sequence = sequence;
        self.events[index].client_key = client_key;
        self.events[index].job_id.set(job_id);
        self.events[index].event.set(event);
        self.events[index].stream.set(stream);
        self.events[index].message.set(message);
        self.events[index].text.setTail(text);
        self.events[index].elapsed_ms = elapsed_ms;
        self.event_count = sequence;
    }

    /// Reserves the next runtime job slot, overwriting the oldest after capacity.
    fn reserveJobSlot(self: *State) *JobRecord {
        // Mirror the event ring: the about-to-be-assigned monotonic number maps
        // to a rotating slot so the oldest job is evicted once the buffer fills.
        const slot = &self.jobs[ringIndex(self.next_job_number, max_jobs)];
        if (self.job_count < self.jobs.len) self.job_count += 1;
        return slot;
    }

    /// Stores a runtime root entry at the requested index.
    fn setRoot(self: *State, index: usize, id: []const u8, path: []const u8, name: []const u8, selected: bool) *WorkspaceRoot {
        const root = &self.roots[index];
        root.* = .{};
        root.id.set(id);
        root.path.set(path);
        root.name.set(name);
        root.selected = selected;
        var uri_buf: [std.fs.max_path_bytes + "file://".len]u8 = undefined;
        root.uri.set(fileUri(&uri_buf, path));
        return root;
    }
};

/// Formats `path` as a `file://` URI into `buf`, percent-encoding every byte
/// that may not appear literally in a URI path (a space becomes `%20`), so a
/// client can parse the URI back to the same path. Returns `file://` when the
/// encoded URI does not fit.
fn fileUri(buf: []u8, path: []const u8) []const u8 {
    var writer = std.Io.Writer.fixed(buf);
    writer.writeAll("file://") catch return "file://";
    std.Uri.Component.percentEncode(&writer, path, isFileUriPathChar) catch return "file://";
    return writer.buffered();
}

/// RFC 3986 path characters (unreserved, sub-delims, `:`, `@`) plus `/`.
fn isFileUriPathChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-._~!$&'()*+,;=:@/", c) != null;
}

/// Maps a one-based event sequence number to its ring buffer slot index.
/// Sequences are 1-based so `sequence - 1` gives the zero-based offset;
/// the modulo wraps it into [0, capacity). Used for both event and job rings.
pub fn ringIndex(sequence: u64, comptime capacity: usize) usize {
    return @intCast((sequence - 1) % capacity);
}

/// Inline, fixed-capacity byte buffer that truncates rather than allocating.
/// `truncated` is set whenever input exceeds capacity so callers can surface
/// a truncation indicator rather than silently losing bytes. The zero value
/// represents an empty string with no truncation.
pub fn FixedString(comptime n: usize) type {
    return struct {
        bytes: [n]u8 = @splat(0),
        len: usize = 0,
        truncated: bool = false,

        const Self = @This();

        /// Copies the first `n` bytes of `text`; sets `truncated` if longer.
        pub fn set(self: *Self, text: []const u8) void {
            self.len = @min(text.len, n);
            if (self.len > 0) @memcpy(self.bytes[0..self.len], text[0..self.len]);
            self.truncated = text.len > n;
        }

        /// Copies the last `n` bytes of `text`; sets `truncated` if longer.
        /// Used for stdout/stderr tails so the most recent output is retained.
        pub fn setTail(self: *Self, text: []const u8) void {
            if (text.len <= n) {
                self.set(text);
                return;
            }
            self.len = n;
            @memcpy(self.bytes[0..n], text[text.len - n ..]);
            self.truncated = true;
        }

        /// Returns the populated portion of the fixed buffer.
        pub fn slice(self: *const Self) []const u8 {
            return self.bytes[0..self.len];
        }

        /// Returns the compile-time byte capacity.
        pub fn capacity(_: Self) usize {
            return n;
        }
    };
}

test "runtime job state stores bounded command results" {
    var state: State = .{};
    const job = state.startJob("build test", "zig build test", 1000);
    state.finishJob(job, .completed, true, 12, "exited", 0, "ok\n", "", false, false);

    try std.testing.expectEqualStrings("job-1", job.id.slice());
    try std.testing.expectEqual(JobStatus.completed, job.status);
    try std.testing.expectEqual(@as(u64, 3), state.event_count);
}

test "runtime jobs stamp wall-clock creation and update times" {
    var state: State = .{ .wall_clock = .{ .fixed_unix_ms = 1_700_000_000_000 } };
    const job = state.startJob("build", "zig build", 1000);
    try std.testing.expectEqual(@as(i64, 1_700_000_000_000), job.created_unix_ms);
    try std.testing.expectEqual(@as(i64, 1_700_000_000_000), job.updated_unix_ms);

    // Each status transition refreshes only the update stamp.
    state.wall_clock = .{ .fixed_unix_ms = 1_700_000_000_250 };
    state.finishJob(job, .completed, true, 5, "exited", 0, "", "", false, false);
    try std.testing.expectEqual(@as(i64, 1_700_000_000_000), job.created_unix_ms);
    try std.testing.expectEqual(@as(i64, 1_700_000_000_250), job.updated_unix_ms);

    const failed = state.startJob("test", "zig build test", 1000);
    state.wall_clock = .{ .fixed_unix_ms = 1_700_000_000_500 };
    state.failJob(failed, "FileNotFound", 1);
    try std.testing.expectEqual(@as(i64, 1_700_000_000_250), failed.created_unix_ms);
    try std.testing.expectEqual(@as(i64, 1_700_000_000_500), failed.updated_unix_ms);

    const running = state.startJob("check", "zig ast-check", 1000);
    state.wall_clock = .{ .fixed_unix_ms = 1_700_000_000_750 };
    _ = state.cancelJob(running.id.slice(), "client requested").?;
    try std.testing.expectEqual(@as(i64, 1_700_000_000_750), running.updated_unix_ms);

    // A cancel on an already-terminal job records intent but is not an update.
    state.wall_clock = .{ .fixed_unix_ms = 1_700_000_009_999 };
    _ = state.cancelJob(job.id.slice(), "late").?;
    try std.testing.expectEqual(@as(i64, 1_700_000_000_250), job.updated_unix_ms);
}

test "runtime jobs without a wall clock record the epoch and a real clock is current" {
    var unclocked: State = .{};
    const job = unclocked.startJob("build", "zig build", 1000);
    try std.testing.expectEqual(@as(i64, 0), job.created_unix_ms);

    var clocked: State = .{ .wall_clock = .{ .io = std.testing.io } };
    const live = clocked.startJob("build", "zig build", 1000);
    // 2020-01-01T00:00:00Z: any real clock reading is well past this.
    try std.testing.expect(live.created_unix_ms > 1_577_836_800_000);
    try std.testing.expectEqual(live.created_unix_ms, live.updated_unix_ms);
}

test "runtime roots preview and apply are separate" {
    var state: State = .{};
    state.ensureDefaultRoot("/tmp/project");
    state.syncRoots("/tmp/project", &.{ "/tmp/a", "/tmp/b" }, false);
    try std.testing.expectEqual(@as(usize, 1), state.root_count);
    state.syncRoots("/tmp/project", &.{ "/tmp/a", "/tmp/b" }, true);
    try std.testing.expectEqual(@as(usize, 2), state.root_count);
    try std.testing.expectEqualStrings("/tmp/a", state.roots[0].path.slice());
}

test "runtime subscriptions cancellation roots and rings cover branch behavior" {
    var state: State = .{};
    try std.testing.expect(!JobStatus.running.terminal());
    try std.testing.expect(JobStatus.cancelled.terminal());
    try std.testing.expectEqualStrings("failed", JobStatus.failed.text());

    const job = state.startJob("check", "zig ast-check src/main.zig", 100);
    try std.testing.expectEqualStrings("job-1", job.idSlice());
    try std.testing.expect(state.jobById("job-1") != null);
    try std.testing.expect(state.jobById("job-404") == null);
    const cancelled = state.cancelJob("job-1", "client requested").?;
    try std.testing.expectEqual(JobStatus.cancelled, cancelled.status);
    try std.testing.expectEqualStrings("client requested", cancelled.cancellation_reason.slice());
    const terminal_cancel = state.cancelJob("job-1", "audit").?;
    try std.testing.expectEqual(JobStatus.cancelled, terminal_cancel.status);
    try std.testing.expect(state.cancelJob("job-404", "none") == null);

    const failed_job = state.startJob("build", "zig build", 200);
    state.failJob(failed_job, "Timeout", 55);
    try std.testing.expectEqual(JobStatus.failed, failed_job.status);
    try std.testing.expectEqualStrings("error", failed_job.term.slice());
    try std.testing.expectEqualStrings("Timeout", failed_job.stderr_tail.slice());

    const sub = state.subscribe("zigars://jobs");
    try std.testing.expectEqualStrings("sub-1", sub.id.slice());
    try std.testing.expect(sub.active);
    try std.testing.expect(!state.unsubscribe("missing", "zigars://jobs").?.active);
    try std.testing.expect(state.unsubscribe("missing", null) == null);

    state.syncRoots("/tmp/project", &.{}, true);
    try std.testing.expectEqual(@as(usize, 1), state.root_count);
    try std.testing.expectEqualStrings("/tmp/project", state.roots[0].path.slice());
    state.syncRoots("/tmp/project", &.{ "/tmp/a", "/tmp/b", "/tmp/c" }, true);
    try std.testing.expectEqual(@as(usize, 3), state.root_count);
    try std.testing.expectEqualStrings("file:///tmp/a", state.roots[0].uri.slice());
    const preview = state.selectRoot("root-2", false).?;
    try std.testing.expect(!preview.selected);
    const selected = state.selectRoot("/tmp/b", true).?;
    try std.testing.expect(selected.selected);
    try std.testing.expectEqual(@as(usize, 1), state.selected_root);
    try std.testing.expect(state.selectRoot("root-missing", true) == null);

    const before_ring_events = state.event_count;
    var i: usize = 0;
    while (i < max_events + 3) : (i += 1) {
        state.appendEvent("job-1", "stdout", "stdout", "tail", "line", @intCast(i));
    }
    try std.testing.expectEqual(before_ring_events + max_events + 3, state.event_count);
    try std.testing.expectEqual(@as(usize, 0), ringIndex(1, max_events));
    try std.testing.expectEqual(@as(usize, 0), ringIndex(max_events + 1, max_events));

    var short: FixedString(4) = .{};
    short.set("abcdef");
    try std.testing.expect(short.truncated);
    try std.testing.expectEqualStrings("abcd", short.slice());
    short.setTail("xyzabcdef");
    try std.testing.expect(short.truncated);
    try std.testing.expectEqualStrings("cdef", short.slice());
    try std.testing.expectEqual(@as(usize, 4), short.capacity());
}

test "runtime rings overwrite oldest jobs and subscriptions" {
    var state: State = .{};

    var i: usize = 0;
    while (i < max_jobs + 1) : (i += 1) {
        _ = state.startJob("job", "zig build", 100);
    }
    try std.testing.expectEqual(@as(usize, max_jobs), state.job_count);
    try std.testing.expectEqualStrings("job-33", state.jobs[0].id.slice());

    i = 0;
    while (i < max_subscriptions + 1) : (i += 1) {
        _ = state.subscribe("zigars://jobs");
    }
    try std.testing.expectEqual(@as(usize, max_subscriptions), state.subscription_count);
    var expected_sub_id: [32]u8 = undefined;
    const expected = try std.fmt.bufPrint(&expected_sub_id, "sub-{d}", .{max_subscriptions + 1});
    try std.testing.expectEqualStrings(expected, state.subscriptions[0].id.slice());
}

test "runtime job ring evicts the oldest after max_jobs + 2 and keeps the newest retrievable" {
    var state: State = .{};

    // Push two past capacity. The pre-fix slot-0 churn loses job-33 (clobbered by
    // job-34) and never evicts the genuinely oldest entries.
    var i: usize = 0;
    while (i < max_jobs + 2) : (i += 1) {
        _ = state.startJob("job", "zig build", 100);
    }
    try std.testing.expectEqual(@as(usize, max_jobs), state.job_count);

    // Oldest two (job-1, job-2) are evicted; everything newer survives.
    try std.testing.expect(state.jobById("job-1") == null);
    try std.testing.expect(state.jobById("job-2") == null);
    var n: usize = 3;
    while (n <= max_jobs + 2) : (n += 1) {
        var id_buf: [32]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_buf, "job-{d}", .{n});
        try std.testing.expect(state.jobById(id) != null);
    }

    // The 33rd and 34th jobs (first two past capacity) remain retrievable by id.
    try std.testing.expect(state.jobById("job-33") != null);
    try std.testing.expect(state.jobById("job-34") != null);

    // created_sequence must be strictly increasing in job-number order, so a
    // tasks/list projection sorted by created_sequence yields oldest-to-newest.
    var previous_sequence: u64 = 0;
    n = 3;
    while (n <= max_jobs + 2) : (n += 1) {
        var id_buf: [32]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_buf, "job-{d}", .{n});
        const job = state.jobById(id).?;
        try std.testing.expect(job.created_sequence > previous_sequence);
        previous_sequence = job.created_sequence;
    }
}

test "runtime subscription ring evicts the oldest after max_subscriptions + 2" {
    var state: State = .{};

    var i: usize = 0;
    while (i < max_subscriptions + 2) : (i += 1) {
        _ = state.subscribe("zigars://jobs");
    }
    try std.testing.expectEqual(@as(usize, max_subscriptions), state.subscription_count);

    // Slot 1 now holds the newest subscription (sub-66), not a frozen old one;
    // the pre-fix slot-0 churn would clobber sub-65 and leave sub-2 pinned here.
    var expected_sub_id: [32]u8 = undefined;
    const expected = try std.fmt.bufPrint(&expected_sub_id, "sub-{d}", .{max_subscriptions + 2});
    try std.testing.expectEqualStrings(expected, state.subscriptions[1].id.slice());

    // The two slots that wrapped hold the two newest ids; the genuinely oldest
    // subscriptions (sub-1, sub-2) are gone rather than pinned forever.
    for (state.subscriptions[0..state.subscription_count]) |sub| {
        try std.testing.expect(!std.mem.eql(u8, sub.id.slice(), "sub-1"));
        try std.testing.expect(!std.mem.eql(u8, sub.id.slice(), "sub-2"));
    }
    var sub65_buf: [32]u8 = undefined;
    const sub65 = try std.fmt.bufPrint(&sub65_buf, "sub-{d}", .{max_subscriptions + 1});
    var found_sub65 = false;
    for (state.subscriptions[0..state.subscription_count]) |sub| {
        if (std.mem.eql(u8, sub.id.slice(), sub65)) found_sub65 = true;
    }
    try std.testing.expect(found_sub65);
}

test "cancelling a running job trips its owner token and stays cancelled" {
    var state: State = .{};
    var owner: cancellation.State = .{};
    const job = state.startOwnedJob("zig build", "zig build", 1000, owner.token());
    try std.testing.expect(!owner.token().isCancelled());

    const cancelled = state.cancelJob(job.id.slice(), "tasks/cancel").?;
    try std.testing.expectEqual(JobStatus.cancelled, cancelled.status);
    // The call that owns the job is told to stop, so its command is killed.
    try std.testing.expect(owner.token().isCancelled());
    try std.testing.expectEqualStrings("tasks/cancel", owner.token().reason());

    // The stopped command reports back; the terminal status must not change.
    state.failJob(job, "Cancelled", 12);
    try std.testing.expectEqual(JobStatus.cancelled, job.status);
    try std.testing.expect(!job.ok);
    try std.testing.expectEqualStrings("Cancelled", job.stderr_tail.slice());
    try std.testing.expectEqualStrings("cancelled", state.events[ringIndex(state.event_count, max_events)].event.slice());

    // A command that still exits cleanly after the cancel does not undo it.
    const racing = state.startOwnedJob("zig fmt", "zig fmt", 1000, .{});
    _ = state.cancelJob(racing.id.slice(), "zigars_job_cancel");
    state.finishJob(racing, .completed, true, 5, "exited", 0, "done", "", false, false);
    try std.testing.expectEqual(JobStatus.cancelled, racing.status);
    try std.testing.expect(!racing.ok);
    try std.testing.expectEqualStrings("done", racing.stdout_tail.slice());
}

test "finished jobs drop their owner token so a late cancel reaches no call" {
    var state: State = .{};
    var owner: cancellation.State = .{};
    const job = state.startOwnedJob("zig build", "zig build", 1000, owner.token());
    state.finishJob(job, .completed, true, 5, "exited", 0, "", "", false, false);

    const after = state.cancelJob(job.id.slice(), "too late").?;
    try std.testing.expectEqual(JobStatus.completed, after.status);
    try std.testing.expect(after.cancellation_requested);
    try std.testing.expect(!owner.token().isCancelled());

    var failed_owner: cancellation.State = .{};
    const failed = state.startOwnedJob("zig test", "zig test", 1000, failed_owner.token());
    state.failJob(failed, "Timeout", 9);
    try std.testing.expectEqual(JobStatus.failed, failed.status);
    _ = state.cancelJob(failed.id.slice(), "too late");
    try std.testing.expect(!failed_owner.token().isCancelled());
}

test "unsubscribe by uri deactivates every active subscription for it" {
    var state: State = .{};
    const first = state.subscribe("zigars://jobs");
    const second = state.subscribe("zigars://jobs");
    const other = state.subscribe("zigars://events");

    const removed = state.unsubscribe("", "zigars://jobs").?;
    try std.testing.expectEqualStrings("sub-1", removed.id.slice());
    try std.testing.expect(!first.active);
    try std.testing.expect(!second.active);
    try std.testing.expect(other.active);

    // Unsubscribing by id leaves a twin for the same uri alone.
    const third = state.subscribe("zigars://jobs");
    const fourth = state.subscribe("zigars://jobs");
    try std.testing.expectEqualStrings(third.id.slice(), state.unsubscribe(third.id.slice(), null).?.id.slice());
    try std.testing.expect(!third.active);
    try std.testing.expect(fourth.active);
    // The uri now names one active subscription: that one is deactivated and
    // reported, not an earlier already-inactive twin.
    try std.testing.expectEqualStrings(fourth.id.slice(), state.unsubscribe("", "zigars://jobs").?.id.slice());
    try std.testing.expect(!fourth.active);
}

test "roots keep each given path exactly, spaces and newlines included" {
    var state: State = .{};
    state.syncRoots("/repo", &.{ "/tmp/with space/dir", "", "/tmp/second" }, true);
    try std.testing.expectEqual(@as(usize, 2), state.root_count);
    try std.testing.expectEqualStrings("/tmp/with space/dir", state.roots[0].path.slice());
    try std.testing.expectEqualStrings("dir", state.roots[0].name.slice());
    // The URI is percent-encoded so it parses back to the same path.
    try std.testing.expectEqualStrings("file:///tmp/with%20space/dir", state.roots[0].uri.slice());
    try std.testing.expectEqualStrings("file:///tmp/second", state.roots[1].uri.slice());
    var uri_buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("file:///a%25b%23c%3Fd", fileUri(&uri_buf, "/a%b#c?d"));
    var small_buf: [10]u8 = undefined;
    try std.testing.expectEqualStrings("file://", fileUri(&small_buf, "/long path"));
    try std.testing.expectEqualStrings("/tmp/second", state.roots[1].path.slice());

    // A decoded path is one root even when it holds a newline, edge spaces,
    // or a literal `file://`: nothing re-splits or trims it.
    state.syncRoots("/repo", &.{ "/tmp/a\nb", " /tmp/edge ", "file://x" }, true);
    try std.testing.expectEqual(@as(usize, 3), state.root_count);
    try std.testing.expectEqualStrings("/tmp/a\nb", state.roots[0].path.slice());
    try std.testing.expectEqualStrings("file:///tmp/a%0Ab", state.roots[0].uri.slice());
    try std.testing.expectEqualStrings(" /tmp/edge ", state.roots[1].path.slice());
    try std.testing.expectEqualStrings("file://x", state.roots[2].path.slice());
}

test "jobs, their events, and cancels belong to the client that started them" {
    const Clients = struct {
        var current: u64 = 0;
        fn key() u64 {
            return current;
        }
    };
    var state: State = .{ .caller_key = &Clients.key };

    Clients.current = 7;
    var owner: cancellation.State = .{};
    const mine = state.startOwnedJob("zig build", "zig build", 1000, owner.token());
    Clients.current = 9;
    const theirs = state.startJob("zig test", "zig test", 1000);
    state.appendEvent("", "note", "status", "client 9 note", "", 0);

    // Client 7 sees only its own job and events.
    Clients.current = 7;
    try std.testing.expectEqual(@as(usize, 1), state.visibleJobCount());
    try std.testing.expectEqual(mine, state.visibleJobAt(0).?);
    try std.testing.expect(state.visibleJobAt(1) == null);
    try std.testing.expect(state.jobById(theirs.id.slice()) == null);
    try std.testing.expect(state.visibleEventAt(1) != null);
    try std.testing.expect(state.visibleEventAt(2) == null);
    try std.testing.expect(state.visibleEventAt(3) == null);
    // Its cancel cannot reach client 9's job.
    try std.testing.expect(state.cancelJob(theirs.id.slice(), "not yours") == null);
    try std.testing.expectEqual(JobStatus.running, theirs.status);
    try std.testing.expect(!theirs.cancellation_requested);

    // Client 9 likewise sees only its own, and cannot stop client 7's job.
    Clients.current = 9;
    try std.testing.expectEqual(@as(usize, 1), state.visibleJobCount());
    try std.testing.expectEqual(theirs, state.visibleJobAt(0).?);
    try std.testing.expect(state.jobById(mine.id.slice()) == null);
    try std.testing.expect(state.cancelJob(mine.id.slice(), "not yours") == null);
    try std.testing.expect(!owner.token().isCancelled());
    try std.testing.expect(state.visibleEventAt(2) != null);
    try std.testing.expect(state.visibleEventAt(3) != null);

    // The owner's cancel works, and the job's later events stay its own even
    // when another client's call records them.
    Clients.current = 7;
    try std.testing.expectEqual(JobStatus.cancelled, state.cancelJob(mine.id.slice(), "mine").?.status);
    try std.testing.expect(owner.token().isCancelled());
    Clients.current = 9;
    state.failJob(mine, "Cancelled", 4);
    try std.testing.expect(state.visibleEventAt(state.event_count) == null);
    Clients.current = 7;
    try std.testing.expect(state.visibleEventAt(state.event_count) != null);

    // Without a caller key every job is client 0's, so one client sees all.
    var shared: State = .{};
    _ = shared.startJob("a", "a", 1);
    _ = shared.startJob("b", "b", 1);
    try std.testing.expectEqual(@as(usize, 2), shared.visibleJobCount());
    try std.testing.expect(shared.jobById("job-2") != null);
}

test "a job failed without a reported duration records the time it ran" {
    var state: State = .{ .wall_clock = .{ .fixed_unix_ms = 1_000 } };
    const stopped = state.startJob("zig build", "zig build", 1000);
    _ = state.cancelJob(stopped.id.slice(), "zigars_job_cancel");
    state.wall_clock = .{ .fixed_unix_ms = 1_750 };
    state.failJob(stopped, "Cancelled", 0);
    try std.testing.expectEqual(JobStatus.cancelled, stopped.status);
    try std.testing.expectEqual(@as(i64, 750), stopped.duration_ms);
    try std.testing.expectEqual(@as(i64, 750), state.events[ringIndex(state.event_count, max_events)].elapsed_ms);

    // A reported duration wins over the measured one.
    const timed = state.startJob("zig test", "zig test", 1000);
    state.wall_clock = .{ .fixed_unix_ms = 9_000 };
    state.failJob(timed, "Timeout", 42);
    try std.testing.expectEqual(@as(i64, 42), timed.duration_ms);
}
