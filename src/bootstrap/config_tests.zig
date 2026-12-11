//! Pins config parsing: defaults, explicit flags, allocation cleanup, HTTP loopback safety,
//! audit log options, empty flag and launcher-placeholder rejection, the broad
//! workspace override, `--flag=value` spellings, and exit-code flags
//! (help/version/unknown).
const std = @import("std");
const subject = @import("config.zig");
const Transport = subject.Transport;
const Config = subject.Config;
const ToolProfile = subject.ToolProfile;
const ParseError = subject.ParseError;
const parse = subject.parse;
const isLoopbackHttpHost = subject.isLoopbackHttpHost;
const usage = subject.usage;

test "parse defaults to cwd workspace" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cfg = try parse(arena.allocator(), std.testing.io, &.{"zigars"});
    try std.testing.expect(cfg.workspace.len > 0);
    try std.testing.expectEqual(Transport.stdio, cfg.transport);
}
test "parse explicit options" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cfg = try parse(arena.allocator(), std.testing.io, &.{
        "zigars",
        "--workspace",
        "/tmp/project",
        "--transport",
        "http",
        "--port",
        "9090",
        "--timeout-ms",
        "5",
        "--zls-timeout-ms",
        "7",
        "--audit-log",
        ".zigars-cache/audit.jsonl",
        "--audit-log-mode",
        "redacted",
    });
    try std.testing.expectEqualStrings("/tmp/project", cfg.workspace);
    try std.testing.expectEqual(Transport.http, cfg.transport);
    try std.testing.expectEqual(@as(u16, 9090), cfg.port);
    try std.testing.expectEqual(@as(i64, 5), cfg.timeout_ms);
    try std.testing.expectEqual(@as(i64, 7), cfg.zls_timeout_ms);
    try std.testing.expectEqualStrings(".zigars-cache/audit.jsonl", cfg.audit_log_path.?);
    try std.testing.expectEqual(.redacted, cfg.audit_log_mode);
}
test "parse defaults to allowlisted child environments and accepts --inherit-env" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const defaults = try parse(arena.allocator(), std.testing.io, &.{"zigars"});
    try std.testing.expect(!defaults.inherit_env);
    const inherited = try parse(arena.allocator(), std.testing.io, &.{ "zigars", "--inherit-env" });
    try std.testing.expect(inherited.inherit_env);
    try std.testing.expectError(ParseError.UnexpectedFlagValue, parse(arena.allocator(), std.testing.io, &.{ "zigars", "--inherit-env=true" }));
    try std.testing.expect(std.mem.indexOf(u8, usage(), "--inherit-env") != null);
}
test "parse collects repeatable backend paths and extra zig toolchains" {
    var cfg = try parse(std.testing.allocator, std.testing.io, &.{
        "zigars",
        "--backend-path",
        "zvm=/opt/zvm/bin/zvm",
        "--extra-zig-path",
        "/opt/zig-0.17/zig",
        "--backend-path",
        "lldb=/opt/llvm/bin/lldb",
        "--extra-zig-path",
        "/opt/zig-nightly/zig",
    });
    defer cfg.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), cfg.backend_paths.len);
    try std.testing.expectEqualStrings("zvm", cfg.backend_paths[0].name);
    try std.testing.expectEqualStrings("/opt/zvm/bin/zvm", cfg.backend_paths[0].path);
    try std.testing.expectEqualStrings("lldb", cfg.backend_paths[1].name);
    try std.testing.expectEqual(@as(usize, 2), cfg.extra_zig_paths.len);
    try std.testing.expectEqualStrings("/opt/zig-nightly/zig", cfg.extra_zig_paths[1]);

    var defaults = try parse(std.testing.allocator, std.testing.io, &.{"zigars"});
    defer defaults.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), defaults.backend_paths.len);
    try std.testing.expectEqual(@as(usize, 0), defaults.extra_zig_paths.len);
    try std.testing.expect(std.mem.indexOf(u8, usage(), "--backend-path <name>=<path>") != null);
    try std.testing.expect(std.mem.indexOf(u8, usage(), "--extra-zig-path") != null);
}
test "parse rejects malformed or unknown backend paths without leaking" {
    try std.testing.expectError(ParseError.InvalidBackendPath, parse(std.testing.allocator, std.testing.io, &.{ "zigars", "--backend-path", "zvm" }));
    try std.testing.expectError(ParseError.InvalidBackendPath, parse(std.testing.allocator, std.testing.io, &.{ "zigars", "--backend-path", "zvm=" }));
    try std.testing.expectError(ParseError.UnknownBackend, parse(std.testing.allocator, std.testing.io, &.{ "zigars", "--backend-path", "sh=/bin/sh" }));
    try std.testing.expectError(ParseError.MissingValue, parse(std.testing.allocator, std.testing.io, &.{ "zigars", "--backend-path" }));
    try std.testing.expectError(ParseError.EmptyFlagValue, parse(std.testing.allocator, std.testing.io, &.{ "zigars", "--extra-zig-path", "" }));
    // A later failure frees the entries collected before it.
    try std.testing.expectError(ParseError.UnknownArgument, parse(std.testing.allocator, std.testing.io, &.{ "zigars", "--backend-path", "zvm=/opt/zvm", "--extra-zig-path", "/opt/zig", "--bogus" }));
}
test "parse with backend paths cleans partial allocations on failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, parseBackendPathsWithAllocator, .{});
}

/// Parses repeatable backend flags with the given allocator, then frees the config.
fn parseBackendPathsWithAllocator(allocator: std.mem.Allocator) !void {
    var cfg = try parse(allocator, std.testing.io, &.{ "zigars", "--backend-path", "zvm=/opt/zvm", "--backend-path", "lldb=/opt/lldb", "--extra-zig-path", "/opt/zig" });
    defer cfg.deinit(allocator);
}

test "parse result can be deinitialized with general allocator" {
    var cfg = try parse(std.testing.allocator, std.testing.io, &.{
        "zigars",
        "--workspace",
        "/tmp/project",
        "--zig-path",
        "/opt/zig",
        "--cache-dir",
        ".zigars-cache",
    });
    defer cfg.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("/opt/zig", cfg.zig_path);
    try std.testing.expectEqualStrings(".zigars-cache", cfg.cache_dir.?);
    try std.testing.expect(cfg.audit_log_path == null);
    try std.testing.expectEqual(.metadata, cfg.audit_log_mode);
}

test "parse audit log defaults to metadata and rejects invalid audit inputs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const cfg = try parse(arena.allocator(), std.testing.io, &.{
        "zigars",
        "--audit-log",
        ".zigars-cache/audit.jsonl",
    });
    try std.testing.expectEqualStrings(".zigars-cache/audit.jsonl", cfg.audit_log_path.?);
    try std.testing.expectEqual(.metadata, cfg.audit_log_mode);

    try std.testing.expectError(ParseError.InvalidAuditLogMode, parse(arena.allocator(), std.testing.io, &.{
        "zigars",
        "--audit-log-mode",
        "raw",
    }));
    try std.testing.expectError(ParseError.InvalidAuditLogPath, parse(arena.allocator(), std.testing.io, &.{
        "zigars",
        "--audit-log",
        "",
    }));
    const full = try parse(arena.allocator(), std.testing.io, &.{
        "zigars",
        "--audit-log",
        ".zigars-cache/full-audit.jsonl",
        "--audit-log-mode",
        "full",
    });
    try std.testing.expectEqual(.full, full.audit_log_mode);
}
test "parse selects tool profile and defaults to core" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const default_cfg = try parse(arena.allocator(), std.testing.io, &.{"zigars"});
    try std.testing.expectEqual(ToolProfile.core, default_cfg.profile);

    const standard_cfg = try parse(arena.allocator(), std.testing.io, &.{
        "zigars",
        "--profile",
        "standard",
    });
    try std.testing.expectEqual(ToolProfile.standard, standard_cfg.profile);

    const core_cfg = try parse(arena.allocator(), std.testing.io, &.{
        "zigars",
        "--profile",
        "core",
    });
    try std.testing.expectEqual(ToolProfile.core, core_cfg.profile);

    const full_cfg = try parse(arena.allocator(), std.testing.io, &.{
        "zigars",
        "--profile",
        "full",
    });
    try std.testing.expectEqual(ToolProfile.full, full_cfg.profile);

    try std.testing.expectError(ParseError.InvalidProfile, parse(arena.allocator(), std.testing.io, &.{
        "zigars",
        "--profile",
        "bogus",
    }));
    try std.testing.expectError(ParseError.MissingValue, parse(arena.allocator(), std.testing.io, &.{
        "zigars",
        "--profile",
    }));
    try std.testing.expect(std.mem.indexOf(u8, usage(), "--profile core|standard|full") != null);
    try std.testing.expect(std.mem.indexOf(u8, usage(), "zigars_tool_search") != null);
}
test "server instructions describe the registered profile and the meta-tools" {
    for ([_]ToolProfile{ .core, .standard, .full }) |profile| {
        const text = subject.serverInstructions(profile);
        try std.testing.expect(std.mem.indexOf(u8, text, "zigars_tool_search") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "apply=true") != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, subject.serverInstructions(.core), "core tool profile") != null);
    try std.testing.expect(std.mem.indexOf(u8, subject.serverInstructions(.core), "zigars_tool_call") != null);
    try std.testing.expect(std.mem.indexOf(u8, subject.serverInstructions(.standard), "--profile full") != null);
    try std.testing.expect(std.mem.indexOf(u8, subject.serverInstructions(.full), "every zigars tool") != null);
    // Every profile carries the same first-call, evidence, and toolchain guidance.
    for ([_]ToolProfile{ .core, .standard, .full }) |profile| {
        const text = subject.serverInstructions(profile);
        for ([_][]const u8{ "zigars_workspace_info", "zigars_doctor", "command-backed", "heuristic", "Zig 0.16.x and 0.17.x", "zigars://trust/manifest" }) |needle| {
            try std.testing.expect(std.mem.indexOf(u8, text, needle) != null);
        }
    }
}
test "server icon is a base64 SVG data URI that decodes to the icon source" {
    const prefix = "data:image/svg+xml;base64,";
    try std.testing.expect(std.mem.startsWith(u8, subject.server_icon_data_uri, prefix));
    const encoded = subject.server_icon_data_uri[prefix.len..];
    var decoded: [512]u8 = undefined;
    const len = try std.base64.standard.Decoder.calcSizeForSlice(encoded);
    try std.base64.standard.Decoder.decode(decoded[0..len], encoded);
    try std.testing.expectEqualStrings(subject.server_icon_svg, decoded[0..len]);
    try std.testing.expect(std.mem.startsWith(u8, subject.server_icon_svg, "<svg xmlns=\"http://www.w3.org/2000/svg\""));
}
test "parse rejects empty path-like flag values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try std.testing.expectError(ParseError.EmptyFlagValue, parse(arena.allocator(), std.testing.io, &.{
        "zigars",
        "--zig-path",
        "",
    }));
    try std.testing.expectError(ParseError.EmptyFlagValue, parse(arena.allocator(), std.testing.io, &.{
        "zigars",
        "--zls-path",
        "",
    }));
    try std.testing.expectError(ParseError.EmptyFlagValue, parse(arena.allocator(), std.testing.io, &.{
        "zigars",
        "--workspace",
        "",
    }));
    try std.testing.expectError(ParseError.EmptyFlagValue, parse(arena.allocator(), std.testing.io, &.{
        "zigars",
        "--cache-dir",
        "",
    }));

    // A non-empty path-like value still parses and is owned by the config.
    const cfg = try parse(arena.allocator(), std.testing.io, &.{
        "zigars",
        "--zig-path",
        "/opt/zig",
    });
    try std.testing.expectEqualStrings("/opt/zig", cfg.zig_path);
}
test "parse defaults to refusing broad workspaces and accepts --allow-broad-workspace" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const defaults = try parse(arena.allocator(), std.testing.io, &.{"zigars"});
    try std.testing.expect(!defaults.allow_broad_workspace);
    const allowed = try parse(arena.allocator(), std.testing.io, &.{ "zigars", "--workspace", "/tmp/project", "--allow-broad-workspace" });
    try std.testing.expect(allowed.allow_broad_workspace);
    try std.testing.expectError(ParseError.UnexpectedFlagValue, parse(arena.allocator(), std.testing.io, &.{ "zigars", "--allow-broad-workspace=true" }));
    try std.testing.expect(std.mem.indexOf(u8, usage(), "--allow-broad-workspace") != null);
}
test "parse rejects unsubstituted launcher placeholders in flag values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const flags = [_][]const u8{ "--workspace", "--zig-path", "--zls-path", "--cache-dir", "--profile", "--timeout-ms", "--extra-zig-path", "--audit-log" };
    for (flags) |flag| {
        try std.testing.expectError(ParseError.UnexpandedPlaceholder, parse(arena.allocator(), std.testing.io, &.{ "zigars", flag, "${user_config.value}" }));
    }
    try std.testing.expectError(ParseError.UnexpandedPlaceholder, parse(arena.allocator(), std.testing.io, &.{ "zigars", "--backend-path", "zvm=${user_config.zvm}" }));
    // A placeholder embedded in a longer value is still unsubstituted.
    try std.testing.expectError(ParseError.UnexpandedPlaceholder, parse(arena.allocator(), std.testing.io, &.{ "zigars", "--zig-path", "/opt/${user_config.zig}/zig" }));
    // Ordinary `$`-containing values are not placeholders.
    const cfg = try parse(arena.allocator(), std.testing.io, &.{ "zigars", "--zig-path", "/opt/${HOME}/zig" });
    try std.testing.expectEqualStrings("/opt/${HOME}/zig", cfg.zig_path);
    try std.testing.expect(subject.parseErrorHint(ParseError.UnexpandedPlaceholder) != null);
    const profile_hint = subject.parseErrorHint(ParseError.InvalidProfile).?;
    for ([_][]const u8{ "core", "standard", "full" }) |name| {
        try std.testing.expect(std.mem.indexOf(u8, profile_hint, name) != null);
    }
    try std.testing.expect(subject.parseErrorHint(ParseError.UnknownArgument) == null);
}
test "parse rejects unsubstituted placeholders without leaking" {
    try std.testing.expectError(ParseError.UnexpandedPlaceholder, parse(std.testing.allocator, std.testing.io, &.{
        "zigars",
        "--zig-path",
        "/opt/zig",
        "--extra-zig-path",
        "/opt/zig-0.17/zig",
        "--profile",
        "${user_config.profile}",
    }));
}
test "parse rejects removed strict workspace flag" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(ParseError.UnknownArgument, parse(arena.allocator(), std.testing.io, &.{
        "zigars",
        "--strict-workspace",
    }));
}
test "parse accepts loopback http hosts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const hosts = [_][]const u8{ "127.0.0.1", "localhost", "::1" };
    for (hosts) |host| {
        const cfg = try parse(arena.allocator(), std.testing.io, &.{
            "zigars",
            "--transport",
            "http",
            "--host",
            host,
        });
        try std.testing.expectEqual(Transport.http, cfg.transport);
        try std.testing.expectEqualStrings(host, cfg.host);
    }
}
test "parse normalizes the host to one lower-case, bracket-free spelling" {
    // `LOCALHOST` and `[::1]` used to pass the loopback check verbatim and
    // then fail at bind time, where only the exact spellings are understood.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { given: []const u8, normalized: []const u8 }{
        .{ .given = "LOCALHOST", .normalized = "localhost" },
        .{ .given = "LocalHost", .normalized = "localhost" },
        .{ .given = "[::1]", .normalized = "::1" },
        .{ .given = "127.0.0.1", .normalized = "127.0.0.1" },
    };
    for (cases) |case| {
        const cfg = try parse(arena.allocator(), std.testing.io, &.{ "zigars", "--transport", "http", "--host", case.given });
        try std.testing.expectEqualStrings(case.normalized, cfg.host);
        const inline_cfg = try parse(arena.allocator(), std.testing.io, &.{ "zigars", try std.fmt.allocPrint(arena.allocator(), "--host={s}", .{case.given}) });
        try std.testing.expectEqualStrings(case.normalized, inline_cfg.host);
    }
    // Normalizing does not widen the loopback check.
    for ([_][]const u8{ "[::]", "[::ffff:10.0.0.1]", "EXAMPLE.COM", "[localhost", "0.0.0.0" }) |host| {
        try std.testing.expectError(ParseError.UnsafeHttpHost, parse(arena.allocator(), std.testing.io, &.{ "zigars", "--transport", "http", "--host", host }));
    }
    try std.testing.expect(subject.parseErrorHint(ParseError.UnsafeHttpHost) != null);

    // No leak when the normalized copy replaces the flag value.
    var owned = try parse(std.testing.allocator, std.testing.io, &.{ "zigars", "--transport", "http", "--host", "[::1]" });
    defer owned.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("::1", owned.host);
}
test "parse rejects --audit-log-mode without --audit-log" {
    // The mode used to be accepted on its own and then recorded nothing.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "full", "redacted", "metadata" }) |mode| {
        try std.testing.expectError(ParseError.AuditLogModeWithoutLog, parse(arena.allocator(), std.testing.io, &.{ "zigars", "--audit-log-mode", mode }));
    }
    try std.testing.expectError(ParseError.AuditLogModeWithoutLog, parse(std.testing.allocator, std.testing.io, &.{ "zigars", "--audit-log-mode=full", "--zig-path", "/opt/zig/zig" }));
    try std.testing.expect(std.mem.indexOf(u8, subject.parseErrorHint(ParseError.AuditLogModeWithoutLog).?, "--audit-log <workspace-path>") != null);
    // Either order works once both are present.
    const cfg = try parse(arena.allocator(), std.testing.io, &.{ "zigars", "--audit-log-mode", "full", "--audit-log", ".zigars-cache/audit.jsonl" });
    try std.testing.expectEqual(.full, cfg.audit_log_mode);
}
test "parse resolves relative executable paths against the startup directory" {
    // Commands run with the workspace as cwd, so `--zig-path ./tools/zig` used
    // to execute <workspace>/tools/zig: a file the agent can write.
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = cwd_buf[0..try std.process.currentPath(std.testing.io, &cwd_buf)];
    const a = std.testing.allocator;

    var cfg = try parse(a, std.testing.io, &.{
        "zigars",
        "--workspace",
        "/tmp/project",
        "--zig-path",
        "./tools/zig",
        "--zls-path=bin/zls",
        "--zlint-path",
        "../shared/zlint",
        "--zwanzig-path",
        "zwanzig-custom",
        "--zflame-path",
        "/opt/zflame",
        "--diff-folded-path",
        "tools/./diff-folded",
        "--backend-path",
        "lldb=./llvm/bin/lldb",
        "--backend-path",
        "samply=samply",
        "--extra-zig-path",
        "toolchains/0.16/zig",
        "--extra-zig-path",
        "/opt/zig-nightly/zig",
    });
    defer cfg.deinit(a);

    const expected_zig = try std.fs.path.resolve(a, &.{ cwd, "tools/zig" });
    defer a.free(expected_zig);
    const expected_zls = try std.fs.path.resolve(a, &.{ cwd, "bin/zls" });
    defer a.free(expected_zls);
    const expected_zlint = try std.fs.path.resolve(a, &.{ cwd, "../shared/zlint" });
    defer a.free(expected_zlint);
    const expected_diff = try std.fs.path.resolve(a, &.{ cwd, "tools/diff-folded" });
    defer a.free(expected_diff);
    const expected_lldb = try std.fs.path.resolve(a, &.{ cwd, "llvm/bin/lldb" });
    defer a.free(expected_lldb);
    const expected_extra = try std.fs.path.resolve(a, &.{ cwd, "toolchains/0.16/zig" });
    defer a.free(expected_extra);

    try std.testing.expectEqualStrings(expected_zig, cfg.zig_path);
    try std.testing.expect(std.fs.path.isAbsolute(cfg.zig_path));
    try std.testing.expect(!std.mem.startsWith(u8, cfg.zig_path, "/tmp/project"));
    try std.testing.expectEqualStrings(expected_zls, cfg.zls_path);
    try std.testing.expectEqualStrings(expected_zlint, cfg.zlint_path);
    try std.testing.expectEqualStrings(expected_diff, cfg.diff_folded_path);
    try std.testing.expectEqualStrings(expected_lldb, cfg.backend_paths[0].path);
    try std.testing.expectEqualStrings(expected_extra, cfg.extra_zig_paths[0]);
    // Bare names stay PATH lookups; absolute paths are kept as given.
    try std.testing.expectEqualStrings("zwanzig-custom", cfg.zwanzig_path);
    try std.testing.expectEqualStrings("/opt/zflame", cfg.zflame_path);
    try std.testing.expectEqualStrings("samply", cfg.backend_paths[1].path);
    try std.testing.expectEqualStrings("/opt/zig-nightly/zig", cfg.extra_zig_paths[1]);

    var defaults = try parse(a, std.testing.io, &.{"zigars"});
    defer defaults.deinit(a);
    try std.testing.expectEqualStrings("zig", defaults.zig_path);
    try std.testing.expectEqualStrings("zls", defaults.zls_path);

    // Allocation failures while resolving leave nothing behind.
    try std.testing.checkAllAllocationFailures(a, parseRelativeToolPaths, .{});
}

fn parseRelativeToolPaths(allocator: std.mem.Allocator) !void {
    var cfg = try parse(allocator, std.testing.io, &.{
        "zigars",
        "--zig-path",
        "./tools/zig",
        "--host",
        "LOCALHOST",
        "--backend-path",
        "lldb=./llvm/bin/lldb",
        "--extra-zig-path",
        "toolchains/0.16/zig",
    });
    cfg.deinit(allocator);
}
test "parse rejects non-loopback http hosts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(ParseError.UnsafeHttpHost, parse(arena.allocator(), std.testing.io, &.{
        "zigars",
        "--transport",
        "http",
        "--host",
        "0.0.0.0",
    }));
    try std.testing.expectError(ParseError.UnsafeHttpHost, parse(arena.allocator(), std.testing.io, &.{
        "zigars",
        "--host",
        "192.168.1.20",
        "--transport",
        "http",
    }));
}
test "parse allows unused non-loopback host for stdio" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cfg = try parse(arena.allocator(), std.testing.io, &.{
        "zigars",
        "--transport",
        "stdio",
        "--host",
        "0.0.0.0",
    });
    try std.testing.expectEqual(Transport.stdio, cfg.transport);
    try std.testing.expectEqualStrings("0.0.0.0", cfg.host);
}
test "parse defaults clean partial allocations on failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, parseDefaultsWithAllocator, .{});
}

/// Parses defaults with allocator input using caller-provided storage; malformed input and allocation failures propagate.
fn parseDefaultsWithAllocator(allocator: std.mem.Allocator) !void {
    var cfg = try parse(allocator, std.testing.io, &.{"zigars"});
    defer cfg.deinit(allocator);
}

test "parse defaults to HTTP bearer auth with a generated token" {
    var cfg = try parse(std.testing.allocator, std.testing.io, &.{ "zigars", "--transport", "http" });
    defer cfg.deinit(std.testing.allocator);
    try std.testing.expect(!cfg.http_no_auth);
    try std.testing.expect(cfg.http_token_file == null);
}

test "parse accepts --http-token-file and --http-no-auth but not both" {
    var with_file = try parse(std.testing.allocator, std.testing.io, &.{ "zigars", "--transport", "http", "--http-token-file", "/tmp/a.token", "--http-token-file", "/tmp/b.token" });
    defer with_file.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("/tmp/b.token", with_file.http_token_file.?);
    try std.testing.expect(!with_file.http_no_auth);

    var no_auth = try parse(std.testing.allocator, std.testing.io, &.{ "zigars", "--transport", "http", "--http-no-auth" });
    defer no_auth.deinit(std.testing.allocator);
    try std.testing.expect(no_auth.http_no_auth);

    try std.testing.expectError(ParseError.ConflictingHttpAuth, parse(std.testing.allocator, std.testing.io, &.{ "zigars", "--http-no-auth", "--http-token-file", "/tmp/a.token" }));
    try std.testing.expectError(ParseError.EmptyFlagValue, parse(std.testing.allocator, std.testing.io, &.{ "zigars", "--http-token-file", "" }));
    try std.testing.expectError(ParseError.MissingValue, parse(std.testing.allocator, std.testing.io, &.{ "zigars", "--http-token-file" }));
    try std.testing.expectError(ParseError.UnexpandedPlaceholder, parse(std.testing.allocator, std.testing.io, &.{ "zigars", "--http-token-file", "${user_config.http_token_file}" }));
    try std.testing.expect(subject.parseErrorHint(error.ConflictingHttpAuth) != null);
}

test "usage documents the HTTP bearer token flags" {
    const text = usage();
    try std.testing.expect(std.mem.indexOf(u8, text, "[--http-token-file <path>] [--http-no-auth]") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Authorization: Bearer <token>") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "http-<port>.token") != null);
}

test "parse accepts --flag=value for every value-taking flag" {
    var cfg = try parse(std.testing.allocator, std.testing.io, &.{
        "zigars",
        "--workspace=/tmp/project",
        "--zig-path=/opt/zig/zig",
        "--zls-path=/opt/zls",
        "--zlint-path=/opt/zlint",
        "--zwanzig-path=/opt/zwanzig",
        "--zflame-path=/opt/zflame",
        "--diff-folded-path=/opt/diff-folded",
        "--transport=http",
        "--host=localhost",
        "--port=9091",
        "--http-token-file=/tmp/a=b.token",
        "--cache-dir=.cache=x",
        "--timeout-ms=1234",
        "--zls-timeout-ms=567",
        "--audit-log=.zigars-cache/audit.jsonl",
        "--audit-log-mode=redacted",
        "--profile=full",
        "--backend-path=zvm=/opt/zvm/bin/zvm",
        "--extra-zig-path=/opt/zig-0.16/zig",
    });
    defer cfg.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("/tmp/project", cfg.workspace);
    try std.testing.expectEqualStrings("/opt/zig/zig", cfg.zig_path);
    try std.testing.expectEqualStrings("/opt/zls", cfg.zls_path);
    try std.testing.expectEqualStrings("/opt/zlint", cfg.zlint_path);
    try std.testing.expectEqualStrings("/opt/zwanzig", cfg.zwanzig_path);
    try std.testing.expectEqualStrings("/opt/zflame", cfg.zflame_path);
    try std.testing.expectEqualStrings("/opt/diff-folded", cfg.diff_folded_path);
    try std.testing.expectEqual(Transport.http, cfg.transport);
    try std.testing.expectEqualStrings("localhost", cfg.host);
    try std.testing.expectEqual(@as(u16, 9091), cfg.port);
    // Only the first `=` separates the flag name; later ones belong to the value.
    try std.testing.expectEqualStrings("/tmp/a=b.token", cfg.http_token_file.?);
    try std.testing.expectEqualStrings(".cache=x", cfg.cache_dir.?);
    try std.testing.expectEqual(@as(i64, 1234), cfg.timeout_ms);
    try std.testing.expectEqual(@as(i64, 567), cfg.zls_timeout_ms);
    try std.testing.expectEqualStrings(".zigars-cache/audit.jsonl", cfg.audit_log_path.?);
    try std.testing.expectEqual(.redacted, cfg.audit_log_mode);
    try std.testing.expectEqual(ToolProfile.full, cfg.profile);
    try std.testing.expectEqual(@as(usize, 1), cfg.backend_paths.len);
    try std.testing.expectEqualStrings("zvm", cfg.backend_paths[0].name);
    try std.testing.expectEqualStrings("/opt/zvm/bin/zvm", cfg.backend_paths[0].path);
    try std.testing.expectEqual(@as(usize, 1), cfg.extra_zig_paths.len);
    try std.testing.expectEqualStrings("/opt/zig-0.16/zig", cfg.extra_zig_paths[0]);
}

test "parse treats --flag=value and --flag value alike, mixed and repeated" {
    var cfg = try parse(std.testing.allocator, std.testing.io, &.{
        "zigars",
        "--workspace",
        "/tmp/first",
        "--workspace=/tmp/second",
        "--profile",
        "standard",
        "--inherit-env",
        // An inline value is never taken from the next argument, so a value
        // that looks like a flag stays a value only in the separate form.
        "--zig-path=--transport",
        "--zls-path",
        "--transport=http",
    });
    defer cfg.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("/tmp/second", cfg.workspace);
    try std.testing.expectEqual(ToolProfile.standard, cfg.profile);
    try std.testing.expect(cfg.inherit_env);
    try std.testing.expectEqualStrings("--transport", cfg.zig_path);
    try std.testing.expectEqualStrings("--transport=http", cfg.zls_path);
    try std.testing.expectEqual(Transport.stdio, cfg.transport);
}

test "parse gives --flag= the same error as an empty separate value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    for ([_][]const u8{ "--workspace=", "--zig-path=", "--zls-path=", "--zlint-path=", "--zwanzig-path=", "--zflame-path=", "--diff-folded-path=", "--host=", "--cache-dir=", "--http-token-file=", "--extra-zig-path=" }) |arg| {
        try std.testing.expectError(ParseError.EmptyFlagValue, parse(a, io, &.{ "zigars", arg }));
    }
    try std.testing.expectError(ParseError.InvalidAuditLogPath, parse(a, io, &.{ "zigars", "--audit-log=" }));
    try std.testing.expectError(ParseError.InvalidAuditLogMode, parse(a, io, &.{ "zigars", "--audit-log-mode=" }));
    try std.testing.expectError(ParseError.InvalidProfile, parse(a, io, &.{ "zigars", "--profile=" }));
    try std.testing.expectError(ParseError.InvalidTransport, parse(a, io, &.{ "zigars", "--transport=" }));
    try std.testing.expectError(ParseError.InvalidPort, parse(a, io, &.{ "zigars", "--port=" }));
    try std.testing.expectError(ParseError.InvalidTimeout, parse(a, io, &.{ "zigars", "--timeout-ms=" }));
    try std.testing.expectError(ParseError.InvalidTimeout, parse(a, io, &.{ "zigars", "--zls-timeout-ms=" }));
    try std.testing.expectError(ParseError.InvalidBackendPath, parse(a, io, &.{ "zigars", "--backend-path=" }));
    try std.testing.expectError(ParseError.InvalidBackendPath, parse(a, io, &.{ "zigars", "--backend-path=zvm=" }));
    try std.testing.expectError(ParseError.UnknownBackend, parse(a, io, &.{ "zigars", "--backend-path=sh=/bin/sh" }));
    // Invalid inline values fail like their separate-form equivalents.
    try std.testing.expectError(ParseError.InvalidPort, parse(a, io, &.{ "zigars", "--port=0" }));
    try std.testing.expectError(ParseError.InvalidTransport, parse(a, io, &.{ "zigars", "--transport=sse" }));
    try std.testing.expectError(ParseError.UnsafeHttpHost, parse(a, io, &.{ "zigars", "--transport=http", "--host=0.0.0.0" }));
    try std.testing.expectError(ParseError.UnexpandedPlaceholder, parse(a, io, &.{ "zigars", "--workspace=${user_config.workspace}" }));
    try std.testing.expectError(ParseError.UnexpandedPlaceholder, parse(a, io, &.{ "zigars", "--backend-path=zvm=${user_config.zvm}" }));
    try std.testing.expectError(ParseError.ConflictingHttpAuth, parse(a, io, &.{ "zigars", "--http-no-auth", "--http-token-file=/tmp/a.token" }));
}

test "parse rejects =value on flags that take no value, and unknown --name=value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "--inherit-env=true", "--inherit-env=", "--allow-broad-workspace=1", "--http-no-auth=yes", "--help=1", "--version=x" }) |arg| {
        try std.testing.expectError(ParseError.UnexpectedFlagValue, parse(arena.allocator(), std.testing.io, &.{ "zigars", arg }));
    }
    try std.testing.expectError(ParseError.UnknownArgument, parse(arena.allocator(), std.testing.io, &.{ "zigars", "--bogus=1" }));
    try std.testing.expectError(ParseError.UnknownArgument, parse(arena.allocator(), std.testing.io, &.{ "zigars", "--=value" }));
    try std.testing.expectError(ParseError.UnknownArgument, parse(arena.allocator(), std.testing.io, &.{ "zigars", "--strict-workspace=true" }));
    // A single-dash argument is never split.
    try std.testing.expectError(ParseError.UnknownArgument, parse(arena.allocator(), std.testing.io, &.{ "zigars", "-h=1" }));
    const hint = subject.parseErrorHint(ParseError.UnexpectedFlagValue).?;
    try std.testing.expect(std.mem.indexOf(u8, hint, "--inherit-env") != null);
    try std.testing.expect(std.mem.indexOf(u8, usage(), "--workspace=<path>") != null);
}

test "splitFlagArg splits --name=value at the first equals sign only" {
    const split = subject.splitFlagArg("--backend-path=zvm=/opt/zvm");
    try std.testing.expectEqualStrings("--backend-path", split.name);
    try std.testing.expectEqualStrings("zvm=/opt/zvm", split.inline_value.?);
    const empty = subject.splitFlagArg("--workspace=");
    try std.testing.expectEqualStrings("--workspace", empty.name);
    try std.testing.expectEqualStrings("", empty.inline_value.?);
    const plain = subject.splitFlagArg("--workspace");
    try std.testing.expectEqualStrings("--workspace", plain.name);
    try std.testing.expect(plain.inline_value == null);
    const value = subject.splitFlagArg("a=b");
    try std.testing.expectEqualStrings("a=b", value.name);
    try std.testing.expect(value.inline_value == null);
}

test "parse with --flag=value cleans partial allocations on failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, parseInlineValuesWithAllocator, .{});
}

/// Parses inline-valued flags with the given allocator, then frees the config.
fn parseInlineValuesWithAllocator(allocator: std.mem.Allocator) !void {
    var cfg = try parse(allocator, std.testing.io, &.{ "zigars", "--workspace=/tmp/p", "--cache-dir=c", "--backend-path=zvm=/opt/zvm", "--extra-zig-path=/opt/zig", "--http-token-file=/tmp/t" });
    defer cfg.deinit(allocator);
}
