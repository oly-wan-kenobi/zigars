//! Cooperative cancellation primitives for request-scoped runtime work.
//! Callers check Token.isCancelled at yield points; no thread signaling is used.
//! Long blocking waits (subprocess output, client round trips) are bracketed by
//! Token.beginBlocking/endBlocking so the owner can release shared runtime
//! state for the duration of the wait.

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
    reason_buf: [160]u8 = [_]u8{0} ** 160,
    reason_len: usize = 0,
    /// Set by the owner before the token is handed out; never changed afterwards.
    blocking_hook: ?BlockingHook = null,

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
