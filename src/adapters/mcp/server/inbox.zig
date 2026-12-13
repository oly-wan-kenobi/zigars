//! Thread-safe FIFO of raw inbound JSON-RPC frames shared between the stdio
//! reader task (sole producer) and the message dispatcher (sole consumer).
//!
//! Every state change (push, close, explicit wake) bumps a futex-backed event
//! counter after the change is visible, so a waiter that samples `epoch()`
//! before checking its own predicates can never miss a wakeup: it either sees
//! the change when it checks, or the counter differs and its wait returns.
const std = @import("std");

/// Owned-frame queue with a closed flag and an event counter for wakeups.
pub const Inbox = struct {
    allocator: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    /// Owned frames in arrival order; `head` indexes the next frame to pop.
    frames: std.ArrayListUnmanaged([]const u8) = .empty,
    head: usize = 0,
    /// Lines the producer had to drop for their length that the consumer has
    /// not answered yet. They carry no bytes, so they are counted, not queued.
    dropped_lines: usize = 0,
    /// Set once the producer can deliver no further frames (EOF or read error).
    closed: bool = false,
    /// Incremented on every push, close, or wake; waiters futex-wait on it.
    events: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    /// Result of a bounded pop.
    pub const Pop = union(enum) {
        /// Caller-owned frame; free it with the inbox allocator.
        frame: []const u8,
        /// The producer closed the inbox and every frame has been consumed.
        closed,
        /// The timeout elapsed (or an unrelated wake arrived) with no frame.
        idle,
    };

    /// Creates an empty inbox whose frames are owned by `allocator`.
    pub fn init(allocator: std.mem.Allocator) Inbox {
        return .{ .allocator = allocator };
    }

    /// Frees every frame that was pushed but never popped.
    pub fn deinit(self: *Inbox) void {
        for (self.frames.items[self.head..]) |frame| self.allocator.free(frame);
        self.frames.deinit(self.allocator);
        self.* = undefined;
    }

    /// Appends an owned frame and wakes waiters. On error the caller still owns
    /// `frame`. Frames pushed after `close` are rejected the same way.
    pub fn push(self: *Inbox, io: std.Io, frame: []const u8) error{ OutOfMemory, Closed }!void {
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.closed) return error.Closed;
            // Compact consumed slots before growing so a long-lived inbox does
            // not retain an ever-growing prefix of popped entries.
            if (self.head > 0 and self.head == self.frames.items.len) {
                self.frames.clearRetainingCapacity();
                self.head = 0;
            }
            try self.frames.append(self.allocator, frame);
        }
        self.wake(io);
    }

    /// Records that the producer dropped one over-long line and wakes waiters,
    /// so the consumer can tell the client (`takeDroppedLine`).
    pub fn noteDroppedLine(self: *Inbox, io: std.Io) void {
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            self.dropped_lines += 1;
        }
        self.wake(io);
    }

    /// Claims one dropped-line notice; false when none is waiting.
    pub fn takeDroppedLine(self: *Inbox, io: std.Io) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.dropped_lines == 0) return false;
        self.dropped_lines -= 1;
        return true;
    }

    /// Marks the inbox closed; queued frames stay poppable.
    pub fn close(self: *Inbox, io: std.Io) void {
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            self.closed = true;
        }
        self.wake(io);
    }

    /// Wakes every waiter without changing queue contents. Producers outside
    /// the inbox (a finished worker, a released runtime lock) use this to make
    /// the dispatcher re-check its own predicates.
    pub fn wake(self: *Inbox, io: std.Io) void {
        _ = self.events.fetchAdd(1, .release);
        io.futexWake(u32, &self.events.raw, std.math.maxInt(u32));
    }

    /// Samples the event counter; pass the value to `wait`.
    pub fn epoch(self: *Inbox) u32 {
        return self.events.load(.acquire);
    }

    /// Blocks until the event counter moves past `observed` or `timeout`
    /// elapses. Spurious returns are possible; callers re-check predicates.
    pub fn wait(self: *Inbox, io: std.Io, observed: u32, timeout: std.Io.Timeout) void {
        switch (timeout) {
            .none => io.futexWaitUncancelable(u32, &self.events.raw, observed),
            else => io.futexWaitTimeout(u32, &self.events.raw, observed, timeout) catch {},
        }
    }

    /// Removes and returns the oldest frame, or null when none is queued.
    pub fn tryPop(self: *Inbox, io: std.Io) ?[]const u8 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.popLocked();
    }

    /// True once the producer closed the inbox and every frame and every
    /// dropped-line notice was consumed.
    pub fn drained(self: *Inbox, io: std.Io) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.closed and self.head == self.frames.items.len and self.dropped_lines == 0;
    }

    /// Pops the oldest frame, waiting up to `timeout_ms` (null waits forever)
    /// for one to arrive. Returns `.idle` on timeout or on an unrelated wake so
    /// callers can service other events; `.closed` once nothing more can come.
    pub fn popWait(self: *Inbox, io: std.Io, timeout_ms: ?u64) Pop {
        const observed = self.epoch();
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.popLocked()) |frame| return .{ .frame = frame };
            if (self.closed) return .closed;
        }
        self.wait(io, observed, timeoutFromMs(timeout_ms));
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.popLocked()) |frame| return .{ .frame = frame };
        if (self.closed) return .closed;
        return .idle;
    }

    fn popLocked(self: *Inbox) ?[]const u8 {
        if (self.head >= self.frames.items.len) return null;
        const frame = self.frames.items[self.head];
        self.head += 1;
        if (self.head == self.frames.items.len) {
            self.frames.clearRetainingCapacity();
            self.head = 0;
        }
        return frame;
    }
};

/// Converts an optional millisecond budget into an `std.Io.Timeout`.
pub fn timeoutFromMs(timeout_ms: ?u64) std.Io.Timeout {
    const ms = timeout_ms orelse return .none;
    const clamped: i64 = @intCast(@min(ms, @as(u64, std.math.maxInt(i32))));
    return .{ .duration = .{ .clock = .awake, .raw = std.Io.Duration.fromMilliseconds(@max(1, clamped)) } };
}
