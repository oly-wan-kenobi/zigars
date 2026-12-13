//! Child-process environment allowlist shared by every command zigars spawns.
//!
//! By default a spawned command receives only the parent variables named here
//! (exact names) or starting with one of the prefixes. Everything else (API
//! tokens, cloud credentials, SSH agent sockets, proxy URLs with passwords) is
//! dropped. The operator can restore full inheritance with `--inherit-env`;
//! agent-chosen commands such as `zig_profile_run` stay on the allowlist even
//! then. This module is pure policy: infra builds the actual child map.
const std = @import("std");

/// Startup flag that restores full environment inheritance for zigars-managed commands.
pub const inherit_env_flag = "--inherit-env";

/// Exact variable names a child process may inherit. The Windows names are
/// harmless elsewhere and keep the policy identical on every platform.
pub const allowed_names = [_][]const u8{
    // Process basics and locale.
    "PATH",
    "HOME",
    "USER",
    "LOGNAME",
    "LANG",
    "TZ",
    "TERM",
    // Temporary and per-user cache/config directories (Zig's global cache lives here).
    "TMPDIR",
    "TMP",
    "TEMP",
    "XDG_CACHE_HOME",
    "XDG_CONFIG_HOME",
    // W3C trace context, so command spans can join the caller's trace.
    "TRACEPARENT",
    "TRACESTATE",
    // Windows system and profile directories needed to start processes and locate caches.
    "SystemRoot",
    "ComSpec",
    "PATHEXT",
    "USERPROFILE",
    "APPDATA",
    "LOCALAPPDATA",
    "ProgramData",
    "WINDIR",
};

/// Variable-name prefixes a child process may inherit: locale categories
/// (`LC_ALL`, `LC_CTYPE`, ...) and Zig toolchain settings (`ZIG_GLOBAL_CACHE_DIR`,
/// `ZIG_LOCAL_CACHE_DIR`, `ZIG_LIB_DIR`, ...).
pub const allowed_prefixes = [_][]const u8{
    "LC_",
    "ZIG_",
};

/// How a spawned command's environment is built.
pub const Mode = enum {
    /// Only allowlisted parent variables are passed (the default).
    allowlist,
    /// The full parent environment is passed (`--inherit-env`).
    inherit,

    /// Stable lowercase label used in trust and config reports.
    pub fn text(self: Mode) []const u8 {
        return @tagName(self);
    }
};

/// How allowlist names are matched; environment names are case-insensitive on Windows.
pub const name_matching = "exact on POSIX; ASCII case-insensitive on Windows";

/// True when `name` matches the allowlist, comparing ASCII case-insensitively
/// when `case_insensitive` is set (Windows semantics). The caller picks the
/// platform rule so this module stays target-independent.
pub fn isAllowedFor(name: []const u8, case_insensitive: bool) bool {
    if (name.len == 0) return false;
    for (allowed_names) |allowed| {
        if (namesEqual(name, allowed, case_insensitive)) return true;
    }
    for (allowed_prefixes) |prefix| {
        if (name.len > prefix.len and namesEqual(name[0..prefix.len], prefix, case_insensitive)) return true;
    }
    return false;
}

fn namesEqual(a: []const u8, b: []const u8, case_insensitive: bool) bool {
    return if (case_insensitive) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}

/// True for a POSIX PATH entry a program lookup may use: an absolute
/// directory. Every command runs with the workspace as its working directory,
/// so an empty or relative entry (`bin`, `.`, `node_modules/.bin`) would name
/// a directory inside the workspace, where an agent can plant a `zig`.
pub fn isTrustedSearchDir(entry: []const u8) bool {
    return entry.len > 0 and entry[0] == '/';
}

/// Returns the POSIX `:`-separated search path `path` with every entry that
/// `isTrustedSearchDir` refuses dropped and the rest in their order. The
/// result is empty when no entry is left. Caller owns it.
pub fn trustedSearchPath(allocator: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var entries = std.mem.splitScalar(u8, path, ':');
    while (entries.next()) |entry| {
        if (!isTrustedSearchDir(entry)) continue;
        if (out.items.len > 0) try out.append(allocator, ':');
        try out.appendSlice(allocator, entry);
    }
    return out.toOwnedSlice(allocator);
}

test "allowlist keeps toolchain, locale, and platform variables" {
    for (allowed_names) |name| try std.testing.expect(isAllowedFor(name, false));
    try std.testing.expect(isAllowedFor("LC_ALL", false));
    try std.testing.expect(isAllowedFor("LC_CTYPE", false));
    try std.testing.expect(isAllowedFor("ZIG_GLOBAL_CACHE_DIR", false));
    try std.testing.expect(isAllowedFor("ZIG_LOCAL_CACHE_DIR", false));
    try std.testing.expect(isAllowedFor("ZIG_LIB_DIR", false));
}

test "allowlist drops secrets and look-alike names" {
    const dropped = [_][]const u8{
        "",
        "AWS_SECRET_ACCESS_KEY",
        "GITHUB_TOKEN",
        "NPM_TOKEN",
        "SSH_AUTH_SOCK",
        "HTTPS_PROXY",
        "LD_PRELOAD",
        "SHELL",
        // Prefix alone or the prefix embedded elsewhere is not a match.
        "LC_",
        "ZIG_",
        "MY_ZIG_TOKEN",
        "PATHS",
        "XPATH",
    };
    for (dropped) |name| try std.testing.expect(!isAllowedFor(name, false));
}

test "allowlist name matching follows platform case rules" {
    try std.testing.expect(!isAllowedFor("Path", false));
    try std.testing.expect(isAllowedFor("Path", true));
    try std.testing.expect(isAllowedFor("SYSTEMROOT", true));
    try std.testing.expect(isAllowedFor("zig_global_cache_dir", true));
    try std.testing.expect(!isAllowedFor("zig_global_cache_dir", false));
}

test "trusted search path keeps only absolute directories" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { path: []const u8, expected: []const u8 }{
        .{ .path = "/usr/local/bin:/usr/bin:/bin", .expected = "/usr/local/bin:/usr/bin:/bin" },
        .{ .path = "bin:/usr/bin:/bin", .expected = "/usr/bin:/bin" },
        .{ .path = ".:/usr/bin::./tools:node_modules/.bin:/opt/zig/", .expected = "/usr/bin:/opt/zig/" },
        .{ .path = "/usr/bin:", .expected = "/usr/bin" },
        .{ .path = "bin:.", .expected = "" },
        .{ .path = "", .expected = "" },
    };
    for (cases) |case| {
        const trusted = try trustedSearchPath(allocator, case.path);
        defer allocator.free(trusted);
        try std.testing.expectEqualStrings(case.expected, trusted);
    }
    try std.testing.expect(isTrustedSearchDir("/usr/bin"));
    for ([_][]const u8{ "", ".", "..", "bin", "./bin", "../bin", "~/bin", "node_modules/.bin" }) |entry| {
        try std.testing.expect(!isTrustedSearchDir(entry));
    }
}
