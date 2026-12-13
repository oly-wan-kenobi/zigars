//! Tests for the discovery workflows. Pin that catalog text, doctor checks,
//! Zig version preflight, toolchain resolution, and command/tool planning all
//! flow through the typed catalog/manifest/workspace/command ports, that user
//! file and path operands are resolved through the workspace sandbox, and that
//! version hints are classified into the documented status vocabulary.
const std = @import("std");

const app_context = @import("../../context.zig");
const ports = @import("../../ports.zig");
const workflows = @import("workflows.zig");
const fakes = @import("../../../testing/fakes/root.zig");

/// Carries static manifest data across use case and port boundaries.
const StaticManifest = struct {
    entries: []const ports.ToolManifestEntry,

    /// Returns the fixture port table used by this test context.
    fn port(self: *StaticManifest) ports.ToolManifestCatalog {
        // Keep this logic centralized so callers observe one consistent behavior path.
        return .{
            .ptr = self,
            .vtable = &.{
                .count = count,
                .entry_at = entryAt,
                .find = find,
            },
        };
    }

    /// Returns the number of entries exposed by this fixture.
    fn count(ptr: *anyopaque) usize {
        const self: *StaticManifest = @ptrCast(@alignCast(ptr));
        return self.entries.len;
    }

    /// Returns the fixture entry at the requested index, or null when out of range.
    fn entryAt(ptr: *anyopaque, index: usize) ?ports.ToolManifestEntry {
        const self: *StaticManifest = @ptrCast(@alignCast(ptr));
        if (index >= self.entries.len) return null;
        return self.entries[index];
    }

    /// Looks up a manifest entry by name; returns null when not found.
    fn find(ptr: *anyopaque, name: []const u8) ?ports.ToolManifestEntry {
        const self: *StaticManifest = @ptrCast(@alignCast(ptr));
        for (self.entries) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry;
        }
        return null;
    }
};

/// Finds a check entry by name from the doctor checks array; returns null when absent.
fn findCheck(checks: []const std.json.Value, name: []const u8) ?std.json.Value {
    for (checks) |check| {
        const candidate = check.object.get("name") orelse continue;
        if (candidate == .string and std.mem.eql(u8, candidate.string, name)) return check;
    }
    return null;
}

test "catalog text is retrieved through typed catalog port" {
    var catalog_fake = fakes.FakeToolCatalog.init("{\"tools\":[\"zig_build\"]}");
    const text = try workflows.catalogText(std.testing.allocator, .{
        .ports = .{ .tool_catalog = catalog_fake.port() },
    });
    defer std.testing.allocator.free(text);

    try std.testing.expectEqualStrings("{\"tools\":[\"zig_build\"]}", text);
    try std.testing.expectEqual(@as(usize, 1), catalog_fake.calls);
}

test "doctor probes configured backend paths through backend probe port" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var backend_fake = fakes.FakeBackendProbe.init(std.testing.allocator);
    defer backend_fake.deinit();

    try backend_fake.expectCheck(.{ .backend = "zig", .argv = &.{ "zig-bin", "version" }, .cwd = "/workspace", .timeout_ms = 123, .provenance = "discovery.doctor_probe" }, .{ .backend = "zig", .available = true, .basis = "zig version ok" });
    try backend_fake.expectCheck(.{ .backend = "zls", .argv = &.{ "zls-bin", "--version" }, .cwd = "/workspace", .timeout_ms = 123, .provenance = "discovery.doctor_probe" }, .{ .backend = "zls", .available = false, .unavailable_reason = "not installed", .basis = "zls missing" });
    try backend_fake.expectCheck(.{ .backend = "zlint", .argv = &.{ "zlint-bin", "--help" }, .cwd = "/workspace", .timeout_ms = 123, .provenance = "discovery.doctor_probe" }, .{ .backend = "zlint", .available = true, .basis = "zlint help ok" });
    try backend_fake.expectCheck(.{ .backend = "zwanzig", .argv = &.{ "zwanzig-bin", "--help" }, .cwd = "/workspace", .timeout_ms = 123, .provenance = "discovery.doctor_probe" }, .{ .backend = "zwanzig", .available = true, .basis = "zwanzig help ok" });
    try backend_fake.expectCheck(.{ .backend = "zflame", .argv = &.{ "zflame-bin", "--help" }, .cwd = "/workspace", .timeout_ms = 123, .provenance = "discovery.doctor_probe" }, .{ .backend = "zflame", .available = true, .basis = "zflame help ok" });
    try backend_fake.expectCheck(.{ .backend = "diff-folded", .argv = &.{ "diff-bin", "--help" }, .cwd = "/workspace", .timeout_ms = 123, .provenance = "discovery.doctor_probe" }, .{ .backend = "diff-folded", .available = true, .basis = "diff-folded help ok" });

    const value = try workflows.doctorValue(arena.allocator(), .{
        .workspace = .{ .root = "/workspace", .cache_root = "/workspace/.zigars-cache", .transport = "stdio" },
        .tool_paths = .{
            .zig = "zig-bin",
            .zls = "zls-bin",
            .zlint = "zlint-bin",
            .zwanzig = "zwanzig-bin",
            .zflame = "zflame-bin",
            .diff_folded = "diff-bin",
        },
        .ports = .{ .backend_probe = backend_fake.port() },
    }, true, 123);

    const checks = value.object.get("checks").?.array.items;
    try std.testing.expect(checks.len >= 17);
    try std.testing.expectEqualStrings("zig_probe", checks[11].object.get("name").?.string);
    try std.testing.expectEqualStrings("ok", checks[11].object.get("status").?.string);
    try std.testing.expectEqualStrings("zls_probe", checks[12].object.get("name").?.string);
    try std.testing.expectEqualStrings("not installed", checks[12].object.get("status").?.string);
    try std.testing.expectEqualStrings("zls missing", checks[12].object.get("resolution").?.string);
    try backend_fake.verify();
}

test "doctor reports compatible Zig version preflight" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var command_fake = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command_fake.deinit();
    var workspace_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace_fake.deinit();

    try workspace_fake.expectRead(.{ .path = "build.zig.zon", .max_bytes = 256 * 1024, .provenance = "discovery.zig_version_preflight" },
        \\.{
        \\    .minimum_zig_version = "0.16.0",
        \\}
    );
    try command_fake.expectRun(.{
        .argv = &.{ "zig-bin", "version" },
        .cwd = "/workspace",
        .timeout_ms = 700,
        .max_stdout_bytes = 64 * 1024,
        .max_stderr_bytes = 64 * 1024,
        .provenance = "discovery.zig_version_preflight",
    }, .{ .stdout = "0.16.1\n" });

    const value = try workflows.doctorValue(arena.allocator(), .{
        .workspace = .{ .root = "/workspace", .cache_root = "/workspace/.zigars-cache" },
        .tool_paths = .{ .zig = "zig-bin" },
        .ports = .{ .command_runner = command_fake.port(), .workspace = workspace_fake.port() },
    }, true, 700);

    const preflight = findCheck(value.object.get("checks").?.array.items, "zig_version_preflight").?;
    try std.testing.expect(preflight.object.get("ok").?.bool);
    try std.testing.expectEqualStrings("compatible", preflight.object.get("status").?.string);
    try std.testing.expectEqualStrings("0.16.1", preflight.object.get("observed_version").?.string);
    try command_fake.verify();
    try workspace_fake.verify();
}

test "doctor reports incompatible Zig version preflight" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var command_fake = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command_fake.deinit();
    var workspace_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace_fake.deinit();

    try workspace_fake.expectRead(.{ .path = "build.zig.zon", .max_bytes = 256 * 1024, .provenance = "discovery.zig_version_preflight" },
        \\.{
        \\    .minimum_zig_version = "0.16.0",
        \\}
    );
    try command_fake.expectRun(.{
        .argv = &.{ "zig-bin", "version" },
        .cwd = "/workspace",
        .timeout_ms = 700,
        .max_stdout_bytes = 64 * 1024,
        .max_stderr_bytes = 64 * 1024,
        .provenance = "discovery.zig_version_preflight",
    }, .{ .stdout = "0.15.2\n" });

    const value = try workflows.doctorValue(arena.allocator(), .{
        .workspace = .{ .root = "/workspace", .cache_root = "/workspace/.zigars-cache" },
        .tool_paths = .{ .zig = "zig-bin" },
        .ports = .{ .command_runner = command_fake.port(), .workspace = workspace_fake.port() },
    }, true, 700);

    const preflight = findCheck(value.object.get("checks").?.array.items, "zig_version_preflight").?;
    try std.testing.expect(!preflight.object.get("ok").?.bool);
    try std.testing.expectEqualStrings("incompatible", preflight.object.get("status").?.string);
    try std.testing.expect(std.mem.indexOf(u8, preflight.object.get("resolution").?.string, "requires 0.16.0 or newer") != null);
    try command_fake.verify();
    try workspace_fake.verify();
}

test "doctor reports unavailable Zig version preflight when Zig is missing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var command_fake = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command_fake.deinit();
    var workspace_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace_fake.deinit();

    try workspace_fake.expectRead(.{ .path = "build.zig.zon", .max_bytes = 256 * 1024, .provenance = "discovery.zig_version_preflight" },
        \\.{
        \\    .minimum_zig_version = "0.16.0",
        \\}
    );
    try command_fake.expectRunError(.{
        .argv = &.{ "zig-bin", "version" },
        .cwd = "/workspace",
        .timeout_ms = 700,
        .max_stdout_bytes = 64 * 1024,
        .max_stderr_bytes = 64 * 1024,
        .provenance = "discovery.zig_version_preflight",
    }, error.FileNotFound);

    const value = try workflows.doctorValue(arena.allocator(), .{
        .workspace = .{ .root = "/workspace", .cache_root = "/workspace/.zigars-cache" },
        .tool_paths = .{ .zig = "zig-bin" },
        .ports = .{ .command_runner = command_fake.port(), .workspace = workspace_fake.port() },
    }, true, 700);

    const preflight = findCheck(value.object.get("checks").?.array.items, "zig_version_preflight").?;
    try std.testing.expect(!preflight.object.get("ok").?.bool);
    try std.testing.expectEqualStrings("unavailable", preflight.object.get("status").?.string);
    try std.testing.expect(std.mem.indexOf(u8, preflight.object.get("resolution").?.string, "FileNotFound") != null);
    try command_fake.verify();
    try workspace_fake.verify();
}

test "doctor reports unprobed Zig version preflight when backend probes are disabled" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const value = try workflows.doctorValue(arena.allocator(), .{
        .workspace = .{ .root = "/workspace", .cache_root = "/workspace/.zigars-cache" },
        .tool_paths = .{ .zig = "zig-bin" },
    }, false, 700);

    const preflight = findCheck(value.object.get("checks").?.array.items, "zig_version_preflight").?;
    try std.testing.expect(preflight.object.get("ok").? == .null);
    try std.testing.expectEqualStrings("unprobed", preflight.object.get("status").?.string);
}

test "toolchain resolve classifies project Zig version hints through ports" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var command_fake = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command_fake.deinit();
    var workspace_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace_fake.deinit();

    try command_fake.expectRun(.{ .argv = &.{ "zig-bin", "version" }, .cwd = "/workspace", .timeout_ms = 500, .provenance = "discovery.toolchain_resolve.zig" }, .{ .stdout = "0.16.1\n" });
    try command_fake.expectRun(.{ .argv = &.{ "zls-bin", "--version" }, .cwd = "/workspace", .timeout_ms = 500, .provenance = "discovery.toolchain_resolve.zls" }, .{ .stdout = "0.16.0\n" });
    try workspace_fake.expectRead(.{ .path = ".zigversion", .max_bytes = 64 * 1024, .provenance = "discovery.version_hint" }, "0.16.1\n");
    try workspace_fake.expectReadError(.{ .path = ".tool-versions", .max_bytes = 64 * 1024, .provenance = "discovery.tool_versions_hint" }, error.FileNotFound);
    try workspace_fake.expectReadError(.{ .path = "mise.toml", .max_bytes = 128 * 1024, .provenance = "discovery.mise_hint" }, error.FileNotFound);
    try workspace_fake.expectRead(.{ .path = "build.zig.zon", .max_bytes = 256 * 1024, .provenance = "discovery.build_zon_hint" },
        \\.{
        \\    .minimum_zig_version = "0.16.0",
        \\}
    );

    const value = try workflows.toolchainResolveValue(arena.allocator(), .{
        .workspace = .{ .root = "/workspace" },
        .tool_paths = .{ .zig = "zig-bin", .zls = "zls-bin" },
        .ports = .{ .command_runner = command_fake.port(), .workspace = workspace_fake.port() },
    }, false, 500);

    try std.testing.expect(value.object.get("version_match").?.bool);
    try std.testing.expectEqualStrings("exact_match", value.object.get("version_status").?.string);
    try std.testing.expectEqual(@as(i64, 2), value.object.get("zig_hint_count").?.integer);
    try std.testing.expectEqual(@as(usize, 0), value.object.get("issues").?.array.items.len);
    try std.testing.expectEqualStrings("match", value.object.get("zls_pairing_status").?.string);
    try command_fake.verify();
    try workspace_fake.verify();
}

test "toolchain resolve reports mismatched unknown hints unavailable zig and manager probes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var command_fake = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command_fake.deinit();
    var workspace_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace_fake.deinit();

    try command_fake.expectRunError(.{ .argv = &.{ "zig-bin", "version" }, .cwd = "/workspace", .timeout_ms = 700, .provenance = "discovery.toolchain_resolve.zig" }, error.FileNotFound);
    try command_fake.expectRun(.{ .argv = &.{ "zls-bin", "--version" }, .cwd = "/workspace", .timeout_ms = 700, .provenance = "discovery.toolchain_resolve.zls" }, .{ .exit_code = 1, .stderr = "zls failed\n" });
    try workspace_fake.expectRead(.{ .path = ".zigversion", .max_bytes = 64 * 1024, .provenance = "discovery.version_hint" }, "0.16.0\n");
    try workspace_fake.expectRead(.{ .path = ".tool-versions", .max_bytes = 64 * 1024, .provenance = "discovery.tool_versions_hint" },
        \\node 22
        \\zls 0.16.0
        \\zig 0.17.0
    );
    try workspace_fake.expectRead(.{ .path = "mise.toml", .max_bytes = 128 * 1024, .provenance = "discovery.mise_hint" },
        \\[tools]
        \\zig = "nightly"
    );
    try workspace_fake.expectRead(.{ .path = "build.zig.zon", .max_bytes = 256 * 1024, .provenance = "discovery.build_zon_hint" },
        \\.{
        \\    .minimum_zig_version = "0.18.0",
        \\}
    );
    try command_fake.expectRun(.{ .argv = &.{ "mise", "--version" }, .cwd = "/workspace", .timeout_ms = 700, .provenance = "discovery.version_manager_probe" }, .{ .stdout = "mise 1.0\n" });
    try command_fake.expectRun(.{ .argv = &.{ "asdf", "--version" }, .cwd = "/workspace", .timeout_ms = 700, .provenance = "discovery.version_manager_probe" }, .{ .stderr = "asdf 0.14\n" });
    try command_fake.expectRunError(.{ .argv = &.{ "zvm", "version" }, .cwd = "/workspace", .timeout_ms = 700, .provenance = "discovery.version_manager_probe" }, error.FileNotFound);
    try command_fake.expectRun(.{ .argv = &.{ "zigup", "--version" }, .cwd = "/workspace", .timeout_ms = 700, .provenance = "discovery.version_manager_probe" }, .{ .exit_code = 1, .stderr = "zigup missing\n" });

    const value = try workflows.toolchainResolveValue(arena.allocator(), .{
        .workspace = .{ .root = "/workspace" },
        .tool_paths = .{ .zig = "zig-bin", .zls = "zls-bin" },
        .ports = .{ .command_runner = command_fake.port(), .workspace = workspace_fake.port() },
    }, true, 700);

    try std.testing.expect(!value.object.get("zig_ok").?.bool);
    try std.testing.expect(!value.object.get("zls_ok").?.bool);
    try std.testing.expectEqualStrings("unknown", value.object.get("version_status").?.string);
    try std.testing.expectEqualStrings("unknown", value.object.get("zls_pairing_status").?.string);
    try std.testing.expectEqual(@as(i64, 4), value.object.get("zig_hint_count").?.integer);
    try std.testing.expect(value.object.get("issues").?.array.items.len >= 2);
    const managers = value.object.get("managers").?.array.items;
    try std.testing.expect(managers[0].object.get("available").?.bool);
    try std.testing.expect(!managers[2].object.get("available").?.bool);
    try std.testing.expect(!managers[3].object.get("available").?.bool);
    try command_fake.verify();
    try workspace_fake.verify();
}

test "toolchain resolve records active mismatch when backend returns a version" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var command_fake = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command_fake.deinit();
    var workspace_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace_fake.deinit();

    try command_fake.expectRun(.{ .argv = &.{ "zig-bin", "version" }, .cwd = "/workspace", .timeout_ms = 500, .provenance = "discovery.toolchain_resolve.zig" }, .{ .stdout = "0.15.0\n" });
    try command_fake.expectRun(.{ .argv = &.{ "zls-bin", "--version" }, .cwd = "/workspace", .timeout_ms = 500, .provenance = "discovery.toolchain_resolve.zls" }, .{ .stdout = "0.16.0\n" });
    try workspace_fake.expectRead(.{ .path = ".zigversion", .max_bytes = 64 * 1024, .provenance = "discovery.version_hint" }, "0.16.0\n");
    try workspace_fake.expectReadError(.{ .path = ".tool-versions", .max_bytes = 64 * 1024, .provenance = "discovery.tool_versions_hint" }, error.FileNotFound);
    try workspace_fake.expectReadError(.{ .path = "mise.toml", .max_bytes = 128 * 1024, .provenance = "discovery.mise_hint" }, error.FileNotFound);
    try workspace_fake.expectRead(.{ .path = "build.zig.zon", .max_bytes = 256 * 1024, .provenance = "discovery.build_zon_hint" },
        \\.{
        \\    .minimum_zig_version = "0.16.0",
        \\}
    );

    const value = try workflows.toolchainResolveValue(arena.allocator(), .{
        .workspace = .{ .root = "/workspace" },
        .tool_paths = .{ .zig = "zig-bin", .zls = "zls-bin" },
        .ports = .{ .command_runner = command_fake.port(), .workspace = workspace_fake.port() },
    }, false, 500);

    try std.testing.expect(!value.object.get("version_match").?.bool);
    try std.testing.expectEqualStrings("mismatch", value.object.get("version_status").?.string);
    try std.testing.expect(std.mem.indexOf(u8, value.object.get("issues").?.array.items[0].string, "active zig version") != null);
    // Zig 0.15 is outside the supported window, so the ZLS issue states the rule only.
    try std.testing.expectEqualStrings("mismatch", value.object.get("zls_pairing_status").?.string);
    const zls_issue = value.object.get("issues").?.array.items[1].string;
    try std.testing.expect(std.mem.indexOf(u8, zls_issue, "configured ZLS `0.16.0` does not pair with active zig `0.15.0`") != null);
    try std.testing.expect(std.mem.indexOf(u8, zls_issue, "zigars CI validates") == null);
    try command_fake.verify();
    try workspace_fake.verify();
}

test "toolchain resolve flags a ZLS 0.16 release driving a Zig 0.17 toolchain" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var command_fake = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command_fake.deinit();
    var workspace_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace_fake.deinit();

    try command_fake.expectRun(.{ .argv = &.{ "zig-bin", "version" }, .cwd = "/workspace", .timeout_ms = 500, .provenance = "discovery.toolchain_resolve.zig" }, .{ .stdout = "0.17.1\n" });
    try command_fake.expectRun(.{ .argv = &.{ "zls-bin", "--version" }, .cwd = "/workspace", .timeout_ms = 500, .provenance = "discovery.toolchain_resolve.zls" }, .{ .stdout = "0.16.1\n" });
    try workspace_fake.expectReadError(.{ .path = ".zigversion", .max_bytes = 64 * 1024, .provenance = "discovery.version_hint" }, error.FileNotFound);
    try workspace_fake.expectReadError(.{ .path = ".tool-versions", .max_bytes = 64 * 1024, .provenance = "discovery.tool_versions_hint" }, error.FileNotFound);
    try workspace_fake.expectReadError(.{ .path = "mise.toml", .max_bytes = 128 * 1024, .provenance = "discovery.mise_hint" }, error.FileNotFound);
    try workspace_fake.expectReadError(.{ .path = "build.zig.zon", .max_bytes = 256 * 1024, .provenance = "discovery.build_zon_hint" }, error.FileNotFound);

    const value = try workflows.toolchainResolveValue(arena.allocator(), .{
        .workspace = .{ .root = "/workspace" },
        .tool_paths = .{ .zig = "zig-bin", .zls = "zls-bin" },
        .ports = .{ .command_runner = command_fake.port(), .workspace = workspace_fake.port() },
    }, false, 500);

    try std.testing.expectEqualStrings("no_zig_hints", value.object.get("version_status").?.string);
    try std.testing.expectEqualStrings("mismatch", value.object.get("zls_pairing_status").?.string);
    const issues = value.object.get("issues").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), issues.len);
    try std.testing.expect(std.mem.indexOf(u8, issues[0].string, "Use ZLS 0.17.x (zigars CI validates ZLS 0.17.0)") != null);
    try std.testing.expect(std.mem.indexOf(u8, issues[0].string, "ZLS 0.17.x pairs with Zig 0.17.x") != null);
    try command_fake.verify();
    try workspace_fake.verify();
}

test "tool plan uses typed manifest metadata and workspace resolution" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var workspace_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace_fake.deinit();
    try workspace_fake.expectResolve(.{ .path = "src/main.zig", .provenance = "zig_tool_plan" }, "/workspace/src/main.zig");

    const entries = [_]ports.ToolManifestEntry{
        .{
            .name = "zig_check",
            .description = "check a Zig source file",
            .group = "core",
            .plan_kind = "exact_command",
            .plan = .{ .exact_command = .{ .required_file = &.{"ast-check"} } },
        },
    };
    var manifest = StaticManifest{ .entries = entries[0..] };

    const value = try workflows.toolPlanValue(arena.allocator(), .{
        .workspace = .{ .root = "/workspace" },
        .tool_paths = .{ .zig = "zig-bin" },
        .ports = .{ .workspace = workspace_fake.port(), .tool_manifest = manifest.port() },
    }, .{
        .tool = "zig_check",
        .file = "src/main.zig",
        .args = "--color on",
        .timeout_ms = 90_000,
    });

    const argv = value.object.get("argv").?.array.items;
    try std.testing.expectEqualStrings("zig-bin", argv[0].string);
    try std.testing.expectEqualStrings("ast-check", argv[1].string);
    try std.testing.expectEqualStrings("/workspace/src/main.zig", argv[2].string);
    try std.testing.expectEqualStrings("--color", argv[3].string);
    try std.testing.expectEqualStrings("on", argv[4].string);
    try std.testing.expectEqual(@as(i64, 90_000), value.object.get("timeout_ms").?.integer);
    const policy = value.object.get("args_policy").?.object;
    try std.testing.expect(policy.get("allowed").?.bool);
    try std.testing.expectEqualStrings("compiler", policy.get("zig_parse_mode").?.string);
    try workspace_fake.verify();
}

test "tool plans cover argv optional file required path and argument errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var workspace_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace_fake.deinit();
    try workspace_fake.expectResolve(.{ .path = "src/lib.zig", .provenance = "zig_tool_plan" }, "/workspace/src/lib.zig");
    try workspace_fake.expectResolve(.{ .path = "examples", .provenance = "zig_tool_plan" }, "/workspace/examples");

    const entries = [_]ports.ToolManifestEntry{
        .{
            .name = "zig_build",
            .description = "build project",
            .group = "core",
            .plan_kind = "exact_command",
            .plan = .{ .exact_command = .{ .argv = &.{"build"} } },
            .risk = .{ .executes_project_code = true },
        },
        .{
            .name = "zig_check_optional",
            .description = "optional file check",
            .group = "core",
            .plan_kind = "exact_command",
            .plan = .{ .exact_command = .{ .optional_file = .{ .file_args = &.{"ast-check"}, .fallback_args = &.{"fmt"} } } },
        },
        .{
            .name = "zig_path_tool",
            .description = "path-backed tool",
            .group = "core",
            .plan_kind = "exact_command",
            .plan = .{ .exact_command = .{ .required_path = &.{"build"} } },
        },
        .{
            .name = "zig_file_tool",
            .description = "file-backed tool",
            .group = "core",
            .plan_kind = "exact_command",
            .plan = .{ .exact_command = .{ .required_file = &.{"ast-check"} } },
        },
    };
    var manifest = StaticManifest{ .entries = entries[0..] };
    const context = app_context.Context{
        .workspace = .{ .root = "/workspace" },
        .tool_paths = .{ .zig = "zig-bin" },
        .ports = .{ .workspace = workspace_fake.port(), .tool_manifest = manifest.port() },
    };

    const argv = try workflows.toolPlanValue(arena.allocator(), context, .{ .tool = "zig_build", .timeout_ms = -5 });
    try std.testing.expectEqualStrings("build", argv.object.get("argv").?.array.items[1].string);
    try std.testing.expectEqual(@as(i64, 1), argv.object.get("timeout_ms").?.integer);

    const optional_with_file = try workflows.toolPlanValue(arena.allocator(), context, .{ .tool = "zig_check_optional", .file = "src/lib.zig" });
    try std.testing.expectEqualStrings("/workspace/src/lib.zig", optional_with_file.object.get("argv").?.array.items[2].string);

    const required_path = try workflows.toolPlanValue(arena.allocator(), context, .{ .tool = "zig_path_tool", .path = "examples" });
    try std.testing.expectEqualStrings("/workspace/examples", required_path.object.get("argv").?.array.items[2].string);

    const exact_tool = try workflows.toolPlanValue(arena.allocator(), context, .{ .tool = "zig_build" });
    try std.testing.expect(exact_tool.object.get("argv_exact").?.bool);

    // The plan reports the same build-flag verdict the tool call enforces.
    const denied = try workflows.toolPlanValue(arena.allocator(), context, .{ .tool = "zig_build", .args = "install --prefix /tmp/escape" });
    const denied_policy = denied.object.get("args_policy").?.object;
    try std.testing.expect(!denied_policy.get("allowed").?.bool);
    try std.testing.expectEqualStrings("build", denied_policy.get("zig_parse_mode").?.string);
    try std.testing.expectEqualStrings("--prefix", denied_policy.get("denied_arg").?.string);
    try std.testing.expectEqualStrings("install_output", denied_policy.get("policy_reason").?.string);
    // `--debug-log` reads the `--` as its value, so the `--prefix` after it
    // is still a build option and the plan must not call it allowed.
    const bypass = try workflows.toolPlanValue(arena.allocator(), context, .{ .tool = "zig_build", .args = "--debug-log -- --prefix /tmp/escape install" });
    const bypass_policy = bypass.object.get("args_policy").?.object;
    try std.testing.expect(!bypass_policy.get("allowed").?.bool);
    try std.testing.expectEqualStrings("--", bypass_policy.get("denied_arg").?.string);
    try std.testing.expectEqualStrings("--debug-log", bypass_policy.get("denied_flag").?.string);
    try std.testing.expectEqualStrings("build_option_value", bypass_policy.get("policy_reason").?.string);

    try std.testing.expectError(error.MissingTool, workflows.toolPlanValue(arena.allocator(), context, .{}));
    try std.testing.expectError(error.UnknownTool, workflows.toolPlanValue(arena.allocator(), context, .{ .tool = "missing" }));
    try std.testing.expectError(error.MissingFile, workflows.toolPlanValue(arena.allocator(), context, .{ .tool = "zig_file_tool" }));
    try std.testing.expectError(error.MissingPath, workflows.toolPlanValue(arena.allocator(), context, .{ .tool = "zig_path_tool" }));
    try std.testing.expectError(error.InvalidExtraArgs, workflows.toolPlanValue(arena.allocator(), context, .{ .tool = "zig_build", .args = "\"unterminated" }));
    try workspace_fake.verify();
}

test "doctor covers cached backend probes and probe port errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const ErrorProbe = struct {
        /// Implements check workflow logic using caller-owned inputs.
        fn check(_: *anyopaque, _: std.mem.Allocator, request: ports.BackendProbeRequest) ports.PortError!ports.BackendAvailability {
            if (!std.mem.eql(u8, request.provenance, "discovery.doctor_probe")) return error.StaleArguments;
            return error.AccessDenied;
        }
        const vtable = ports.BackendProbe.VTable{ .check = check };
    };
    var token: u8 = 0;
    const probe = ports.BackendProbe{ .ptr = &token, .vtable = &ErrorProbe.vtable };

    const value = try workflows.doctorValue(arena.allocator(), .{
        .workspace = .{ .root = "/workspace", .cache_root = "/workspace/.zigars-cache", .transport = "stdio" },
        .tool_paths = .{
            .zig = "zig-bin",
            .zls = "zls-bin",
            .zlint = "zlint-bin",
            .zwanzig = "zwanzig-bin",
            .zflame = "zflame-bin",
            .diff_folded = "diff-bin",
        },
        .ports = .{ .backend_probe = probe },
        .trust_probe_cache = .{ .zig = .{ .probed = true, .ok = null, .status = "cached status", .resolution = "cached resolution" } },
    }, true, 99);

    const checks = value.object.get("checks").?.array.items;
    try std.testing.expectEqualStrings("cached status", checks[11].object.get("status").?.string);
    try std.testing.expectEqualStrings("AccessDenied", checks[12].object.get("status").?.string);
}

test "status read models expose backend workspace metrics and HTTP fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var command_calls: usize = 7;
    var zls_requests: usize = 3;
    var tool_errors: usize = 2;

    const context = app_context.Context{
        .workspace = .{
            .root = "/workspace",
            .cache_root = "/workspace/.zigars-cache",
            .transport = "http",
            .host = "127.0.0.1",
            .port = 9898,
        },
        .tool_paths = .{
            .zig = "zig-bin",
            .zls = "zls-bin",
            .zlint = "zlint-bin",
            .zwanzig = "zwanzig-bin",
            .zflame = "zflame-bin",
            .diff_folded = "diff-bin",
        },
        .timeouts = .{ .command_ms = 1234, .zls_ms = 5678 },
        .zls_state = .{
            .status = "connected",
            .initialize_response = "{\"capabilities\":{}}",
            .running = true,
            .restart_attempts = 1,
        },
        .counters = .{
            .command_calls = &command_calls,
            .zls_requests = &zls_requests,
            .tool_errors = &tool_errors,
        },
        .caches = .{
            .analysis = .{ .cached = true, .signature = 42, .hits = 4, .refreshes = 1, .bytes = 99 },
            .semantic_index = .{ .cached = true, .signature = 84, .hits = 5, .refreshes = 2, .bytes = 199 },
        },
        .trust_probe_cache = .{
            .zlint = .{ .probed = true, .ok = true, .status = "ok", .resolution = "cached" },
            .zwanzig = .{ .probed = true, .ok = false, .status = "missing", .resolution = "install zwanzig" },
        },
    };

    const backend_catalog = try workflows.backendCatalogValue(arena.allocator(), context, true);
    const backends = backend_catalog.object.get("backends").?.array.items;
    try std.testing.expectEqualStrings("zig-bin", backends[0].object.get("configured_path").?.string);
    try std.testing.expectEqualStrings("zlint-bin", backends[2].object.get("probe_argv").?.array.items[0].string);

    const workspace = try workflows.workspaceInfoValue(arena.allocator(), context);
    try std.testing.expectEqualStrings("/workspace", workspace.object.get("workspace").?.string);
    try std.testing.expectEqualStrings("connected", workspace.object.get("zls_status").?.string);
    try std.testing.expectEqualStrings("missing", workspace.object.get("backend_probe_cache").?.object.get("zwanzig").?.object.get("status").?.string);

    const metrics = try workflows.metricsValue(arena.allocator(), context);
    try std.testing.expectEqual(@as(i64, 7), metrics.object.get("command_calls").?.integer);
    try std.testing.expectEqual(@as(i64, 3), metrics.object.get("zls_requests").?.integer);
    try std.testing.expectEqual(@as(i64, 2), metrics.object.get("tool_errors").?.integer);
    try std.testing.expectEqual(@as(i64, 4), metrics.object.get("analysis_cache").?.object.get("hits").?.integer);
    try std.testing.expectEqualStrings("zigars_metrics", metrics.object.get("kind").?.string);
    try std.testing.expectEqualStrings("summary", metrics.object.get("view").?.string);
    try std.testing.expectEqualStrings("000000000000002a", metrics.object.get("analysis_cache").?.object.get("signature").?.string);

    const http = try workflows.httpStatusValue(arena.allocator(), context);
    try std.testing.expectEqualStrings("http", http.object.get("configured_transport").?.string);
    try std.testing.expectEqual(@as(i64, 9898), http.object.get("port").?.integer);
    try std.testing.expect(http.object.get("http_available").?.bool);
}

test "tool plan reports typed policies for non exact manifest entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const entries = [_]ports.ToolManifestEntry{
        .{
            .name = "zig_build",
            .description = "build project",
            .group = "core",
            .plan_kind = "exact_command",
            .plan = .{ .exact_command = .{ .argv = &.{"build"} } },
            .risk = .{ .executes_project_code = true },
        },
        .{
            .name = "zig_env",
            .description = "dynamic env",
            .group = "core",
            .plan_kind = "dynamic_command",
            .plan = .{ .dynamic_command = "argv depends on requested env fields" },
            .risk = .{ .executes_backend = true },
        },
        .{
            .name = "zig_hover",
            .description = "hover",
            .group = "zls",
            .plan_kind = "zls_request",
            .plan = .{ .zls_request = .{
                .method = "textDocument/hover",
                .requires_document_sync = true,
                .mutates_document_state = false,
                .required_capability = "hoverProvider",
            } },
            .risk = .{ .mutates_lsp_state = true },
        },
        .{
            .name = "zig_rename",
            .description = "rename",
            .group = "zls",
            .read_only = false,
            .plan_kind = "apply_gated_mutation",
            .plan = .{ .apply_gated_mutation = "preview workspace edit before apply" },
            .risk = .{
                .writes_source = true,
                .writes_require_apply = true,
                .preview_by_default = true,
                .mutates_lsp_state = true,
            },
        },
        .{
            .name = "zig_flamegraph",
            .description = "render flamegraph",
            .group = "profiling",
            .read_only = false,
            .plan_kind = "workspace_artifact",
            .plan = .{ .workspace_artifact = "writes SVG artifact" },
            .risk = .{ .writes_artifacts = true, .executes_backend = true },
        },
        .{
            .name = "zig_project_scan",
            .description = "scan source",
            .group = "static",
            .plan_kind = "pure_analysis",
            .plan = .{ .pure_analysis = "reads workspace source through ports" },
        },
        .{
            .name = "zig_session_reset",
            .description = "reset session",
            .group = "agent",
            .plan_kind = "not_plannable",
            .plan = .{ .not_plannable = "stateful session operation" },
        },
    };
    var manifest = StaticManifest{ .entries = entries[0..] };
    const context = app_context.Context{
        .workspace = .{ .root = "/workspace" },
        .ports = .{ .tool_manifest = manifest.port() },
    };

    const dynamic = try workflows.toolPlanValue(arena.allocator(), context, .{ .tool = "zig_env" });
    try std.testing.expect(dynamic.object.get("command_backed").?.bool);
    try std.testing.expect(!dynamic.object.get("argv_exact").?.bool);
    try std.testing.expectEqualStrings("low", dynamic.object.get("risk_level").?.string);

    const zls = try workflows.toolPlanValue(arena.allocator(), context, .{ .tool = "zig_hover" });
    try std.testing.expectEqualStrings("zls", zls.object.get("backend").?.string);
    try std.testing.expectEqualStrings("textDocument/hover", zls.object.get("method").?.string);
    try std.testing.expectEqualStrings("medium", zls.object.get("risk_level").?.string);

    const rename = try workflows.toolPlanValue(arena.allocator(), context, .{ .tool = "zig_rename" });
    try std.testing.expect(rename.object.get("apply_gated").?.bool);
    try std.testing.expect(rename.object.get("preview_by_default").?.bool);
    try std.testing.expectEqualStrings("high", rename.object.get("risk_level").?.string);

    const artifact = try workflows.toolPlanValue(arena.allocator(), context, .{ .tool = "zig_flamegraph" });
    try std.testing.expect(artifact.object.get("writes_artifact").?.bool);
    try std.testing.expect(artifact.object.get("command_backed").?.bool);
    try std.testing.expectEqualStrings("medium", artifact.object.get("risk_level").?.string);

    const pure = try workflows.toolPlanValue(arena.allocator(), context, .{ .tool = "zig_project_scan" });
    try std.testing.expect(pure.object.get("supported").?.bool);
    try std.testing.expect(!pure.object.get("command_backed").?.bool);

    const blocked = try workflows.toolPlanValue(arena.allocator(), context, .{ .tool = "zig_session_reset" });
    try std.testing.expect(!blocked.object.get("supported").?.bool);
    try std.testing.expectEqualStrings("not_plannable", blocked.object.get("plan_kind").?.string);
}

test "doctor and workspace info expose the parser/toolchain comparison" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // Without probe_backends the doctor reads the version cache only.
    var mismatched: fakes.FakeToolchainVersion = .{ .parser_version = "0.17.1", .version = "0.16.0" };
    const doctor = try workflows.doctorValue(allocator, .{
        .workspace = .{ .root = "/workspace", .cache_root = "/workspace/.zigars-cache" },
        .ports = .{ .toolchain_version = mismatched.port() },
    }, false, 100);
    try std.testing.expectEqual(@as(usize, 0), mismatched.probe_calls);
    try std.testing.expectEqual(@as(usize, 1), mismatched.cached_only_calls);
    try std.testing.expect(doctor.object.get("toolchain_mismatch").?.bool);
    const toolchain = doctor.object.get("toolchain").?.object;
    try std.testing.expectEqualStrings("0.17.1", toolchain.get("parser_zig_version").?.string);
    try std.testing.expectEqualStrings("0.16.0", toolchain.get("project_zig_version").?.string);
    try std.testing.expectEqualStrings("0.16.x", toolchain.get("supported_window").?.array.items[0].string);
    const check = findCheck(doctor.object.get("checks").?.array.items, "parser_toolchain").?.object;
    try std.testing.expect(!check.get("ok").?.bool);
    try std.testing.expectEqualStrings("mismatch", check.get("status").?.string);
    try std.testing.expect(std.mem.indexOf(u8, check.get("resolution").?.string, "drop one confidence tier") != null);

    // A matching project, with an out-of-window release called out.
    var newer: fakes.FakeToolchainVersion = .{ .parser_version = "0.18.0", .version = "0.18.2" };
    const outside = try workflows.doctorValue(allocator, .{ .ports = .{ .toolchain_version = newer.port() } }, true, 100);
    try std.testing.expectEqual(@as(usize, 1), newer.probe_calls);
    const outside_check = findCheck(outside.object.get("checks").?.array.items, "parser_toolchain").?.object;
    try std.testing.expect(outside_check.get("ok").?.bool);
    try std.testing.expectEqualStrings("match", outside_check.get("status").?.string);
    try std.testing.expect(std.mem.indexOf(u8, outside_check.get("resolution").?.string, "outside the supported window") != null);

    // No probe port: the project version is unknown and `ok` is null.
    const unknown = try workflows.doctorValue(allocator, .{}, false, 100);
    const unknown_check = findCheck(unknown.object.get("checks").?.array.items, "parser_toolchain").?.object;
    try std.testing.expect(unknown_check.get("ok").? == .null);
    try std.testing.expectEqualStrings("unknown", unknown_check.get("status").?.string);
    try std.testing.expect(!unknown.object.get("toolchain_mismatch").?.bool);

    // Workspace info never probes.
    var cached: fakes.FakeToolchainVersion = .{ .parser_version = "0.17.1", .version = "0.17.0" };
    const info = try workflows.workspaceInfoValue(allocator, .{ .ports = .{ .toolchain_version = cached.port() } });
    try std.testing.expectEqual(@as(usize, 0), cached.probe_calls);
    try std.testing.expect(!info.object.get("toolchain_mismatch").?.bool);
    try std.testing.expect(info.object.get("toolchain").?.object.get("match").?.bool);
    try std.testing.expectEqualStrings("cached", info.object.get("toolchain").?.object.get("version_lookup").?.string);
}
