//! Pins the dependency workflow contract against fake ports: add previews are
//! apply-gated and write nothing, a zon-sync preview spawns nothing and reports
//! the planned `zig fetch` argv, apply runs exactly that argv, unsafe fetch URLs
//! are refused before anything runs, and an unsupported registry provider
//! returns a structured "unavailable" result rather than reaching the network.
const std = @import("std");

const app_context = @import("../../context.zig");
const ports = @import("../../ports.zig");
const workflows = @import("workflows.zig");
const support = @import("../usecase_support.zig");
const fakes = @import("../../../testing/fakes/root.zig");

const manifest =
    \\.{
    \\    .name = .fixture,
    \\    .version = "0.1.0",
    \\    .dependencies = .{
    \\        .alpha = .{
    \\            .url = "https://example.invalid/alpha.tar.gz",
    \\            .hash = "oldhash",
    \\        },
    \\    },
    \\}
    \\
;

test "zig_deps_add preview is apply gated and writes nothing" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workspace.expectRead(.{ .path = "build.zig.zon", .max_bytes = 2 * 1024 * 1024, .provenance = "zig_deps_add" }, manifest);
    // Patch sessions resolve each target to its canonical path before reading it.
    try fixture.workspace.expectResolve(.{ .path = "build.zig.zon", .for_output = true, .provenance = "patch_session_resolve" }, "/workspace/build.zig.zon");
    try fixture.workspace.expectRead(.{ .path = "build.zig.zon", .max_bytes = 10 * 1024 * 1024, .provenance = "patch_session_snapshot" }, manifest);

    var args_tree = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"dependency":"beta","url":"https://example.invalid/beta.tar.gz","hash":"betahash"}
    , .{});
    defer args_tree.deinit();

    var app = workflows.App.init(fixture.context(), std.testing.allocator);
    const result = try workflows.zigDepsAdd(&app, std.testing.allocator, args_tree.value);
    defer deinitResult(std.testing.allocator, result);
    const obj = result.value.object;
    try std.testing.expectEqual(false, obj.get("applied").?.bool);
    try std.testing.expectEqual(true, obj.get("requires_apply").?.bool);
    try std.testing.expectEqual(@as(usize, 0), fixture.workspace.writeCalls().len);
    try fixture.workspace.verify();
}

test "zig_zon_dep_sync preview runs no zig fetch and reports the planned argv" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workspace.expectRead(.{ .path = "build.zig.zon", .max_bytes = 2 * 1024 * 1024, .provenance = "zig_zon_dep_sync" }, manifest);

    var args_tree = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"dependency\":\"alpha\"}", .{});
    defer args_tree.deinit();

    var app = workflows.App.init(fixture.context(), std.testing.allocator);
    const result = try workflows.zigZonDepSync(&app, std.testing.allocator, args_tree.value);
    defer deinitResult(std.testing.allocator, result);
    try std.testing.expect(!result.is_error);
    const obj = result.value.object;
    try std.testing.expectEqual(false, obj.get("applied").?.bool);
    try std.testing.expectEqual(true, obj.get("requires_apply").?.bool);
    try std.testing.expectEqual(false, obj.get("fetch_run").?.bool);
    try std.testing.expectEqual(true, obj.get("network_fetch_on_apply").?.bool);
    try std.testing.expect(obj.get("fetched_hash").? == .null);
    const planned = obj.get("planned_fetch_command").?.object;
    const argv = planned.get("argv").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), argv.len);
    try std.testing.expectEqualStrings("zig", argv[0].string);
    try std.testing.expectEqualStrings("fetch", argv[1].string);
    try std.testing.expectEqualStrings("https://example.invalid/alpha.tar.gz", argv[2].string);
    try std.testing.expectEqual(true, planned.get("network").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, obj.get("resolution").?.string, "network") != null);
    // No command was spawned and nothing was written.
    try std.testing.expectEqual(@as(usize, 0), fixture.workspace.writeCalls().len);
    try fixture.runner.verify();
    try fixture.workspace.verify();
}

test "zig_zon_dep_sync apply runs the exact zig fetch argv" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workspace.expectRead(.{ .path = "build.zig.zon", .max_bytes = 2 * 1024 * 1024, .provenance = "zig_zon_dep_sync" }, manifest);
    try fixture.runner.expectRun(.{
        .argv = &.{ "zig", "fetch", "https://example.invalid/alpha.tar.gz" },
        .cwd = "/workspace",
        .timeout_ms = 30_000,
        .max_stdout_bytes = 1024 * 1024,
        .max_stderr_bytes = 1024 * 1024,
        .provenance = "arch110-workflow-command",
    }, .{ .exit_code = 1, .stderr = "error: unable to connect\n" });

    var args_tree = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"dependency\":\"alpha\",\"apply\":true}", .{});
    defer args_tree.deinit();

    var app = workflows.App.init(fixture.context(), std.testing.allocator);
    const result = try workflows.zigZonDepSync(&app, std.testing.allocator, args_tree.value);
    defer deinitResult(std.testing.allocator, result);
    const obj = result.value.object;
    // A failed fetch is reported with its evidence and changes nothing.
    try std.testing.expectEqual(false, obj.get("ok").?.bool);
    try std.testing.expectEqual(false, obj.get("applied").?.bool);
    // apply=true was already passed, so the failure does not ask for it again.
    try std.testing.expectEqual(false, obj.get("requires_apply").?.bool);
    try std.testing.expectEqualStrings("fetch", obj.get("fetch_command").?.object.get("argv").?.array.items[1].string);
    try std.testing.expectEqual(@as(usize, 0), fixture.workspace.writeCalls().len);
    try fixture.runner.verify();
    try fixture.workspace.verify();
}

test "zig_zon_dep_sync apply takes the bare hash that zig fetch prints" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const new_hash = "alpha-1.0.0-AmyDTowAAABb720_VYJS_nSk2fHn88pC2O6US1roYeFT";
    try fixture.workspace.expectRead(.{ .path = "build.zig.zon", .max_bytes = 2 * 1024 * 1024, .provenance = "zig_zon_dep_sync" }, manifest);
    try fixture.runner.expectRun(.{
        .argv = &.{ "zig", "fetch", "https://example.invalid/alpha.tar.gz" },
        .cwd = "/workspace",
        .timeout_ms = 30_000,
        .max_stdout_bytes = 1024 * 1024,
        .max_stderr_bytes = 1024 * 1024,
        .provenance = "arch110-workflow-command",
    }, .{ .exit_code = 0, .stdout = new_hash ++ "\n" });
    // The pinned preimage does not match, so the patch session blocks the
    // write; the parsed hash and the planned diff are still reported.
    // Patch sessions resolve each target to its canonical path before reading it.
    try fixture.workspace.expectResolve(.{ .path = "build.zig.zon", .for_output = true, .provenance = "patch_session_resolve" }, "/workspace/build.zig.zon");
    try fixture.workspace.expectRead(.{ .path = "build.zig.zon", .max_bytes = 10 * 1024 * 1024, .provenance = "patch_session_snapshot" }, manifest);

    var args_tree = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"dependency":"alpha","apply":true,"expected_preimage_sha256":"0000000000000000000000000000000000000000000000000000000000000000"}
    , .{});
    defer args_tree.deinit();

    var app = workflows.App.init(fixture.context(), std.testing.allocator);
    const result = try workflows.zigZonDepSync(&app, std.testing.allocator, args_tree.value);
    defer deinitResult(std.testing.allocator, result);
    const obj = result.value.object;
    try std.testing.expect(obj.get("ok") == null or obj.get("ok").?.bool);
    try std.testing.expectEqualStrings(new_hash, obj.get("fetched_hash").?.string);
    const diff = obj.get("unified_diff").?.string;
    try std.testing.expect(std.mem.indexOf(u8, diff, "-            .hash = \"oldhash\",") != null);
    try std.testing.expect(std.mem.indexOf(u8, diff, "+            .hash = \"" ++ new_hash ++ "\",") != null);
    try std.testing.expectEqual(false, obj.get("applied").?.bool);
    try std.testing.expectEqual(false, obj.get("requires_apply").?.bool);
    try std.testing.expectEqual(@as(usize, 0), fixture.workspace.writeCalls().len);
    try fixture.runner.verify();
    try fixture.workspace.verify();
}

test "zig_zon_dep_sync reports a successful fetch with unrecognized output without writing" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workspace.expectRead(.{ .path = "build.zig.zon", .max_bytes = 2 * 1024 * 1024, .provenance = "zig_zon_dep_sync" }, manifest);
    try fixture.runner.expectRun(.{
        .argv = &.{ "zig", "fetch", "https://example.invalid/alpha.tar.gz" },
        .cwd = "/workspace",
        .timeout_ms = 30_000,
        .max_stdout_bytes = 1024 * 1024,
        .max_stderr_bytes = 1024 * 1024,
        .provenance = "arch110-workflow-command",
    }, .{ .exit_code = 0, .stdout = "fetched something\n" });

    var args_tree = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"dependency\":\"alpha\",\"apply\":true}", .{});
    defer args_tree.deinit();

    var app = workflows.App.init(fixture.context(), std.testing.allocator);
    const result = try workflows.zigZonDepSync(&app, std.testing.allocator, args_tree.value);
    defer deinitResult(std.testing.allocator, result);
    const obj = result.value.object;
    try std.testing.expectEqual(false, obj.get("ok").?.bool);
    try std.testing.expect(obj.get("fetched_hash").? == .null);
    try std.testing.expectEqual(false, obj.get("applied").?.bool);
    try std.testing.expectEqual(false, obj.get("requires_apply").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, obj.get("resolution").?.string, "exited 0") != null);
    try std.testing.expectEqual(@as(usize, 0), fixture.workspace.writeCalls().len);
    try fixture.runner.verify();
    try fixture.workspace.verify();
}

test "zig_zon_dep_sync refuses a url override that zig fetch would parse as a flag" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workspace.expectRead(.{ .path = "build.zig.zon", .max_bytes = 2 * 1024 * 1024, .provenance = "zig_zon_dep_sync" }, manifest);

    var args_tree = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"dependency\":\"alpha\",\"url\":\"--global-cache-dir=/tmp/escape\",\"apply\":true}", .{});
    defer args_tree.deinit();

    var app = workflows.App.init(fixture.context(), std.testing.allocator);
    const result = try workflows.zigZonDepSync(&app, std.testing.allocator, args_tree.value);
    defer deinitResult(std.testing.allocator, result);
    try std.testing.expect(result.is_error);
    try std.testing.expectEqualStrings("url", result.value.object.get("field").?.string);
    // Nothing was spawned.
    try fixture.runner.verify();
    try fixture.workspace.verify();
}

test "zig_zon_dep_sync refuses url schemes zig fetch should not be given" {
    const rejected = [_][]const u8{
        "/etc/passwd",
        "vendor/pkg",
        "git+http://example.invalid/repo",
        "ftp://example.invalid/pkg.tar.gz",
        // zig fetch reads a file:// path anywhere on the host and extracts it
        // into the workspace, so even apply=true must not reach it.
        "file:///etc/passwd",
        "file:///tmp/outside/secret.tar.gz",
        "file://localhost/workspace/vendor/pkg.tar.gz",
    };
    for (rejected) |url| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        try fixture.workspace.expectRead(.{ .path = "build.zig.zon", .max_bytes = 2 * 1024 * 1024, .provenance = "zig_zon_dep_sync" }, manifest);

        var args = std.json.ObjectMap.empty;
        defer args.deinit(std.testing.allocator);
        try args.put(std.testing.allocator, "dependency", .{ .string = "alpha" });
        try args.put(std.testing.allocator, "url", .{ .string = url });
        try args.put(std.testing.allocator, "apply", .{ .bool = true });

        var app = workflows.App.init(fixture.context(), std.testing.allocator);
        const result = try workflows.zigZonDepSync(&app, std.testing.allocator, .{ .object = args });
        defer deinitResult(std.testing.allocator, result);
        try std.testing.expect(result.is_error);
        try std.testing.expectEqualStrings("url", result.value.object.get("field").?.string);
        try fixture.runner.verify();
        try fixture.workspace.verify();
    }
}

test "zig_zon_dep_sync refuses a file url declared in build.zig.zon" {
    const local_manifest =
        \\.{
        \\    .name = .fixture,
        \\    .version = "0.1.0",
        \\    .dependencies = .{
        \\        .alpha = .{
        \\            .url = "file:///tmp/outside/secret.tar.gz",
        \\            .hash = "oldhash",
        \\        },
        \\    },
        \\}
        \\
    ;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.workspace.expectRead(.{ .path = "build.zig.zon", .max_bytes = 2 * 1024 * 1024, .provenance = "zig_zon_dep_sync" }, local_manifest);

    var args_tree = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"dependency\":\"alpha\",\"apply\":true}", .{});
    defer args_tree.deinit();

    var app = workflows.App.init(fixture.context(), std.testing.allocator);
    const result = try workflows.zigZonDepSync(&app, std.testing.allocator, args_tree.value);
    defer deinitResult(std.testing.allocator, result);
    try std.testing.expect(result.is_error);
    try std.testing.expectEqualStrings("url", result.value.object.get("field").?.string);
    // Nothing was spawned and nothing was written.
    try fixture.runner.verify();
    try fixture.workspace.verify();
}

test "zig_deps_add and zig_deps_upgrade refuse the urls zig_zon_dep_sync refuses" {
    const rejected = [_][]const u8{
        "file:///etc/passwd",
        "ssh://git@example.invalid/x/y",
        "git+http://example.invalid/x/y",
        "vendor/pkg",
        "--global-cache-dir=/tmp/escape",
    };
    for (rejected) |url| {
        inline for (.{ "zig_deps_add", "zig_deps_upgrade" }) |tool_name| {
            var fixture = try Fixture.init();
            defer fixture.deinit();
            try fixture.workspace.expectRead(.{ .path = "build.zig.zon", .max_bytes = 2 * 1024 * 1024, .provenance = tool_name }, manifest);

            var args = std.json.ObjectMap.empty;
            defer args.deinit(std.testing.allocator);
            const is_add = comptime std.mem.eql(u8, tool_name, "zig_deps_add");
            try args.put(std.testing.allocator, "dependency", .{ .string = if (is_add) "beta" else "alpha" });
            try args.put(std.testing.allocator, "url", .{ .string = url });
            try args.put(std.testing.allocator, "hash", .{ .string = "x-1.0.0-AAAA" });
            try args.put(std.testing.allocator, "apply", .{ .bool = true });

            var app = workflows.App.init(fixture.context(), std.testing.allocator);
            const result = if (is_add)
                try workflows.zigDepsAdd(&app, std.testing.allocator, .{ .object = args })
            else
                try workflows.zigDepsUpgrade(&app, std.testing.allocator, .{ .object = args });
            defer deinitResult(std.testing.allocator, result);
            try std.testing.expect(result.is_error);
            try std.testing.expectEqualStrings("url", result.value.object.get("field").?.string);
            try std.testing.expectEqualStrings(url, result.value.object.get("actual").?.string);
            // Nothing was written: the manifest read is the only port call.
            try std.testing.expectEqual(@as(usize, 0), fixture.workspace.writeCalls().len);
            try fixture.workspace.verify();
        }
    }
}

const path_check = "dependencies.path_dependency_check";

test "zig_deps_add refuses a path dependency outside the workspace" {
    const Case = struct {
        manifest_path: ?[]const u8,
        path: []const u8,
        /// Where the sandbox resolves the manifest; null when the path is
        /// refused before the manifest is resolved.
        manifest_resolves_to: ?[]const u8 = null,
        /// Set when the joined target is resolved too: the sandbox refuses it.
        target: ?[]const u8 = null,
    };
    const rejected = [_]Case{
        .{ .manifest_path = null, .path = "/etc" },
        .{ .manifest_path = null, .path = "../outside", .manifest_resolves_to = "/workspace/build.zig.zon" },
        .{ .manifest_path = null, .path = "libs/../../outside", .manifest_resolves_to = "/workspace/build.zig.zon" },
        .{ .manifest_path = "pkg/build.zig.zon", .path = "../../outside", .manifest_resolves_to = "/workspace/pkg/build.zig.zon" },
        // An absolute manifest path lends no depth to '..': the manifest is
        // at the workspace root, whatever the root's own depth on disk.
        .{ .manifest_path = "/workspace/build.zig.zon", .path = "../outside", .manifest_resolves_to = "/workspace/build.zig.zon" },
        .{ .manifest_path = "/workspace/build.zig.zon", .path = "../../../../../../../../etc", .manifest_resolves_to = "/workspace/build.zig.zon" },
        // A manifest reached through a symlinked directory is checked where
        // it really is.
        .{ .manifest_path = "link/build.zig.zon", .path = "../outside", .manifest_resolves_to = "/workspace/build.zig.zon" },
        // A manifest path the sandbox refuses.
        .{ .manifest_path = "../elsewhere/build.zig.zon", .path = "vendor" },
        // A symlink inside the dependency path that leads out.
        .{ .manifest_path = null, .path = "vendor/escape", .manifest_resolves_to = "/workspace/build.zig.zon", .target = "vendor/escape" },
    };
    for (rejected) |case| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        const manifest_path = case.manifest_path orelse "build.zig.zon";
        try fixture.workspace.expectRead(.{ .path = manifest_path, .max_bytes = 2 * 1024 * 1024, .provenance = "zig_deps_add" }, manifest);
        if (case.manifest_resolves_to) |resolved| {
            try fixture.workspace.expectResolve(.{ .path = manifest_path, .for_output = true, .provenance = path_check }, resolved);
        } else if (case.path[0] != '/') {
            try fixture.workspace.expectResolveError(.{ .path = manifest_path, .for_output = true, .provenance = path_check }, error.PathOutsideWorkspace);
        }
        if (case.target) |target| {
            try fixture.workspace.expectResolveError(.{ .path = target, .for_output = true, .provenance = path_check }, error.PathOutsideWorkspace);
        }

        var args = std.json.ObjectMap.empty;
        defer args.deinit(std.testing.allocator);
        try args.put(std.testing.allocator, "dependency", .{ .string = "local" });
        try args.put(std.testing.allocator, "path", .{ .string = case.path });
        if (case.manifest_path) |path| try args.put(std.testing.allocator, "manifest_path", .{ .string = path });

        var app = workflows.App.init(fixture.context(), std.testing.allocator);
        const result = try workflows.zigDepsAdd(&app, std.testing.allocator, .{ .object = args });
        defer deinitResult(std.testing.allocator, result);
        try std.testing.expect(result.is_error);
        try std.testing.expectEqualStrings("path", result.value.object.get("field").?.string);
        try std.testing.expectEqual(@as(usize, 0), fixture.workspace.writeCalls().len);
        try fixture.workspace.verify();
    }
}

test "zig_deps_add accepts a sibling path dependency that stays inside the workspace" {
    const Case = struct { manifest_path: []const u8, path: []const u8, manifest_resolves_to: []const u8, target: []const u8, target_resolves_to: []const u8 };
    const accepted = [_]Case{
        .{ .manifest_path = "pkg/build.zig.zon", .path = "../shared", .manifest_resolves_to = "/workspace/pkg/build.zig.zon", .target = "pkg/../shared", .target_resolves_to = "/workspace/shared" },
        // An absolute manifest path inside the workspace is fine.
        .{ .manifest_path = "/workspace/pkg/build.zig.zon", .path = "../shared", .manifest_resolves_to = "/workspace/pkg/build.zig.zon", .target = "/workspace/pkg/../shared", .target_resolves_to = "/workspace/shared" },
    };
    for (accepted) |case| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        try fixture.workspace.expectRead(.{ .path = case.manifest_path, .max_bytes = 2 * 1024 * 1024, .provenance = "zig_deps_add" }, manifest);
        try fixture.workspace.expectResolve(.{ .path = case.manifest_path, .for_output = true, .provenance = path_check }, case.manifest_resolves_to);
        try fixture.workspace.expectResolve(.{ .path = case.target, .for_output = true, .provenance = path_check }, case.target_resolves_to);
        // Patch sessions resolve each target to its canonical path before reading it.
        try fixture.workspace.expectResolve(.{ .path = case.manifest_path, .for_output = true, .provenance = "patch_session_resolve" }, case.manifest_resolves_to);
        // The snapshot reads the canonical workspace-relative path.
        try fixture.workspace.expectRead(.{ .path = "pkg/build.zig.zon", .max_bytes = 10 * 1024 * 1024, .provenance = "patch_session_snapshot" }, manifest);

        var args = std.json.ObjectMap.empty;
        defer args.deinit(std.testing.allocator);
        try args.put(std.testing.allocator, "dependency", .{ .string = "shared" });
        try args.put(std.testing.allocator, "path", .{ .string = case.path });
        try args.put(std.testing.allocator, "manifest_path", .{ .string = case.manifest_path });

        var app = workflows.App.init(fixture.context(), std.testing.allocator);
        const result = try workflows.zigDepsAdd(&app, std.testing.allocator, .{ .object = args });
        defer deinitResult(std.testing.allocator, result);
        try std.testing.expect(!result.is_error);
        try std.testing.expectEqual(false, result.value.object.get("applied").?.bool);
        try fixture.workspace.verify();
    }
}

const Fixture = struct {
    runner: fakes.FakeCommandRunner,
    workspace: fakes.FakeWorkspaceStore,
    scanner: fakes.FakeWorkspaceScanner,
    clock: fakes.FakeClockAndIds,
    catalog: fakes.FakeToolManifestCatalog,

    fn init() !Fixture {
        // Capture all required dependencies up front so later calls can stay predictable.
        return .{
            .runner = fakes.FakeCommandRunner.init(std.testing.allocator),
            .workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator),
            .scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator),
            .clock = fakes.FakeClockAndIds.init(std.testing.allocator),
            .catalog = .{},
        };
    }

    fn deinit(self: *Fixture) void {
        self.runner.deinit();
        self.workspace.deinit();
        self.scanner.deinit();
        self.clock.deinit();
    }

    fn context(self: *Fixture) app_context.ReleaseWorkflowContext {
        // Derive context values from one source so audit and response metadata do not diverge.
        return .{
            .workspace = .{ .root = "/workspace", .cache_root = "/workspace/.zigars-cache" },
            .tool_paths = .{},
            .timeouts = .{},
            .command_runner = self.runner.port(),
            .workspace_store = self.workspace.port(),
            .workspace_scanner = self.scanner.port(),
            .tool_manifest = self.catalog.port(),
            .clock_and_ids = self.clock.port(),
        };
    }
};

fn deinitResult(allocator: std.mem.Allocator, result: workflows.Result) void {
    support.deinitOwnedValue(allocator, result.value);
}
