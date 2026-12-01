//! Tests for backend_paths.zig: `--backend-path` parsing, configured-path
//! lookup, per-call path matching, flash-tool selection, and the configured
//! Zig toolchain list.
const std = @import("std");

const backend_paths = @import("backend_paths.zig");

test "backend path specs parse name=path and reject malformed or unknown names" {
    const entry = try backend_paths.parseSpec("lldb=/opt/llvm/bin/lldb");
    try std.testing.expectEqualStrings("lldb", entry.name);
    try std.testing.expectEqualStrings("/opt/llvm/bin/lldb", entry.path);
    // Only the first '=' separates; paths may contain '='.
    const odd = try backend_paths.parseSpec("zvm=/opt/a=b/zvm");
    try std.testing.expectEqualStrings("/opt/a=b/zvm", odd.path);

    try std.testing.expectError(error.InvalidBackendPath, backend_paths.parseSpec("lldb"));
    try std.testing.expectError(error.InvalidBackendPath, backend_paths.parseSpec("=/opt/lldb"));
    try std.testing.expectError(error.InvalidBackendPath, backend_paths.parseSpec("lldb="));
    try std.testing.expectError(error.UnknownBackend, backend_paths.parseSpec("sh=/bin/sh"));
    // Backends with dedicated flags are not configured here.
    try std.testing.expectError(error.UnknownBackend, backend_paths.parseSpec("zig=/opt/zig"));
}

test "every known backend name is unique and the flash tools are known" {
    for (backend_paths.known_names, 0..) |name, i| {
        try std.testing.expect(name.len > 0);
        for (backend_paths.known_names[i + 1 ..]) |other| try std.testing.expect(!std.mem.eql(u8, name, other));
    }
    for (backend_paths.flash_tools) |name| try std.testing.expect(backend_paths.isKnown(name));
    try std.testing.expect(backend_paths.isKnown(backend_paths.default_flash_tool));
}

test "configured paths default to the backend name and the last entry wins" {
    const entries = [_]backend_paths.Entry{
        .{ .name = "lldb", .path = "/old/lldb" },
        .{ .name = "zvm", .path = "/opt/zvm/bin/zvm" },
        .{ .name = "lldb", .path = "/new/lldb" },
    };
    try std.testing.expectEqualStrings("/new/lldb", backend_paths.configuredPath(&entries, "lldb"));
    try std.testing.expectEqualStrings("/opt/zvm/bin/zvm", backend_paths.configuredPath(&entries, "zvm"));
    try std.testing.expectEqualStrings("samply", backend_paths.configuredPath(&entries, "samply"));
}

test "per-call paths are accepted only when they equal the configured path" {
    const entries = [_]backend_paths.Entry{.{ .name = "zvm", .path = "/opt/zvm/bin/zvm" }};
    try std.testing.expectEqualStrings("/opt/zvm/bin/zvm", backend_paths.resolve(&entries, "zvm", null).?);
    try std.testing.expectEqualStrings("/opt/zvm/bin/zvm", backend_paths.resolve(&entries, "zvm", "/opt/zvm/bin/zvm").?);
    try std.testing.expect(backend_paths.resolve(&entries, "zvm", "./evil.sh") == null);
    // The default name is no longer accepted once a path is configured.
    try std.testing.expect(backend_paths.resolve(&entries, "zvm", "zvm") == null);
    // Unconfigured backends accept only their default name.
    try std.testing.expectEqualStrings("lldb", backend_paths.resolve(&entries, "lldb", "lldb").?);
    try std.testing.expect(backend_paths.resolve(&entries, "lldb", "/usr/bin/lldb") == null);
}

test "flash tools resolve by name or configured path and run the configured executable" {
    const entries = [_]backend_paths.Entry{.{ .name = "openocd", .path = "/opt/openocd/bin/openocd" }};
    const default_choice = backend_paths.resolveFlashTool(&entries, null).?;
    try std.testing.expectEqualStrings("probe-rs", default_choice.name);
    try std.testing.expectEqualStrings("probe-rs", default_choice.path);
    const by_name = backend_paths.resolveFlashTool(&entries, "openocd").?;
    try std.testing.expectEqualStrings("openocd", by_name.name);
    try std.testing.expectEqualStrings("/opt/openocd/bin/openocd", by_name.path);
    const by_path = backend_paths.resolveFlashTool(&entries, "/opt/openocd/bin/openocd").?;
    try std.testing.expectEqualStrings("openocd", by_path.name);
    try std.testing.expect(backend_paths.resolveFlashTool(&entries, "/tmp/evil") == null);
    try std.testing.expect(backend_paths.resolveFlashTool(&entries, "rm") == null);
}

test "configured toolchains are the zig path and the extra zig paths" {
    const extra = [_][]const u8{ "/opt/zig-0.17/zig", "/opt/zig-nightly/zig" };
    try std.testing.expect(backend_paths.isConfiguredToolchain("zig", &extra, "zig"));
    try std.testing.expect(backend_paths.isConfiguredToolchain("zig", &extra, "/opt/zig-nightly/zig"));
    try std.testing.expect(!backend_paths.isConfiguredToolchain("zig", &extra, "/tmp/evil-zig"));
    try std.testing.expect(!backend_paths.isConfiguredToolchain("zig", &.{}, "/opt/zig-0.17/zig"));
}
