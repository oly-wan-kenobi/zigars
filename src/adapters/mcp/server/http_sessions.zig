//! Session table for the Streamable HTTP transport. A successful `initialize`
//! mints a session with a cryptographically random id that the client echoes
//! in `Mcp-Session-Id`; each session owns its MCP lifecycle (handshake state,
//! client info and capabilities, log level) while the tool runtime stays
//! shared, plus a `call_scope.SessionLink` that is never swapped (resource
//! subscriptions, running tool calls, the channel to its GET stream, and
//! mirrors of the lifecycle fields readable without the dispatch lock).
//!
//! A request that may wait outside the dispatch lock (a tool call in a
//! blocking section, an open GET stream) pins its session: a pinned session is
//! never evicted, and removing it (DELETE) only marks it closing, so lookups
//! stop finding it while the pinned work finishes; the last unpin frees it.
//! The table is bounded: creating a session when it is full evicts the least
//! recently used unpinned one, whose later requests then get 404 and
//! re-initialize. Callers serialize every operation (the HTTP runner holds its
//! dispatch lock).
const std = @import("std");

const call_scope = @import("call_scope.zig");

/// Length of a server-issued session id: 16 random bytes as lowercase hex.
pub const id_len: usize = 32;

/// Maximum number of live sessions before the least recently used is evicted.
pub const max_sessions: usize = 64;

/// Session table over the server's lifecycle type, which must provide a
/// default value and `deinit(*Lifecycle, std.mem.Allocator)`.
pub fn Table(comptime Lifecycle: type) type {
    return struct {
        slots: [max_sessions]?Session = @splat(null),
        /// Monotonic use counter backing least-recently-used eviction.
        tick: u64 = 0,
        /// Last session uid handed out; uids are never reused.
        last_uid: u64 = 0,

        const Self = @This();

        /// One live session.
        pub const Session = struct {
            id: [id_len]u8,
            lifecycle: Lifecycle = .{},
            last_used: u64 = 0,
            link: call_scope.SessionLink = .{},
            /// Requests and streams that use the session outside the lock.
            pins: u32 = 0,
            /// Ended (DELETE) while pinned: no longer found, freed at the last unpin.
            closing: bool = false,
            /// POST requests of this session answered with an SSE stream right now.
            post_streams: u32 = 0,
        };

        /// Mints a session with a fresh random id, evicting the least recently
        /// used unpinned session when the table is full. Fails when the
        /// platform cannot supply secure randomness, or when every session is
        /// pinned (more pinned work than the table holds).
        pub fn create(self: *Self, io: std.Io, allocator: std.mem.Allocator) error{ EntropyUnavailable, TableFull }!*Session {
            var raw: [id_len / 2]u8 = undefined;
            io.randomSecure(&raw) catch return error.EntropyUnavailable;
            const slot = self.freeSlot() orelse self.evictLeastRecent(allocator) orelse return error.TableFull;
            self.last_uid += 1;
            slot.* = .{ .id = std.fmt.bytesToHex(raw, .lower), .last_used = self.nextTick() };
            slot.*.?.link.uid = self.last_uid;
            return &slot.*.?;
        }

        /// Looks up an open session by the id a client sent and marks it used.
        pub fn find(self: *Self, id: []const u8) ?*Session {
            if (id.len != id_len) return null;
            for (&self.slots) |*slot| {
                const session = &(slot.* orelse continue);
                if (session.closing) continue;
                if (std.crypto.timing_safe.eql([id_len]u8, session.id, id[0..id_len].*)) {
                    session.last_used = self.nextTick();
                    return session;
                }
            }
            return null;
        }

        /// Ends a session: frees it now, or, while pinned, marks it closing
        /// so the last `unpin` frees it. Returns whether it was freed now.
        pub fn remove(self: *Self, allocator: std.mem.Allocator, session: *Session) bool {
            if (session.pins > 0) {
                session.closing = true;
                return false;
            }
            for (&self.slots) |*slot| {
                if (slot.*) |*live| {
                    if (live == session) {
                        live.lifecycle.deinit(allocator);
                        slot.* = null;
                        return true;
                    }
                }
            }
            return false;
        }

        /// Keeps `session` alive until the matching `unpin`.
        pub fn pin(_: *Self, session: *Session) void {
            session.pins += 1;
        }

        /// Releases a `pin`; frees a session that was removed meanwhile.
        pub fn unpin(self: *Self, allocator: std.mem.Allocator, session: *Session) void {
            std.debug.assert(session.pins > 0);
            session.pins -= 1;
            if (session.pins == 0 and session.closing) _ = self.remove(allocator, session);
        }

        /// Number of live sessions, closing ones included.
        pub fn count(self: *const Self) usize {
            var live: usize = 0;
            for (self.slots) |slot| {
                if (slot != null) live += 1;
            }
            return live;
        }

        /// Ends every session.
        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            for (&self.slots) |*slot| {
                if (slot.*) |*live| live.lifecycle.deinit(allocator);
                slot.* = null;
            }
        }

        fn freeSlot(self: *Self) ?*?Session {
            for (&self.slots) |*slot| {
                if (slot.* == null) return slot;
            }
            return null;
        }

        /// Frees the least recently used unpinned session and returns its
        /// now-empty slot; null when every session is pinned.
        fn evictLeastRecent(self: *Self, allocator: std.mem.Allocator) ?*?Session {
            var oldest: ?*?Session = null;
            for (&self.slots) |*slot| {
                const session = &(slot.* orelse continue);
                if (session.pins > 0) continue;
                if (oldest == null or session.last_used < oldest.?.*.?.last_used) oldest = slot;
            }
            const victim = oldest orelse return null;
            victim.*.?.lifecycle.deinit(allocator);
            victim.* = null;
            return victim;
        }

        fn nextTick(self: *Self) u64 {
            self.tick += 1;
            return self.tick;
        }
    };
}
