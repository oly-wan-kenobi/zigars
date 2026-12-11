//! Tests for command_runner.Runner: pins output-limit truncation, call
//! counting, provenance tagging, timeout mapping, and port error translation.
const std = @import("std");
const command_runner = @import("command_runner.zig");

const Runner = command_runner.Runner;

test "process command runner maps output limits counters and provenance" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    var calls: usize = 0;
    var runner = Runner.init(.{
        .io = std.testing.io,
        .default_cwd = ".",
        // This test is about output limits, not timeouts. Under kcov the
        // spawned shell is traced too and can take over a second to start,
        // so a 1 s budget made the coverage job fail intermittently.
        .default_timeout_ms = 30_000,
        .command_calls = &calls,
    });

    const result = try runner.port().run(std.testing.allocator, .{
        .argv = &.{ "/bin/sh", "-c", "printf abcdef" },
        .max_stdout_bytes = 4,
        .provenance = "infra-test",
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), calls);
    try std.testing.expect(result.stdout_truncated);
    try std.testing.expectEqualStrings("abcd", result.stdout);
    try std.testing.expectEqualStrings("infra-test", result.provenance);
}

// NOTE: env-scrub behavior is unit-tested in command_runner.zig (scrubbedEnv)
// without spawning a child, and verified end to end by the manual cancellation /
// profiler checks. Spawning a child with a scrubbed (near-empty) environment
// under kcov corrupts ptrace child-tracking on Linux and drops coverage for
// later tests, so it is deliberately not exercised here.

test "process command runner refuses an argument with an embedded NUL before spawning" {
    var calls: usize = 0;
    var runner = Runner.init(.{
        .io = std.testing.io,
        .default_cwd = ".",
        .default_timeout_ms = 1000,
        .command_calls = &calls,
    });

    // `zig test --test-filter "abc\x00def"` would run with the filter `abc`.
    try std.testing.expectError(error.InvalidRequest, runner.port().run(std.testing.allocator, .{
        .argv = &.{ "zig", "test", "src/main.zig", "--test-filter", "abc\x00def" },
    }));
    try std.testing.expectError(error.InvalidRequest, runner.port().run(std.testing.allocator, .{
        .argv = &.{"/bin/sh\x00-c"},
    }));
    try std.testing.expectEqual(@as(usize, 0), calls);
    try std.testing.expect(!command_runner.argvHasNul(&.{ "zig", "build", "-Doptimize=Debug" }));
}

test "process command runner maps timeout to port timeout error" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    var runner = Runner.init(.{
        .io = std.testing.io,
        .default_cwd = ".",
        .default_timeout_ms = 1000,
    });

    try std.testing.expectError(error.Timeout, runner.port().run(std.testing.allocator, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 1" },
        .timeout_ms = 20,
    }));
}

test "process command runner brackets each run with the token blocking hooks" {
    const cancellation = @import("cancellation");
    const observability_mod = @import("../observability/state.zig");
    const Hooks = struct {
        begins: usize = 0,
        ends: usize = 0,
        /// Command events already recorded when the section ended; recording
        /// must happen after the token owner regains shared state.
        recorded_before_end: u64 = 0,
        observability: *observability_mod.State,

        fn begin(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.begins += 1;
        }

        fn end(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.ends += 1;
            self.recorded_before_end = self.observability.snapshot().command_event_count;
        }
    };

    var observability = observability_mod.State{};
    var hooks: Hooks = .{ .observability = &observability };
    var state = cancellation.State{ .blocking_hook = .{ .context = &hooks, .begin = Hooks.begin, .end = Hooks.end } };
    // A pre-cancelled token returns before any child is spawned, so this test
    // never forks under coverage tooling.
    state.request("test cancellation");
    var runner = Runner.init(.{
        .io = std.testing.io,
        .default_cwd = ".",
        .default_timeout_ms = 1000,
        .observability = &observability,
        .record_observability = true,
        .cancellation_token = state.token(),
    });

    try std.testing.expectError(error.Cancelled, runner.port().run(std.testing.allocator, .{
        .argv = &.{"definitely-not-spawned"},
        .provenance = "blocking-hook-test",
    }));
    try std.testing.expectEqual(@as(usize, 1), hooks.begins);
    try std.testing.expectEqual(@as(usize, 1), hooks.ends);
    try std.testing.expectEqual(@as(u64, 0), hooks.recorded_before_end);
    try std.testing.expectEqual(@as(u64, 1), observability.snapshot().command_event_count);
}
