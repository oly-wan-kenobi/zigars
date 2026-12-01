//! Session table for the Streamable HTTP transport. A successful `initialize`
//! mints a session with a cryptographically random id that the client echoes
//! in `Mcp-Session-Id`; each session owns its MCP lifecycle (handshake state,
//! client info and capabilities, log level) while the tool runtime stays
//! shared. The table is bounded: creating a session when it is full evicts the
//! least recently used one, whose later requests then get 404 and re-initialize.
//! Callers serialize every operation (the HTTP runner holds its dispatch lock).
const std = @import("std");

/// Length of a server-issued session id: 16 random bytes as lowercase hex.
pub const id_len: usize = 32;

/// Maximum number of live sessions before the least recently used is evicted.
pub const max_sessions: usize = 64;

/// Session table over the server's lifecycle type, which must provide a
/// default value and `deinit(*Lifecycle, std.mem.Allocator)`.
pub fn Table(comptime Lifecycle: type) type {
    return struct {
        slots: [max_sessions]?Session = [_]?Session{null} ** max_sessions,
        /// Monotonic use counter backing least-recently-used eviction.
        tick: u64 = 0,

        const Self = @This();

        /// One live session.
        pub const Session = struct {
            id: [id_len]u8,
            lifecycle: Lifecycle = .{},
            last_used: u64 = 0,
        };

        /// Mints a session with a fresh random id, evicting the least recently
        /// used session when the table is full. Fails only when the platform
        /// cannot supply secure randomness.
        pub fn create(self: *Self, io: std.Io, allocator: std.mem.Allocator) error{EntropyUnavailable}!*Session {
            var raw: [id_len / 2]u8 = undefined;
            io.randomSecure(&raw) catch return error.EntropyUnavailable;
            const slot = self.freeSlot() orelse self.evictLeastRecent(allocator);
            slot.* = .{ .id = std.fmt.bytesToHex(raw, .lower), .last_used = self.nextTick() };
            return &slot.*.?;
        }

        /// Looks up a session by the id a client sent and marks it used.
        pub fn find(self: *Self, id: []const u8) ?*Session {
            if (id.len != id_len) return null;
            for (&self.slots) |*slot| {
                const session = &(slot.* orelse continue);
                if (std.crypto.timing_safe.eql([id_len]u8, session.id, id[0..id_len].*)) {
                    session.last_used = self.nextTick();
                    return session;
                }
            }
            return null;
        }

        /// Ends a session and frees its lifecycle.
        pub fn remove(self: *Self, allocator: std.mem.Allocator, session: *Session) void {
            for (&self.slots) |*slot| {
                if (slot.*) |*live| {
                    if (live == session) {
                        live.lifecycle.deinit(allocator);
                        slot.* = null;
                        return;
                    }
                }
            }
        }

        /// Number of live sessions.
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

        /// Frees the least recently used session and returns its now-empty slot.
        fn evictLeastRecent(self: *Self, allocator: std.mem.Allocator) *?Session {
            var oldest: *?Session = &self.slots[0];
            for (&self.slots) |*slot| {
                if (slot.*.?.last_used < oldest.*.?.last_used) oldest = slot;
            }
            oldest.*.?.lifecycle.deinit(allocator);
            oldest.* = null;
            return oldest;
        }

        fn nextTick(self: *Self) u64 {
            self.tick += 1;
            return self.tick;
        }
    };
}
