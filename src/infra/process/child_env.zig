//! Builds the environments handed to spawned commands from the shared
//! allowlist policy in src/domain/process_env.zig. Bootstrap builds one
//! `ChildEnv` at startup from the parent environment; every command runner
//! and backend spawn borrows its maps for the server lifetime.
const std = @import("std");
const builtin = @import("builtin");

const ports = @import("../../app/ports.zig");
const process_env = @import("../../domain/process_env.zig");
const process_tree = @import("process_tree.zig");

/// Environment names compare case-insensitively on Windows.
const names_case_insensitive = builtin.os.tag == .windows;

/// Environment map type used for child processes.
pub const Map = std.process.Environ.Map;

/// Returns an owned map holding only the allowlisted variables of `parent`.
/// A null parent yields an empty map (fail-closed). On POSIX, PATH keeps
/// only its absolute entries (see `putTrustedSearchPath`). Caller must
/// `deinit` it.
pub fn allowlisted(allocator: std.mem.Allocator, parent: ?*const Map) !Map {
    var map = Map.init(allocator);
    errdefer map.deinit();
    const source = parent orelse return map;
    var it = source.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        if (!process_env.isAllowedFor(name, names_case_insensitive)) continue;
        if (!names_case_insensitive and std.mem.eql(u8, name, "PATH")) {
            try putTrustedSearchPath(allocator, &map, entry.value_ptr.*);
            continue;
        }
        try map.put(name, entry.value_ptr.*);
    }
    return map;
}

/// Puts `path` into `map` as PATH without its empty and relative entries. A
/// child runs in the workspace, so a program it looks up by name (ZLS finding
/// `zig`, a build step running a tool) would otherwise be found inside the
/// workspace. PATH is left out when no entry remains, because an empty PATH
/// means "the current directory" to some program lookups.
fn putTrustedSearchPath(allocator: std.mem.Allocator, map: *Map, path: []const u8) !void {
    const trusted = try process_env.trustedSearchPath(allocator, path);
    defer allocator.free(trusted);
    if (trusted.len == 0) return;
    try map.put("PATH", trusted);
}

/// Makes every spawn find a program given by bare name (`zig`, `zls`, a
/// backend) in the absolute entries of the parent PATH only, or of std's
/// default search path when the parent has none, which is the PATH std itself
/// would search (see `process_tree.setExecutableSearchPath`). Call once at
/// startup, before any command runs; `parent` must outlive every spawn.
pub fn useParentSearchPath(parent: ?*const Map) void {
    const path = if (parent) |map| map.get("PATH") else null;
    process_tree.setExecutableSearchPath(path orelse std.Io.Threaded.default_PATH);
}

/// Returns an owned copy of `base` whose `TRACEPARENT` and `TRACESTATE` are
/// the request's trace context (`TRACESTATE` removed when it has none), so a
/// spawned command joins the caller's trace instead of a trace inherited from
/// the server environment. A null `base` yields only the two trace variables.
/// Caller must `deinit` it.
pub fn withTrace(allocator: std.mem.Allocator, base: ?*const Map, trace: *const ports.TraceEnvironment) !Map {
    var map = Map.init(allocator);
    errdefer map.deinit();
    if (base) |source| {
        var it = source.iterator();
        while (it.next()) |entry| {
            if (isTraceName(entry.key_ptr.*)) continue;
            try map.put(entry.key_ptr.*, entry.value_ptr.*);
        }
    }
    try map.put("TRACEPARENT", trace.traceparent());
    if (trace.tracestate()) |value| try map.put("TRACESTATE", value);
    return map;
}

/// `TRACEPARENT` or `TRACESTATE`, by the platform's name rule.
fn isTraceName(name: []const u8) bool {
    const eql = if (names_case_insensitive) &std.ascii.eqlIgnoreCase else &stringsEqual;
    return eql(name, "TRACEPARENT") or eql(name, "TRACESTATE");
}

fn stringsEqual(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// Child environments precomputed for one server lifetime.
pub const ChildEnv = struct {
    mode: process_env.Mode,
    /// Owned allowlist-only copy of the parent environment.
    allowlist_map: Map,
    /// The parent environment itself, borrowed for the server lifetime, so a
    /// command that inherits it (`--inherit-env`) can still get a request's
    /// trace context.
    parent: ?*const Map = null,

    /// Builds the allowlisted map from `parent`; `mode` decides what
    /// zigars-managed commands receive (see `forManagedCommands`). `parent`
    /// must outlive the returned value.
    pub fn init(allocator: std.mem.Allocator, parent: ?*const Map, mode: process_env.Mode) !ChildEnv {
        return .{ .mode = mode, .allowlist_map = try allowlisted(allocator, parent), .parent = parent };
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

test "allowlisted drops PATH entries a child would resolve inside the workspace" {
    if (names_case_insensitive) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var parent = Map.init(allocator);
    defer parent.deinit();
    try parent.put("PATH", "bin:/usr/local/bin:.::node_modules/.bin:/usr/bin");
    var map = try allowlisted(allocator, &parent);
    defer map.deinit();
    try std.testing.expectEqualStrings("/usr/local/bin:/usr/bin", map.get("PATH").?);

    // Nothing absolute left: no PATH at all rather than an empty one.
    try parent.put("PATH", "bin:.");
    var relative_only = try allowlisted(allocator, &parent);
    defer relative_only.deinit();
    try std.testing.expect(relative_only.get("PATH") == null);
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

test "withTrace replaces inherited trace variables with the request trace" {
    const allocator = std.testing.allocator;
    var base = Map.init(allocator);
    defer base.deinit();
    try base.put("PATH", "/usr/bin");
    try base.put("TRACEPARENT", "00-11111111111111111111111111111111-2222222222222222-01");
    try base.put("TRACESTATE", "server=inherited");

    const traceparent = "00-0af7651916cd43dd8448eb211c80319c-0102030405060708-01".*;
    var with_state = try withTrace(allocator, &base, &ports.TraceEnvironment.init(traceparent, "congo=t61rcWkgMzE"));
    defer with_state.deinit();
    try std.testing.expectEqualStrings("/usr/bin", with_state.get("PATH").?);
    try std.testing.expectEqualStrings(&traceparent, with_state.get("TRACEPARENT").?);
    try std.testing.expectEqualStrings("congo=t61rcWkgMzE", with_state.get("TRACESTATE").?);

    // Without a request tracestate the inherited one belongs to another trace.
    var without_state = try withTrace(allocator, &base, &ports.TraceEnvironment.init(traceparent, null));
    defer without_state.deinit();
    try std.testing.expectEqualStrings(&traceparent, without_state.get("TRACEPARENT").?);
    try std.testing.expect(without_state.get("TRACESTATE") == null);
    // The source map is untouched.
    try std.testing.expectEqualStrings("server=inherited", base.get("TRACESTATE").?);

    var bare = try withTrace(allocator, null, &ports.TraceEnvironment.init(traceparent, null));
    defer bare.deinit();
    try std.testing.expectEqual(@as(usize, 1), bare.count());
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
