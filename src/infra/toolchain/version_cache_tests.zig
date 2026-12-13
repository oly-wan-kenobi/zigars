//! Tests for the cached project toolchain version probe: cache hits, cache-only
//! lookups, invalidation when the zig path or PATH changes, failure caching,
//! and executable identity resolution.
const std = @import("std");
const version_cache = @import("version_cache.zig");
const fakes = @import("../../testing/fakes/root.zig");

/// Expected `zig version` request shape for a probe with default settings.
fn versionRequest(comptime zig_path: []const u8) @import("../../app/ports.zig").CommandRequest {
    return .{
        .argv = &.{ zig_path, "version" },
        .cwd = "/repo",
        .timeout_ms = version_cache.probe_timeout_ms,
        .max_stdout_bytes = 4 * 1024,
        .max_stderr_bytes = 4 * 1024,
        .provenance = "toolchain.zig_version",
    };
}

test "version probe runs zig version once and then answers from the cache" {
    const allocator = std.testing.allocator;
    var runner = fakes.FakeCommandRunner.init(allocator);
    defer runner.deinit();
    try runner.expectRun(versionRequest("zig"), .{ .stdout = "0.16.0\n" });
    var state: version_cache.State = .{};
    defer state.deinit(allocator);
    var probe = version_cache.Probe.init(allocator, &state, runner.port(), std.testing.io, "/repo", "zig", "/nonexistent-zigars-bin");

    const first = try probe.port().zigVersion(allocator, .{});
    defer first.deinit(allocator);
    try std.testing.expectEqual(.fresh, first.status);
    try std.testing.expectEqualStrings("0.16.0", first.version.?);

    const second = try probe.port().zigVersion(allocator, .{});
    defer second.deinit(allocator);
    try std.testing.expectEqual(.cached, second.status);
    try std.testing.expectEqualStrings("0.16.0", second.version.?);

    const cache_only = try probe.port().zigVersion(allocator, .{ .mode = .cached_only });
    defer cache_only.deinit(allocator);
    try std.testing.expectEqual(.cached, cache_only.status);
    try std.testing.expectEqual(@as(usize, 1), state.probes);
    try std.testing.expectEqual(@as(usize, 2), state.hits);
    try runner.verify();
}

test "cache-only lookups never spawn and report not_probed on a miss" {
    const allocator = std.testing.allocator;
    var runner = fakes.FakeCommandRunner.init(allocator);
    defer runner.deinit();
    var state: version_cache.State = .{};
    defer state.deinit(allocator);
    var probe = version_cache.Probe.init(allocator, &state, runner.port(), std.testing.io, "/repo", "zig", null);

    const result = try probe.port().zigVersion(allocator, .{ .mode = .cached_only });
    defer result.deinit(allocator);
    try std.testing.expectEqual(.not_probed, result.status);
    try std.testing.expect(result.version == null);
    try runner.verify();
}

test "changing the zig path or PATH invalidates the cached version" {
    const allocator = std.testing.allocator;
    var runner = fakes.FakeCommandRunner.init(allocator);
    defer runner.deinit();
    try runner.expectRun(versionRequest("zig"), .{ .stdout = "0.16.0\n" });
    try runner.expectRun(versionRequest("zig"), .{ .stdout = "0.17.1\n" });
    try runner.expectRun(versionRequest("/opt/zig/zig"), .{ .stdout = "0.17.0\n" });
    var state: version_cache.State = .{};
    defer state.deinit(allocator);

    var first_path = version_cache.Probe.init(allocator, &state, runner.port(), std.testing.io, "/repo", "zig", "/a");
    const first = try first_path.port().zigVersion(allocator, .{});
    defer first.deinit(allocator);
    try std.testing.expectEqualStrings("0.16.0", first.version.?);

    var other_path = version_cache.Probe.init(allocator, &state, runner.port(), std.testing.io, "/repo", "zig", "/b");
    const miss = try other_path.port().zigVersion(allocator, .{ .mode = .cached_only });
    defer miss.deinit(allocator);
    try std.testing.expectEqual(.not_probed, miss.status);
    const second = try other_path.port().zigVersion(allocator, .{});
    defer second.deinit(allocator);
    try std.testing.expectEqual(.fresh, second.status);
    try std.testing.expectEqualStrings("0.17.1", second.version.?);

    var other_zig = version_cache.Probe.init(allocator, &state, runner.port(), std.testing.io, "/repo", "/opt/zig/zig", "/b");
    const third = try other_zig.port().zigVersion(allocator, .{});
    defer third.deinit(allocator);
    try std.testing.expectEqualStrings("0.17.0", third.version.?);
    try std.testing.expectEqual(@as(usize, 3), state.probes);
    try runner.verify();
}

test "failed probes are cached as unavailable but timeouts are retried" {
    const allocator = std.testing.allocator;
    var runner = fakes.FakeCommandRunner.init(allocator);
    defer runner.deinit();
    try runner.expectRunError(versionRequest("zig"), error.Timeout);
    try runner.expectRunError(versionRequest("zig"), error.FileNotFound);
    var state: version_cache.State = .{};
    defer state.deinit(allocator);
    var probe = version_cache.Probe.init(allocator, &state, runner.port(), std.testing.io, "/repo", "zig", null);

    const timed_out = try probe.port().zigVersion(allocator, .{});
    defer timed_out.deinit(allocator);
    try std.testing.expectEqual(.unavailable, timed_out.status);
    try std.testing.expectEqualStrings("Timeout", timed_out.unavailable_reason.?);

    const missing = try probe.port().zigVersion(allocator, .{});
    defer missing.deinit(allocator);
    try std.testing.expectEqualStrings("FileNotFound", missing.unavailable_reason.?);

    const cached_missing = try probe.port().zigVersion(allocator, .{});
    defer cached_missing.deinit(allocator);
    try std.testing.expectEqual(.unavailable, cached_missing.status);
    try std.testing.expectEqualStrings("FileNotFound", cached_missing.unavailable_reason.?);
    try runner.verify();
}

test "non-zero exits and empty output are reported with a short reason" {
    const allocator = std.testing.allocator;
    var runner = fakes.FakeCommandRunner.init(allocator);
    defer runner.deinit();
    try runner.expectRun(versionRequest("zig"), .{ .exit_code = 1, .term = .{ .exited = 1 }, .stderr = "error: broken install\nmore\n" });
    try runner.expectRun(versionRequest("zig2"), .{ .stdout = "  \n" });
    try runner.expectRun(versionRequest("zig3"), .{ .timed_out = true });
    var state: version_cache.State = .{};
    defer state.deinit(allocator);

    var broken = version_cache.Probe.init(allocator, &state, runner.port(), std.testing.io, "/repo", "zig", null);
    const failed = try broken.port().zigVersion(allocator, .{});
    defer failed.deinit(allocator);
    try std.testing.expectEqualStrings("error: broken install", failed.unavailable_reason.?);

    var empty = version_cache.Probe.init(allocator, &state, runner.port(), std.testing.io, "/repo", "zig2", null);
    const blank = try empty.port().zigVersion(allocator, .{});
    defer blank.deinit(allocator);
    try std.testing.expectEqualStrings("empty `zig version` output", blank.unavailable_reason.?);

    var slow = version_cache.Probe.init(allocator, &state, runner.port(), std.testing.io, "/repo", "zig3", null);
    const timed_out = try slow.port().zigVersion(allocator, .{});
    defer timed_out.deinit(allocator);
    try std.testing.expectEqualStrings("Timeout", timed_out.unavailable_reason.?);
    try runner.verify();
}

test "seed stores a startup version under the same key as later lookups" {
    const allocator = std.testing.allocator;
    var runner = fakes.FakeCommandRunner.init(allocator);
    defer runner.deinit();
    var state: version_cache.State = .{};
    defer state.deinit(allocator);
    try version_cache.seed(allocator, &state, std.testing.io, "/repo", "zig", "/a", "0.17.1\n");
    try version_cache.seed(allocator, &state, std.testing.io, "/repo", "zig", "/a", "  ");

    var probe = version_cache.Probe.init(allocator, &state, runner.port(), std.testing.io, "/repo", "zig", "/a");
    const result = try probe.port().zigVersion(allocator, .{ .mode = .cached_only });
    defer result.deinit(allocator);
    try std.testing.expectEqual(.cached, result.status);
    try std.testing.expectEqualStrings("0.17.1", result.version.?);
    try runner.verify();
}

test "identity resolution follows PATH and changes the cache key" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "one");
    try tmp.dir.createDirPath(io, "two");
    try tmp.dir.writeFile(io, .{ .sub_path = "one/zig", .data = "#!/bin/sh\necho 0.16.0\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "two/zig", .data = "#!/bin/sh\necho 0.17.1 longer\n" });
    const one = try tmp.dir.realPathFileAlloc(io, "one", allocator);
    defer allocator.free(one);
    const two = try tmp.dir.realPathFileAlloc(io, "two", allocator);
    defer allocator.free(two);
    const path_one = try std.fmt.allocPrint(allocator, "/nonexistent-zigars{c}{s}", .{ std.fs.path.delimiter, one });
    defer allocator.free(path_one);

    const first = version_cache.resolveIdentity(io, "", "zig", path_one);
    try std.testing.expect(first.resolved);
    const second = version_cache.resolveIdentity(io, "", "zig", two);
    try std.testing.expect(second.resolved);
    try std.testing.expect(first.fingerprint != second.fingerprint);
    try std.testing.expect(version_cache.cacheKey("zig", path_one, first) != version_cache.cacheKey("zig", path_one, .{}));

    const zig_file = try std.fmt.allocPrint(allocator, "{s}{c}zig", .{ one, std.fs.path.sep });
    defer allocator.free(zig_file);
    const direct = version_cache.resolveIdentity(io, "", zig_file, null);
    try std.testing.expect(direct.resolved);
    try std.testing.expectEqual(first.fingerprint, direct.fingerprint);

    try std.testing.expect(!version_cache.resolveIdentity(io, "", "zig", null).resolved);
    try std.testing.expect(!version_cache.resolveIdentity(io, "", "", "/a").resolved);
    try std.testing.expect(!version_cache.resolveIdentity(io, "", "zig", one[0..1]).resolved);
    try std.testing.expect(!version_cache.resolveIdentity(io, "", one, null).resolved);
}

test "relative zig paths resolve against the command working directory" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "workspace/zigars-rel-bin");
    try tmp.dir.createDirPath(io, "elsewhere/zigars-rel-bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "workspace/zigars-rel-bin/zig", .data = "#!/bin/sh\necho 0.17.1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "elsewhere/zigars-rel-bin/zig", .data = "#!/bin/sh\necho 0.16.0 other\n" });
    const workspace = try tmp.dir.realPathFileAlloc(io, "workspace", allocator);
    defer allocator.free(workspace);
    const elsewhere = try tmp.dir.realPathFileAlloc(io, "elsewhere", allocator);
    defer allocator.free(elsewhere);
    const absolute = try std.fs.path.join(allocator, &.{ workspace, "zigars-rel-bin", "zig" });
    defer allocator.free(absolute);

    // A relative zig path names the file under the command's working
    // directory. The server's own working directory has no such file, so
    // resolving against it (cwd "") finds nothing.
    const relative = "zigars-rel-bin" ++ std.fs.path.sep_str ++ "zig";
    try std.testing.expect(!version_cache.resolveIdentity(io, "", relative, null).resolved);
    const in_workspace = version_cache.resolveIdentity(io, workspace, relative, null);
    try std.testing.expect(in_workspace.resolved);
    try std.testing.expectEqual(version_cache.resolveIdentity(io, "", absolute, null).fingerprint, in_workspace.fingerprint);
    // Another working directory is another executable, so another key.
    const in_elsewhere = version_cache.resolveIdentity(io, elsewhere, relative, null);
    try std.testing.expect(in_elsewhere.resolved);
    try std.testing.expect(in_elsewhere.fingerprint != in_workspace.fingerprint);
    // An absolute path is the same file whatever the working directory is.
    try std.testing.expectEqual(in_workspace.fingerprint, version_cache.resolveIdentity(io, elsewhere, absolute, null).fingerprint);
    // A relative PATH entry is searched from the working directory too.
    const from_path = version_cache.resolveIdentity(io, workspace, "zig", "zigars-rel-bin");
    try std.testing.expect(from_path.resolved);
    try std.testing.expectEqual(in_workspace.fingerprint, from_path.fingerprint);

    // Replacing the workspace-relative executable invalidates the cache key.
    const before = version_cache.cacheKey(relative, null, in_workspace);
    try tmp.dir.writeFile(io, .{ .sub_path = "workspace/zigars-rel-bin/zig", .data = "#!/bin/sh\necho 0.17.2 replaced\n" });
    const after = version_cache.cacheKey(relative, null, version_cache.resolveIdentity(io, workspace, relative, null));
    try std.testing.expect(before != after);
}

test "cache store keeps the previous entry when allocation fails" {
    var state: version_cache.State = .{};
    defer state.deinit(std.testing.allocator);
    try state.store(std.testing.allocator, 7, "0.17.1", null);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, state.store(failing.allocator(), 8, "0.16.0", "reason"));
    const kept = (try state.lookup(std.testing.allocator, 7)).?;
    defer kept.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("0.17.1", kept.version.?);
    try std.testing.expect((try state.lookup(std.testing.allocator, 8)) == null);
}

test "every answer reports the parser release compiled into zigars" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqualStrings(@import("builtin").zig_version_string, version_cache.parser_zig_version);
    var runner = fakes.FakeCommandRunner.init(allocator);
    defer runner.deinit();
    try runner.expectRunError(versionRequest("zig"), error.AccessDenied);
    var state: version_cache.State = .{};
    defer state.deinit(allocator);
    var probe = version_cache.Probe.init(allocator, &state, runner.port(), std.testing.io, "/repo", "zig", null);

    const not_probed = try probe.port().zigVersion(allocator, .{ .mode = .cached_only });
    defer not_probed.deinit(allocator);
    try std.testing.expectEqualStrings(version_cache.parser_zig_version, not_probed.parser_version);
    const failed = try probe.port().zigVersion(allocator, .{});
    defer failed.deinit(allocator);
    try std.testing.expectEqualStrings(version_cache.parser_zig_version, failed.parser_version);
    const cached = try probe.port().zigVersion(allocator, .{});
    defer cached.deinit(allocator);
    try std.testing.expectEqualStrings(version_cache.parser_zig_version, cached.parser_version);
    try runner.verify();
}
