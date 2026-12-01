//! Tests for parser/toolchain awareness: metadata on matching toolchains,
//! confidence downgrade and limitations on a mismatch, single-file and
//! workspace `zig ast-check` cross-checks, and cache-only callers.
const std = @import("std");

const awareness = @import("toolchain_awareness.zig");
const ports = @import("../../ports.zig");
const fakes = @import("../../../testing/fakes/root.zig");

/// Parser release the fake probe reports, and a project release on the other
/// side of it for mismatch fixtures.
const parser_release = "0.17.1";
const other_release = "0.16.0";

/// Expected build.zig.zon read issued by detection.
fn buildZonRead() ports.WorkspaceReadRequest {
    return .{ .path = "build.zig.zon", .max_bytes = 256 * 1024, .provenance = "static_analysis.toolchain_minimum" };
}

/// Expected `zig ast-check` run for one resolved file.
fn astCheckRun(comptime resolved: []const u8) ports.CommandRequest {
    return .{
        .argv = &.{ "zig", "ast-check", resolved },
        .cwd = "/repo",
        .timeout_ms = awareness.crosscheck_timeout_ms,
        .max_stdout_bytes = 16 * 1024,
        .max_stderr_bytes = 16 * 1024,
        .provenance = "static_analysis.syntax_crosscheck",
    };
}

/// Expected resolve request for a cross-checked file.
fn crosscheckResolve(path: []const u8) ports.WorkspaceResolveRequest {
    return .{ .path = path, .provenance = "static_analysis.syntax_crosscheck" };
}

/// Result object with the metadata a parser-backed tool carries before stamping.
fn parserResult(allocator: std.mem.Allocator) !std.json.ObjectMap {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_ast_decl_summary" });
    try obj.put(allocator, "confidence", .{ .string = "high" });
    var limitations = std.json.Array.init(allocator);
    try limitations.append(.{ .string = "parser limitation" });
    try obj.put(allocator, "limitations", .{ .array = limitations });
    var basis = std.json.ObjectMap.empty;
    try basis.put(allocator, "confidence", .{ .string = "high" });
    var basis_limitations = std.json.Array.init(allocator);
    try basis_limitations.append(.{ .string = "parser limitation" });
    try basis.put(allocator, "limitations", .{ .array = basis_limitations });
    try obj.put(allocator, "evidence_basis", .{ .object = basis });
    return obj;
}

/// Static-analysis-shaped dependencies over the given fakes.
fn testDeps(version: *fakes.FakeToolchainVersion, runner: *fakes.FakeCommandRunner, store: *fakes.FakeWorkspaceStore, scanner: *fakes.FakeWorkspaceScanner) awareness.Deps {
    return .{
        .workspace_root = "/repo",
        .zig_path = "zig",
        .command_timeout_ms = 300_000,
        .toolchain_version = version.port(),
        .command_runner = runner.port(),
        .workspace_store = store.port(),
        .workspace_scanner = scanner.port(),
    };
}

/// Returns the string items of an array field.
fn stringItems(obj: std.json.ObjectMap, field: []const u8) []const std.json.Value {
    return obj.get(field).?.array.items;
}

/// True when any string in an array field contains `needle`.
fn anyItemContains(items: []const std.json.Value, needle: []const u8) bool {
    for (items) |item| if (std.mem.indexOf(u8, item.string, needle) != null) return true;
    return false;
}

test "matching toolchains add metadata without changing confidence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var version: fakes.FakeToolchainVersion = .{ .version = parser_release };
    var runner = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer runner.deinit();
    var store = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer store.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    try store.expectRead(buildZonRead(), ".{ .minimum_zig_version = \"0.16.0\" }");

    var obj = try parserResult(allocator);
    try awareness.stamp(allocator, &obj, testDeps(&version, &runner, &store, &scanner), .{ .file = .{ .path = "src/a.zig", .parser_ok = true } });

    const toolchain = obj.get("toolchain").?.object;
    try std.testing.expectEqualStrings(parser_release, toolchain.get("parser_zig_version").?.string);
    try std.testing.expectEqualStrings(parser_release, toolchain.get("project_zig_version").?.string);
    try std.testing.expectEqualStrings("zig_version", toolchain.get("project_version_source").?.string);
    try std.testing.expectEqualStrings("0.16.0", toolchain.get("minimum_zig_version").?.string);
    try std.testing.expect(toolchain.get("match").?.bool);
    try std.testing.expect(toolchain.get("project_in_supported_window").?.bool);
    try std.testing.expectEqual(@as(usize, 2), toolchain.get("supported_window").?.array.items.len);
    try std.testing.expectEqualStrings("fresh", toolchain.get("version_lookup").?.string);
    try std.testing.expect(!obj.get("toolchain_mismatch").?.bool);
    try std.testing.expectEqualStrings("high", obj.get("confidence").?.string);
    try std.testing.expectEqual(@as(usize, 1), stringItems(obj, "limitations").len);
    try std.testing.expect(obj.get("syntax_crosscheck") == null);
    try std.testing.expectEqual(@as(usize, 1), version.probe_calls);
    try runner.verify();
    try store.verify();
}

test "a mismatch lowers confidence and explains a parser rejection the toolchain accepts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var version: fakes.FakeToolchainVersion = .{ .version = other_release };
    var runner = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer runner.deinit();
    var store = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer store.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    try store.expectReadError(buildZonRead(), error.FileNotFound);
    try store.expectResolve(crosscheckResolve("src/legacy.zig"), "/repo/src/legacy.zig");
    try runner.expectRun(astCheckRun("/repo/src/legacy.zig"), .{});

    var obj = try parserResult(allocator);
    try awareness.stamp(allocator, &obj, testDeps(&version, &runner, &store, &scanner), .{ .file = .{ .path = "src/legacy.zig", .parser_ok = false } });

    try std.testing.expect(obj.get("toolchain_mismatch").?.bool);
    try std.testing.expect(!obj.get("toolchain").?.object.get("match").?.bool);
    try std.testing.expectEqualStrings("medium", obj.get("confidence").?.string);
    try std.testing.expectEqualStrings("medium", obj.get("evidence_basis").?.object.get("confidence").?.string);
    const limitations = stringItems(obj, "limitations");
    try std.testing.expectEqual(@as(usize, 3), limitations.len);
    try std.testing.expect(anyItemContains(limitations, "Toolchain mismatch"));
    try std.testing.expect(anyItemContains(limitations, "reported syntax errors in src/legacy.zig, but the project toolchain"));
    try std.testing.expectEqual(@as(usize, 3), obj.get("evidence_basis").?.object.get("limitations").?.array.items.len);

    const crosscheck = obj.get("syntax_crosscheck").?.object;
    try std.testing.expect(crosscheck.get("ran").?.bool);
    try std.testing.expectEqualStrings("file", crosscheck.get("scope").?.string);
    try std.testing.expectEqualStrings("zig ast-check", crosscheck.get("tool").?.string);
    try std.testing.expect(crosscheck.get("ok").?.bool);
    try std.testing.expectEqualStrings("syntax_errors", crosscheck.get("parser_status").?.string);
    try std.testing.expectEqualStrings("parser_rejects_toolchain_accepts", crosscheck.get("agreement").?.string);
    try std.testing.expectEqual(@as(i64, 0), crosscheck.get("exit_code").?.integer);
    try std.testing.expectEqualStrings(other_release, crosscheck.get("project_zig_version").?.string);
    try runner.verify();
    try store.verify();
}

test "a mismatch reports a toolchain rejection the parser accepted with its stderr" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var version: fakes.FakeToolchainVersion = .{ .version = other_release };
    var runner = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer runner.deinit();
    var store = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer store.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    try store.expectReadError(buildZonRead(), error.FileNotFound);
    try store.expectResolve(crosscheckResolve("src/a.zig"), "/repo/src/a.zig");
    try runner.expectRun(astCheckRun("/repo/src/a.zig"), .{ .exit_code = 1, .term = .{ .exited = 1 }, .stderr = "src/a.zig:2:28: error: binary operator '*' has whitespace on one side\n" });

    var obj = try parserResult(allocator);
    try awareness.stamp(allocator, &obj, testDeps(&version, &runner, &store, &scanner), .{ .file = .{ .path = "src/a.zig", .parser_ok = true } });

    const crosscheck = obj.get("syntax_crosscheck").?.object;
    try std.testing.expect(!crosscheck.get("ok").?.bool);
    try std.testing.expectEqualStrings("parser_accepts_toolchain_rejects", crosscheck.get("agreement").?.string);
    try std.testing.expect(std.mem.startsWith(u8, crosscheck.get("stderr_excerpt").?.string, "src/a.zig:2:28: error"));
    try std.testing.expectEqual(@as(i64, 1), crosscheck.get("exit_code").?.integer);
    try std.testing.expect(anyItemContains(stringItems(obj, "limitations"), "trust the toolchain diagnostics"));
    try runner.verify();
    try store.verify();
}

test "cache-only callers never probe and skip the cross-check" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var version: fakes.FakeToolchainVersion = .{ .version = other_release };
    var runner = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer runner.deinit();
    var store = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer store.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    try store.expectReadError(buildZonRead(), error.FileNotFound);
    var deps = testDeps(&version, &runner, &store, &scanner);
    deps.allow_spawn = false;

    var obj = try parserResult(allocator);
    try awareness.stamp(allocator, &obj, deps, .{ .file = .{ .path = "src/a.zig", .parser_ok = true } });

    try std.testing.expectEqual(@as(usize, 0), version.probe_calls);
    try std.testing.expectEqual(@as(usize, 1), version.cached_only_calls);
    try std.testing.expectEqualStrings("cached", obj.get("toolchain").?.object.get("version_lookup").?.string);
    try std.testing.expect(obj.get("toolchain_mismatch").?.bool);
    const crosscheck = obj.get("syntax_crosscheck").?.object;
    try std.testing.expect(!crosscheck.get("ran").?.bool);
    try std.testing.expect(crosscheck.get("ok").? == .null);
    try std.testing.expect(std.mem.indexOf(u8, crosscheck.get("reason").?.string, "never spawns") != null);
    try runner.verify();
    try store.verify();
}

test "a declared minimum alone can flag a mismatch when zig is unavailable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var version: fakes.FakeToolchainVersion = .{ .unavailable_reason = "FileNotFound" };
    var runner = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer runner.deinit();
    var store = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer store.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    try store.expectRead(buildZonRead(), ".{\n    .minimum_zig_version = \"" ++ other_release ++ "\",\n}\n");

    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_semantic_query" });
    try awareness.stamp(allocator, &obj, testDeps(&version, &runner, &store, &scanner), .workspace);

    const toolchain = obj.get("toolchain").?.object;
    try std.testing.expectEqualStrings("build_zon_minimum", toolchain.get("project_version_source").?.string);
    try std.testing.expectEqualStrings("unavailable", toolchain.get("version_lookup").?.string);
    try std.testing.expectEqualStrings("FileNotFound", toolchain.get("unavailable_reason").?.string);
    try std.testing.expect(obj.get("toolchain_mismatch").?.bool);
    try std.testing.expect(obj.get("confidence") == null);
    try std.testing.expect(anyItemContains(stringItems(obj, "limitations"), "from build.zig.zon minimum_zig_version"));
    const crosscheck = obj.get("syntax_crosscheck").?.object;
    try std.testing.expect(!crosscheck.get("ran").?.bool);
    try std.testing.expectEqualStrings("workspace_sample", crosscheck.get("scope").?.string);
    try runner.verify();
    try store.verify();
}

test "workspace cross-checks put parser rejections first and stop after a timeout" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var version: fakes.FakeToolchainVersion = .{ .version = other_release };
    var runner = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer runner.deinit();
    var store = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer store.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    try store.expectReadError(buildZonRead(), error.FileNotFound);
    try scanner.expectScan(.{ .max_files = awareness.workspace_crosscheck_scan_limit, .provenance = "static_analysis.syntax_crosscheck" }, &.{ "src/good.zig", "zig-out/gen.zig", "src/broken.zig", "src/unreadable.zig", "src/slow.zig" });
    const source_read: ports.WorkspaceReadRequest = .{ .path = "", .max_bytes = 512 * 1024, .provenance = "static_analysis.syntax_crosscheck" };
    var read = source_read;
    read.path = "src/good.zig";
    try store.expectRead(read, "pub fn ok() void {}\n");
    read.path = "src/broken.zig";
    try store.expectRead(read, "pub fn broken( void {}\n");
    read.path = "src/unreadable.zig";
    try store.expectReadError(read, error.AccessDenied);
    read.path = "src/slow.zig";
    try store.expectRead(read, "const x = 1;\n");
    try store.expectResolve(crosscheckResolve("src/broken.zig"), "/repo/src/broken.zig");
    try store.expectResolve(crosscheckResolve("src/good.zig"), "/repo/src/good.zig");
    try store.expectResolve(crosscheckResolve("src/slow.zig"), "/repo/src/slow.zig");
    try runner.expectRun(astCheckRun("/repo/src/broken.zig"), .{ .exit_code = 1, .term = .{ .exited = 1 }, .stderr = "broken.zig:1:22: error: expected ')'\n" });
    try runner.expectRun(astCheckRun("/repo/src/good.zig"), .{});
    try runner.expectRunError(astCheckRun("/repo/src/slow.zig"), error.Timeout);

    var obj = try parserResult(allocator);
    try awareness.stamp(allocator, &obj, testDeps(&version, &runner, &store, &scanner), .workspace);

    const crosscheck = obj.get("syntax_crosscheck").?.object;
    try std.testing.expect(crosscheck.get("ran").?.bool);
    try std.testing.expectEqualStrings("workspace_sample", crosscheck.get("scope").?.string);
    try std.testing.expect(!crosscheck.get("ok").?.bool);
    try std.testing.expectEqual(@as(i64, 3), crosscheck.get("candidate_file_count").?.integer);
    try std.testing.expectEqual(@as(i64, 3), crosscheck.get("checked_file_count").?.integer);
    try std.testing.expect(crosscheck.get("complete").?.bool);
    try std.testing.expectEqual(@as(i64, 0), crosscheck.get("disagreement_count").?.integer);
    try std.testing.expectEqualStrings("stopped after a `zig ast-check` timeout", crosscheck.get("stopped_reason").?.string);
    try std.testing.expect(std.mem.startsWith(u8, crosscheck.get("stderr_excerpt").?.string, "broken.zig:1:22"));
    const files = crosscheck.get("files").?.array.items;
    try std.testing.expectEqualStrings("src/broken.zig", files[0].object.get("file").?.string);
    try std.testing.expectEqualStrings("both_reject", files[0].object.get("agreement").?.string);
    try std.testing.expectEqualStrings("both_accept", files[1].object.get("agreement").?.string);
    try std.testing.expectEqualStrings("unavailable", files[2].object.get("agreement").?.string);
    try std.testing.expect(files[2].object.get("timed_out").?.bool);
    try std.testing.expect(files[2].object.get("ok").? == .null);
    try runner.verify();
    try store.verify();
    try scanner.verify();
}

test "probe errors, missing runners, and resolve failures degrade to explicit reasons" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var runner = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer runner.deinit();
    var store = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer store.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();

    var failing: fakes.FakeToolchainVersion = .{ .fail_with = error.Unavailable };
    const failed = try awareness.detect(allocator, testDeps(&failing, &runner, &store, &scanner));
    try std.testing.expectEqualStrings("unavailable", failed.lookup_status);
    try std.testing.expectEqualStrings("Unavailable", failed.unavailable_reason.?);
    try std.testing.expect(failed.assessment.match == null);

    const no_probe = try awareness.detect(allocator, .{});
    try std.testing.expectEqualStrings("no_probe", no_probe.lookup_status);

    var version: fakes.FakeToolchainVersion = .{ .version = other_release };
    var no_runner = testDeps(&version, &runner, &store, &scanner);
    no_runner.command_runner = null;
    var obj = std.json.ObjectMap.empty;
    try awareness.stampDetected(allocator, &obj, no_runner, try awareness.detect(allocator, .{ .toolchain_version = version.port() }), .{ .file = .{ .path = "src/a.zig", .parser_ok = true } });
    try std.testing.expectEqualStrings("command runner unavailable", obj.get("syntax_crosscheck").?.object.get("reason").?.string);

    var skipped = std.json.ObjectMap.empty;
    try awareness.stampDetected(allocator, &skipped, no_runner, try awareness.detect(allocator, .{ .toolchain_version = version.port() }), .{ .skip = "snippets are not workspace files" });
    try std.testing.expectEqualStrings("none", skipped.get("syntax_crosscheck").?.object.get("scope").?.string);
    try std.testing.expectEqualStrings("snippets are not workspace files", skipped.get("syntax_crosscheck").?.object.get("reason").?.string);

    try store.expectResolveError(crosscheckResolve("../escape.zig"), error.PathOutsideWorkspace);
    var resolve_failed = std.json.ObjectMap.empty;
    try awareness.stampDetected(allocator, &resolve_failed, testDeps(&version, &runner, &store, &scanner), try awareness.detect(allocator, .{ .toolchain_version = version.port() }), .{ .file = .{ .path = "../escape.zig", .parser_ok = true } });
    const crosscheck = resolve_failed.get("syntax_crosscheck").?.object;
    try std.testing.expect(crosscheck.get("ok").? == .null);
    try std.testing.expectEqualStrings("PathOutsideWorkspace", crosscheck.get("unavailable_reason").?.string);
    try std.testing.expectEqualStrings("unavailable", crosscheck.get("agreement").?.string);
    try runner.verify();
    try store.verify();
}
