//! One client's `resources/subscribe` subscriptions, indexed like
//! `Server.subscribable_uris`. A leaf module with no server dependencies, so
//! the per-thread call scope (call_scope.zig) can hold an HTTP session's
//! table while resource_subscriptions.zig, which publishes the updates,
//! depends on the scope.
const std = @import("std");

/// Most resources that can be marked subscribable.
pub const max_subscribable = 8;

/// Subscriptions of one client. Guarded by the dispatch bookkeeping
/// (protocol) lock: one thread subscribes while another publishes updates.
pub const Table = struct {
    entries: [max_subscribable]Entry = @splat(.{}),

    pub const Entry = struct {
        active: bool = false,
        /// Digest of the content last reported to the client (or read when it subscribed).
        digest: u64 = 0,
    };

    /// True when any subscription is active.
    pub fn any(self: *const Table) bool {
        for (self.entries) |entry| if (entry.active) return true;
        return false;
    }
};

test "a table reports whether any subscription is active" {
    var table: Table = .{};
    try std.testing.expect(!table.any());
    table.entries[3] = .{ .active = true, .digest = 7 };
    try std.testing.expect(table.any());
}
