//! Builds the environments handed to spawned commands from the shared
//! allowlist policy in src/domain/process_env.zig. Bootstrap builds one
//! `ChildEnv` at startup from the parent environment; every command runner
//! and backend spawn borrows its maps for the server lifetime.
const std = @import("std");
const builtin = @import("builtin");

const process_env = @import("../../domain/process_env.zig");

/// Environment names compare case-insensitively on Windows.
const names_case_insensitive = builtin.os.tag == .windows;

/// Environment map type used for child processes.
pub const Map = std.process.Environ.Map;

/// Returns an owned map holding only the allowlisted variables of `parent`.
/// A null parent yields an empty map (fail-closed). Caller must `deinit` it.
pub fn allowlisted(allocator: std.mem.Allocator, parent: ?*const Map) !Map {
    var map = Map.init(allocator);
    errdefer map.deinit();
    const source = parent orelse return map;
    var it = source.iterator();
    while (it.next()) |entry| {
        if (process_env.isAllowedFor(entry.key_ptr.*, names_case_insensitive)) try map.put(entry.key_ptr.*, entry.value_ptr.*);
    }
    return map;
}

/// Child environments precomputed for one server lifetime.
pub const ChildEnv = struct {
    mode: process_env.Mode,
    /// Owned allowlist-only copy of the parent environment.
    allowlist_map: Map,

    /// Builds the allowlisted map from `parent`; `mode` decides what
    /// zigars-managed commands receive (see `forManagedCommands`).
    pub fn init(allocator: std.mem.Allocator, parent: ?*const Map, mode: process_env.Mode) !ChildEnv {
        return .{ .mode = mode, .allowlist_map = try allowlisted(allocator, parent) };
    }

    /// Frees the owned allowlist map.
    pub fn deinit(self: *ChildEnv) void {
        self.allowlist_map.deinit();
        self.* = undefined;
    }

    /// Environment for zigars-managed commands (toolchain, backends, project
    /// builds): the allowlist map, or null to inherit the full parent
    /// environment when the server was started with `--inherit-env`.
    pub fn forManagedCommands(self: *const ChildEnv) ?*const Map {
        return switch (self.mode) {
            .allowlist => &self.allowlist_map,
            .inherit => null,
        };
    }

    /// Environment for agent-chosen commands: always the allowlist map, even
    /// under `--inherit-env`.
    pub fn forUntrustedCommands(self: *const ChildEnv) *const Map {
        return &self.allowlist_map;
    }
};

test "allowlisted copies only allowlisted parent variables" {
    const allocator = std.testing.allocator;
    var parent = Map.init(allocator);
    defer parent.deinit();
    try parent.put("PATH", "/usr/bin");
    try parent.put("HOME", "/home/dev");
    try parent.put("LC_ALL", "C.UTF-8");
    try parent.put("ZIG_GLOBAL_CACHE_DIR", "/cache/zig");
    try parent.put("GITHUB_TOKEN", "leak-me");
    try parent.put("AWS_SECRET_ACCESS_KEY", "leak-me-too");
    try parent.put("SSH_AUTH_SOCK", "/tmp/agent.sock");

    var map = try allowlisted(allocator, &parent);
    defer map.deinit();
    try std.testing.expectEqual(@as(usize, 4), map.count());
    try std.testing.expectEqualStrings("/usr/bin", map.get("PATH").?);
    try std.testing.expectEqualStrings("/home/dev", map.get("HOME").?);
    try std.testing.expectEqualStrings("C.UTF-8", map.get("LC_ALL").?);
    try std.testing.expectEqualStrings("/cache/zig", map.get("ZIG_GLOBAL_CACHE_DIR").?);
    try std.testing.expect(map.get("GITHUB_TOKEN") == null);
    try std.testing.expect(map.get("AWS_SECRET_ACCESS_KEY") == null);
    try std.testing.expect(map.get("SSH_AUTH_SOCK") == null);
}

test "allowlisted without a parent environment is empty" {
    var map = try allowlisted(std.testing.allocator, null);
    defer map.deinit();
    try std.testing.expectEqual(@as(usize, 0), map.count());
}

test "child env modes select managed and untrusted environments" {
    const allocator = std.testing.allocator;
    var parent = Map.init(allocator);
    defer parent.deinit();
    try parent.put("PATH", "/usr/bin");
    try parent.put("API_KEY", "secret");

    var scrubbed = try ChildEnv.init(allocator, &parent, .allowlist);
    defer scrubbed.deinit();
    const managed = scrubbed.forManagedCommands().?;
    try std.testing.expect(managed.get("API_KEY") == null);
    try std.testing.expectEqualStrings("/usr/bin", managed.get("PATH").?);
    try std.testing.expect(scrubbed.forUntrustedCommands().get("API_KEY") == null);

    var inherited = try ChildEnv.init(allocator, &parent, .inherit);
    defer inherited.deinit();
    // Null means "inherit the parent environment" at spawn time.
    try std.testing.expect(inherited.forManagedCommands() == null);
    // Agent-chosen commands stay scrubbed even under --inherit-env.
    try std.testing.expect(inherited.forUntrustedCommands().get("API_KEY") == null);
    try std.testing.expectEqualStrings("/usr/bin", inherited.forUntrustedCommands().get("PATH").?);
}

test "allowlisted propagates allocation failures without leaking" {
    var parent = Map.init(std.testing.allocator);
    defer parent.deinit();
    try parent.put("PATH", "/usr/bin");
    try parent.put("HOME", "/home/dev");
    for (0..8) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        var map = allowlisted(failing.allocator(), &parent) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        map.deinit();
    }
}
