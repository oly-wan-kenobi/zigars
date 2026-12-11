//! Tests for the cached `zig env` snapshot: lookups never start a process,
//! the snapshot is invalidated when the configured Zig changes, failures and
//! timeouts are not retried without bound, and the command-runner decorator
//! re-takes a stale snapshot.
const std = @import("std");

const ports = @import("../../app/ports.zig");
const env_mod = @import("env.zig");
const fakes = @import("../../testing/fakes/root.zig");

const Cache = env_mod.Cache;
const Env = env_mod.Env;
const SnapshotKeeper = env_mod.SnapshotKeeper;
const fieldValue = env_mod.fieldValue;

fn testEnv(cache: *Cache, cwd: []const u8, zig_path: []const u8) Env {
    return Env.initCached(std.testing.io, cwd, zig_path, 5_000, null, .{ .state = cache, .allocator = std.testing.allocator });
}

/// Temp workspace with a fake `zig` that appends a line to `runs.log` on every
/// run and prints `zig env`-shaped output.
const FakeZig = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    zig_path: []u8,

    const script =
        \\#!/bin/sh
        \\echo run >> "$(dirname "$0")/runs.log"
        \\printf '.{\n    .lib_dir = "/fake/lib",\n    .std_dir = "/fake/lib/std",\n    .version = "0.17.1",\n}\n'
        \\
    ;

    fn init(allocator: std.mem.Allocator) !FakeZig {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "zig", .data = script, .flags = .{ .permissions = .executable_file } });
        const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
        errdefer allocator.free(root);
        return .{ .tmp = tmp, .root = root, .zig_path = try std.fs.path.join(allocator, &.{ root, "zig" }) };
    }

    fn deinit(self: *FakeZig, allocator: std.mem.Allocator) void {
        allocator.free(self.zig_path);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// Replaces the executable with one of another size, as a toolchain swap would.
    fn replace(self: *FakeZig) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "zig", .data = script ++ "# replaced\n", .flags = .{ .permissions = .executable_file } });
    }

    /// Number of times the fake zig ran.
    fn runs(self: *FakeZig, allocator: std.mem.Allocator) !usize {
        const log = self.tmp.dir.readFileAlloc(std.testing.io, "runs.log", allocator, .limited(64 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return 0,
            else => |e| return e,
        };
        defer allocator.free(log);
        return std.mem.count(u8, log, "run\n");
    }
};

test "fieldValue reads quoted zig env fields" {
    const output =
        \\.{
        \\    .zig_exe = "/opt/zig/zig",
        \\    .lib_dir = "/opt/zig/lib",
        \\    .std_dir = "/opt/zig/lib/std",
        \\    .version = "0.17.1",
        \\}
    ;
    try std.testing.expectEqualStrings("/opt/zig/lib/std", fieldValue(output, "std_dir").?);
    try std.testing.expectEqualStrings("/opt/zig/lib", fieldValue(output, "lib_dir").?);
    try std.testing.expectEqualStrings("0.17.1", fieldValue(output, "version").?);
    try std.testing.expectEqualStrings("/x", fieldValue(".std_dir = \"/x\"", "std_dir").?);
    try std.testing.expect(fieldValue(output, "global_cache_dir") == null);
    // A field name inside another field or inside a value is not a match.
    try std.testing.expect(fieldValue(".other_std_dir = \"x\"", "std_dir") == null);
    try std.testing.expect(fieldValue(".a = \".version = \"", "version") == null);
}

test "fieldValue skips escaped quotes and the cache decodes ZON escapes" {
    const allocator = std.testing.allocator;
    // `zig env` on Windows prints paths with doubled backslashes.
    const output =
        \\.{
        \\    .lib_dir = "C:\\zig\\lib",
        \\    .std_dir = "C:\\zig\\lib\\std",
        \\    .note = "say \"hi\" \x41\u{e9}",
        \\    .bad = "\q",
        \\    .open = "never closed
        \\}
    ;
    try std.testing.expectEqualStrings("C:\\\\zig\\\\lib", fieldValue(output, "lib_dir").?);
    // An escaped quote does not end the value.
    try std.testing.expectEqualStrings("say \\\"hi\\\" \\x41\\u{e9}", fieldValue(output, "note").?);
    try std.testing.expect(fieldValue(output, "open") == null);

    const lib_dir = (try env_mod.fieldValueAlloc(allocator, output, "lib_dir")).?;
    defer allocator.free(lib_dir);
    try std.testing.expectEqualStrings("C:\\zig\\lib", lib_dir);
    const note = (try env_mod.fieldValueAlloc(allocator, output, "note")).?;
    defer allocator.free(note);
    try std.testing.expectEqualStrings("say \"hi\" A\u{e9}", note);
    try std.testing.expect((try env_mod.fieldValueAlloc(allocator, output, "missing")) == null);
    try std.testing.expectError(error.InvalidLiteral, env_mod.fieldValueAlloc(allocator, output, "bad"));

    // The port answers decoded values; a value it cannot read is Unavailable.
    var cache: Cache = .{};
    defer cache.deinit(allocator);
    try cache.store(allocator, 7, output);
    const std_dir = try cache.value(allocator, 7, "std_dir");
    defer allocator.free(std_dir);
    try std.testing.expectEqualStrings("C:\\zig\\lib\\std", std_dir);
    try std.testing.expectError(error.Unavailable, cache.value(allocator, 7, "bad"));
    try std.testing.expectError(error.NotFound, cache.value(allocator, 7, "global_cache_dir"));
}

test "get answers from the snapshot and never runs zig env" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var fake = try FakeZig.init(allocator);
    defer fake.deinit(allocator);
    var cache: Cache = .{};
    defer cache.deinit(allocator);
    var env = testEnv(&cache, fake.root, fake.zig_path);
    const port = env.port();

    // No snapshot yet: unavailable, and nothing ran.
    try std.testing.expectError(error.Unavailable, port.get(allocator, .{ .key = "std_dir" }));
    try std.testing.expectEqual(@as(usize, 0), try fake.runs(allocator));

    // One refresh serves any number of lookups.
    env.refresh(allocator);
    for (0..3) |_| {
        const std_dir = try port.get(allocator, .{ .key = "std_dir" });
        defer std_dir.deinit(allocator);
        try std.testing.expectEqualStrings("/fake/lib/std", std_dir.value);
        const version = try port.get(allocator, .{ .key = "version" });
        defer version.deinit(allocator);
        try std.testing.expectEqualStrings("0.17.1", version.value);
    }
    try std.testing.expectError(error.NotFound, port.get(allocator, .{ .key = "global_cache_dir" }));
    env.ensureFresh(allocator);
    try std.testing.expectEqual(@as(usize, 1), try fake.runs(allocator));
    try std.testing.expectEqual(@as(usize, 1), cache.refreshes);
    try std.testing.expectEqual(@as(usize, 6), cache.hits);

    // A replaced executable invalidates the snapshot: lookups stop answering,
    // still without running anything, until the next refresh.
    try fake.replace();
    try std.testing.expectError(error.Unavailable, port.get(allocator, .{ .key = "std_dir" }));
    try std.testing.expectEqual(@as(usize, 1), try fake.runs(allocator));
    env.ensureFresh(allocator);
    const refreshed = try port.get(allocator, .{ .key = "lib_dir" });
    defer refreshed.deinit(allocator);
    try std.testing.expectEqualStrings("/fake/lib", refreshed.value);
    try std.testing.expectEqual(@as(usize, 2), try fake.runs(allocator));
}

test "a relative zig path is keyed by the file under the command working directory" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var fake = try FakeZig.init(allocator);
    defer fake.deinit(allocator);
    var cache: Cache = .{};
    defer cache.deinit(allocator);
    // `./zig` exists only under the workspace root, not under the test's cwd.
    var env = testEnv(&cache, fake.root, "./zig");
    env.refresh(allocator);
    const std_dir = try env.port().get(allocator, .{ .key = "std_dir" });
    defer std_dir.deinit(allocator);
    try std.testing.expectEqualStrings("/fake/lib/std", std_dir.value);
    // Replacing that file is noticed, so the old snapshot is not served.
    try fake.replace();
    try std.testing.expectError(error.Unavailable, env.port().get(allocator, .{ .key = "std_dir" }));
}

test "a failed zig env run is recorded and not retried for the same toolchain" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var cache: Cache = .{};
    defer cache.deinit(allocator);
    var env = testEnv(&cache, ".", "/bin/false");
    env.ensureFresh(allocator);
    env.ensureFresh(allocator);
    try std.testing.expectEqual(@as(usize, 1), cache.refreshes);
    try std.testing.expectError(error.Unavailable, env.port().get(allocator, .{ .key = "std_dir" }));

    // Without a cache every lookup is unavailable and refresh does nothing.
    var bare = Env.init(std.testing.io, ".", "/bin/false", 5_000, null);
    bare.refresh(allocator);
    try std.testing.expectError(error.Unavailable, bare.port().get(allocator, .{ .key = "std_dir" }));
}

test "timed out zig env runs are retried a bounded number of times" {
    const allocator = std.testing.allocator;
    var cache: Cache = .{};
    defer cache.deinit(allocator);
    try std.testing.expect(!cache.settled(1));
    cache.noteTimeout(allocator, 1);
    try std.testing.expect(!cache.settled(1));
    cache.noteTimeout(allocator, 1);
    try std.testing.expect(cache.settled(1));
    // Another toolchain starts over, and a finished run replaces the timeouts.
    try std.testing.expect(!cache.settled(2));
    cache.noteTimeout(allocator, 2);
    try std.testing.expect(!cache.settled(1));
    try cache.store(allocator, 2, ".{ .version = \"0.17.1\" }");
    try std.testing.expect(cache.settled(2));
    const version = try cache.value(allocator, 2, "version");
    defer allocator.free(version);
    try std.testing.expectEqualStrings("0.17.1", version);
}

test "SnapshotKeeper re-takes a stale snapshot after a command, not before" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var fake = try FakeZig.init(allocator);
    defer fake.deinit(allocator);
    var cache: Cache = .{};
    defer cache.deinit(allocator);
    var env = testEnv(&cache, fake.root, fake.zig_path);
    var runner = fakes.FakeCommandRunner.init(allocator);
    defer runner.deinit();
    const request: ports.CommandRequest = .{ .argv = &.{ "zig", "build" }, .cwd = "/repo" };
    try runner.expectRun(request, .{ .stdout = "ok\n" });
    try runner.expectRun(request, .{ .stdout = "ok\n" });
    try runner.expectRun(request, .{ .stdout = "ok\n" });
    var keeper: SnapshotKeeper = .{ .inner = runner.port(), .env = &env };

    // The first command takes the snapshot; the second finds it current.
    const first = try keeper.port().run(allocator, request);
    defer first.deinit(allocator);
    try std.testing.expectEqualStrings("ok\n", first.stdout);
    const second = try keeper.port().run(allocator, request);
    defer second.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), try fake.runs(allocator));

    // After a toolchain swap, read-only lookups are unavailable until the
    // next command runs.
    try fake.replace();
    try std.testing.expectError(error.Unavailable, env.port().get(allocator, .{ .key = "std_dir" }));
    const third = try keeper.port().run(allocator, request);
    defer third.deinit(allocator);
    const std_dir = try env.port().get(allocator, .{ .key = "std_dir" });
    defer std_dir.deinit(allocator);
    try std.testing.expectEqualStrings("/fake/lib/std", std_dir.value);
    try std.testing.expectEqual(@as(usize, 2), try fake.runs(allocator));
    try runner.verify();
}
