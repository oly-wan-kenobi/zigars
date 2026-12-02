//! Fake implementation of the `ports.ToolchainVersionProbe` port.
//! Returns one configured answer for every lookup and records the requested
//! modes, so tests can assert that cache-only callers never ask to probe.

const std = @import("std");

const ports = @import("../../app/ports.zig");

const Allocator = std.mem.Allocator;

/// ToolchainVersionProbe fake with a fixed answer and recorded modes.
pub const FakeToolchainVersion = struct {
    /// Parser release reported with every answer.
    parser_version: []const u8 = "0.17.1",
    /// Version returned with status `fresh` (or `cached` for cache-only calls).
    version: ?[]const u8 = null,
    /// Reason returned with status `unavailable` when `version` is null.
    unavailable_reason: ?[]const u8 = null,
    /// When set, every lookup fails with this port error.
    fail_with: ?ports.PortError = null,
    /// When true, cache-only lookups report `not_probed`.
    cache_empty: bool = false,
    probe_calls: usize = 0,
    cached_only_calls: usize = 0,

    const Self = @This();

    /// Exposes this fake through the ToolchainVersionProbe vtable.
    pub fn port(self: *Self) ports.ToolchainVersionProbe {
        return .{ .ptr = self, .vtable = &.{ .zig_version = zigVersion } };
    }

    /// Returns the configured answer with owned strings.
    fn zigVersion(ptr: *anyopaque, allocator: Allocator, request: ports.ToolchainVersionRequest) ports.PortError!ports.ToolchainVersionResult {
        const self: *Self = @ptrCast(@alignCast(ptr));
        switch (request.mode) {
            .probe => self.probe_calls += 1,
            .cached_only => self.cached_only_calls += 1,
        }
        if (self.fail_with) |err| return err;
        if (request.mode == .cached_only and self.cache_empty) return .{ .status = .not_probed, .parser_version = self.parser_version };
        if (self.version) |version| return .{
            .status = if (request.mode == .cached_only) .cached else .fresh,
            .parser_version = self.parser_version,
            .version = try allocator.dupe(u8, version),
            .owns_memory = true,
        };
        return .{
            .status = .unavailable,
            .parser_version = self.parser_version,
            .unavailable_reason = try allocator.dupe(u8, self.unavailable_reason orelse "FileNotFound"),
            .owns_memory = true,
        };
    }
};

test "toolchain version fake answers by mode" {
    var fake: FakeToolchainVersion = .{ .version = "0.16.0" };
    const probed = try fake.port().zigVersion(std.testing.allocator, .{});
    defer probed.deinit(std.testing.allocator);
    try std.testing.expectEqual(.fresh, probed.status);
    try std.testing.expectEqualStrings("0.16.0", probed.version.?);

    fake.cache_empty = true;
    const cached = try fake.port().zigVersion(std.testing.allocator, .{ .mode = .cached_only });
    defer cached.deinit(std.testing.allocator);
    try std.testing.expectEqual(.not_probed, cached.status);
    try std.testing.expectEqual(@as(usize, 1), fake.probe_calls);
    try std.testing.expectEqual(@as(usize, 1), fake.cached_only_calls);

    var missing: FakeToolchainVersion = .{};
    const unavailable = try missing.port().zigVersion(std.testing.allocator, .{});
    defer unavailable.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("FileNotFound", unavailable.unavailable_reason.?);

    var failing: FakeToolchainVersion = .{ .fail_with = error.Unavailable };
    try std.testing.expectError(error.Unavailable, failing.port().zigVersion(std.testing.allocator, .{}));
}
