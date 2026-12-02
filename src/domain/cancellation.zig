//! Cooperative cancellation primitives for request-scoped runtime work.
//! Callers check Token.isCancelled at yield points; no thread signaling is used.
//! Long blocking waits (subprocess output, client round trips) are bracketed by
//! Token.beginBlocking/endBlocking so the owner can release shared runtime
//! state for the duration of the wait. Work that waits on a subprocess also
//! reports ProgressSample values through Token.reportProgress, which the owner
//! may turn into client-visible progress; a build that reports its steps
//! sends a StepProgress inside the sample.

const std = @import("std");

/// Process-local cancellation token visible to cooperative runtime work.
/// The token is intentionally small and borrowed; the owner (State) must outlive
/// every copy of the token derived from it.
pub const Token = struct {
    ptr: ?*anyopaque = null,
    vtable: ?*const VTable = null,

    /// VTable interface; implementations must be thread-safe if the token
    /// crosses thread boundaries. The built-in State is: `requested` is atomic
    /// and the blocking hooks run on the thread that owns the token.
    pub const VTable = struct {
        is_cancelled: *const fn (*anyopaque) bool,
        reason: *const fn (*anyopaque) []const u8,
        /// Optional: called before a long blocking wait that touches no shared
        /// runtime state. Must be paired with `end_blocking`.
        begin_blocking: ?*const fn (*anyopaque) void = null,
        /// Optional: called after the blocking wait, before shared state is touched again.
        end_blocking: ?*const fn (*anyopaque) void = null,
        /// Optional: receives progress samples from work that polls a subprocess.
        report_progress: ?*const fn (*anyopaque, ProgressSample) void = null,
    };

    /// Returns true when cancellation has been requested.
    pub fn isCancelled(self: Token) bool {
        const vtable = self.vtable orelse return false;
        const ptr = self.ptr orelse return false;
        return vtable.is_cancelled(ptr);
    }

    /// Returns the cancellation reason, or an empty string when none was set.
    /// The returned slice is valid only while the backing State is alive.
    pub fn reason(self: Token) []const u8 {
        const vtable = self.vtable orelse return "";
        const ptr = self.ptr orelse return "";
        return vtable.reason(ptr);
    }

    /// Announces that the caller is about to block (for example, waiting on a
    /// subprocess) without touching shared runtime state until `endBlocking`.
    /// A no-op for tokens without a blocking hook.
    pub fn beginBlocking(self: Token) void {
        const vtable = self.vtable orelse return;
        const ptr = self.ptr orelse return;
        if (vtable.begin_blocking) |begin| begin(ptr);
    }

    /// Ends a section opened by `beginBlocking`; the caller may touch shared
    /// runtime state again once this returns.
    pub fn endBlocking(self: Token) void {
        const vtable = self.vtable orelse return;
        const ptr = self.ptr orelse return;
        if (vtable.end_blocking) |end| end(ptr);
    }

    /// Reports how a running subprocess is doing. Called often (every poll of
    /// the subprocess); the owner decides how often to pass it on. A no-op for
    /// tokens without a progress hook.
    pub fn reportProgress(self: Token, sample: ProgressSample) void {
        const vtable = self.vtable orelse return;
        const ptr = self.ptr orelse return;
        if (vtable.report_progress) |report| report(ptr, sample);
    }
};

/// Snapshot of a running subprocess, reported while the caller waits on it.
/// `argv` is borrowed for the duration of the report call.
pub const ProgressSample = struct {
    argv: []const []const u8,
    /// Time since the subprocess started.
    elapsed_ms: u64,
    /// Complete lines (newline count) and bytes captured so far per stream.
    stdout_lines: u64 = 0,
    stderr_lines: u64 = 0,
    stdout_bytes: u64 = 0,
    stderr_bytes: u64 = 0,
    /// Set when the work reports finished build steps (the Zig build server
    /// protocol) instead of subprocess output; the owner then reports step
    /// counts rather than elapsed time.
    step: ?StepProgress = null,
};

/// One finished build step out of the steps a build will finish.
/// `name` and `status` are borrowed for the duration of the report call.
pub const StepProgress = struct {
    /// Steps finished so far, this one included.
    completed: u32,
    /// Steps the build finishes in total (the closure of the requested steps).
    total: u32,
    name: []const u8,
    /// `success`, `failure`, `skipped`, ...
    status: []const u8,
};

/// Owner callback that receives progress samples on the token holder's thread.
/// `context` is borrowed and must outlive the State that carries the hook.
pub const ProgressHook = struct {
    context: *anyopaque,
    report: *const fn (*anyopaque, ProgressSample) void,
};

/// Optional owner callbacks run around blocking sections of the token holder.
/// `context` is borrowed and must outlive the State that carries the hook.
pub const BlockingHook = struct {
    context: *anyopaque,
    begin: *const fn (*anyopaque) void,
    end: *const fn (*anyopaque) void,
};

/// Mutable backing state for one request-scoped cancellation token.
/// Allocated on the stack by the request handler; the token() projection is passed
/// to workers. reason_buf is fixed-size to avoid allocation on the cancellation path.
///
/// `requested` is atomic so a flip on one thread (e.g. the message loop reading a
/// `notifications/cancelled` while a tool runs on a worker thread) is observed by
/// the cooperative poll on the other thread. The reason bytes are written before
/// the release-store of `requested`; a reader that sees `requested == true` via an
/// acquire-load therefore also sees the reason, so they need no separate sync.
pub const State = struct {
    requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    // 160 bytes covers typical MCP cancellation reason strings without heap allocation.
    reason_buf: [160]u8 = @splat(0),
    reason_len: usize = 0,
    /// Set by the owner before the token is handed out; never changed afterwards.
    blocking_hook: ?BlockingHook = null,
    /// Set by the owner before the token is handed out; never changed afterwards.
    progress_hook: ?ProgressHook = null,

    /// Projects this state as a borrowed token.
    /// The token must not outlive this State instance.
    pub fn token(self: *State) Token {
        // Keep this logic centralized so callers observe one consistent behavior path.
        return .{
            .ptr = self,
            .vtable = &.{
                .is_cancelled = isCancelled,
                .reason = reason,
                .begin_blocking = beginBlocking,
                .end_blocking = endBlocking,
                .report_progress = reportProgress,
            },
        };
    }

    /// Marks the request as cancelled, retaining a bounded reason string.
    /// Excess bytes beyond reason_buf capacity are silently truncated.
    /// Once requested, the flag is never cleared; cancellation is one-way.
    pub fn request(self: *State, value: []const u8) void {
        // First request wins: a second flip must not rewrite reason bytes a
        // reader may already be using after observing `requested == true`.
        if (self.requested.load(.acquire)) return;
        const copy_len = @min(value.len, self.reason_buf.len);
        @memcpy(self.reason_buf[0..copy_len], value[0..copy_len]);
        self.reason_len = copy_len;
        // Release so the reason write above is visible to any thread that later
        // observes `requested == true` with an acquire-load.
        self.requested.store(true, .release);
    }

    fn isCancelled(ptr: *anyopaque) bool {
        const self: *State = @ptrCast(@alignCast(ptr));
        return self.requested.load(.acquire);
    }

    fn reason(ptr: *anyopaque) []const u8 {
        const self: *State = @ptrCast(@alignCast(ptr));
        return self.reason_buf[0..self.reason_len];
    }

    fn beginBlocking(ptr: *anyopaque) void {
        const self: *State = @ptrCast(@alignCast(ptr));
        const hook = self.blocking_hook orelse return;
        hook.begin(hook.context);
    }

    fn endBlocking(ptr: *anyopaque) void {
        const self: *State = @ptrCast(@alignCast(ptr));
        const hook = self.blocking_hook orelse return;
        hook.end(hook.context);
    }

    fn reportProgress(ptr: *anyopaque, sample: ProgressSample) void {
        const self: *State = @ptrCast(@alignCast(ptr));
        const hook = self.progress_hook orelse return;
        hook.report(hook.context, sample);
    }
};

test "cancellation token reports bounded reason" {
    var state = State{};
    const token_value = state.token();
    try std.testing.expect(!token_value.isCancelled());
    state.request("client requested cancellation");
    try std.testing.expect(token_value.isCancelled());
    try std.testing.expectEqualStrings("client requested cancellation", token_value.reason());
    // The first reason sticks; later requests do not rewrite it.
    state.request("second reason");
    try std.testing.expectEqualStrings("client requested cancellation", token_value.reason());
}

test "blocking hooks run only when the owner installs them" {
    const Counter = struct {
        begins: usize = 0,
        ends: usize = 0,

        fn begin(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.begins += 1;
        }

        fn end(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.ends += 1;
        }
    };

    // A default token and a hook-less state are both inert.
    const empty: Token = .{};
    empty.beginBlocking();
    empty.endBlocking();
    var plain = State{};
    plain.token().beginBlocking();
    plain.token().endBlocking();

    var counter: Counter = .{};
    var hooked = State{ .blocking_hook = .{ .context = &counter, .begin = Counter.begin, .end = Counter.end } };
    const token_value = hooked.token();
    token_value.beginBlocking();
    token_value.endBlocking();
    try std.testing.expectEqual(@as(usize, 1), counter.begins);
    try std.testing.expectEqual(@as(usize, 1), counter.ends);
}

test "progress samples reach the owner hook only when one is installed" {
    const Recorder = struct {
        reports: usize = 0,
        last_stderr_lines: u64 = 0,

        fn report(ctx: *anyopaque, sample: ProgressSample) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.reports += 1;
            self.last_stderr_lines = sample.stderr_lines;
        }
    };
    const sample: ProgressSample = .{ .argv = &.{ "zig", "build" }, .elapsed_ms = 2500, .stderr_lines = 7 };

    const empty: Token = .{};
    empty.reportProgress(sample);
    var plain = State{};
    plain.token().reportProgress(sample);

    var recorder: Recorder = .{};
    var hooked = State{ .progress_hook = .{ .context = &recorder, .report = Recorder.report } };
    hooked.token().reportProgress(sample);
    try std.testing.expectEqual(@as(usize, 1), recorder.reports);
    try std.testing.expectEqual(@as(u64, 7), recorder.last_stderr_lines);
}
