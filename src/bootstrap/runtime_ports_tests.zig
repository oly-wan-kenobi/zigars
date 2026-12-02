//! Pins that RuntimePorts initialises all required infra adapter port slots
//! and correctly projects the app context from a minimal in-memory runtime.
const std = @import("std");
const runtime_mod = @import("runtime_state.zig");
const subject = @import("runtime_ports.zig");
const Options = subject.Options;
const RuntimePorts = subject.RuntimePorts;

test "runtime ports wire reusable infra adapters into app context" {
    var runtime = runtime_mod.App{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .config = .{
            .workspace = "/workspace",
            .zig_path = "/bin/zig",
            .zls_path = "/bin/zls",
            .zflame_path = "/bin/zflame",
            .diff_folded_path = "/bin/diff-folded",
        },
        .workspace = .{
            .allocator = std.testing.allocator,
            .io = std.testing.io,
            .root = "/workspace",
            .cache_root = "/workspace/.zigars-cache",
        },
    };

    var runtime_ports = RuntimePorts.init(&runtime, .{ .record_command_observability = true });
    const ctx = runtime_ports.context();
    try std.testing.expect(ctx.ports.command_runner != null);
    try std.testing.expect(ctx.ports.workspace != null);
    try std.testing.expect(ctx.ports.backend_probe != null);
    try std.testing.expect(ctx.ports.analysis_cache != null);
    try std.testing.expect(ctx.ports.semantic_index_cache != null);
    try std.testing.expect(ctx.ports.toolchain_env != null);
    try std.testing.expect(ctx.ports.docs_scanner != null);
    try std.testing.expect(ctx.ports.artifact_store != null);
    try std.testing.expect(ctx.ports.runtime_session != null);
    try std.testing.expect(ctx.ports.tool_catalog != null);
    try std.testing.expect(ctx.ports.clock_and_ids != null);
    try std.testing.expect(ctx.ports.zls_gateway != null);
    try std.testing.expect(ctx.ports.observability_reader != null);
    try std.testing.expectEqualStrings("/bin/zig", (try runtime_ports.coreContext()).tool_paths.zig);
}

test "runtime ports apply the tool default timeout to contexts and the command runner" {
    var runtime = runtime_mod.App{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .config = .{ .workspace = "/workspace", .timeout_ms = 30_000 },
        .workspace = .{
            .allocator = std.testing.allocator,
            .io = std.testing.io,
            .root = "/workspace",
            .cache_root = "/workspace/.zigars-cache",
        },
    };

    // Standard tools keep the server default.
    var standard = RuntimePorts.init(&runtime, .{});
    try std.testing.expectEqual(@as(i64, 30_000), standard.context().timeouts.command_ms);
    try std.testing.expectEqual(@as(i64, 30_000), standard.command_runner.default_timeout_ms);

    // Long-running tools default to their own, larger timeout in every context projection.
    var long_running = RuntimePorts.init(&runtime, .{ .tool_default_timeout_ms = 300_000 });
    try std.testing.expectEqual(@as(i64, 300_000), long_running.context().timeouts.command_ms);
    try std.testing.expectEqual(@as(i64, 300_000), (try long_running.coreContext()).timeouts.command_ms);
    try std.testing.expectEqual(@as(i64, 300_000), long_running.command_runner.default_timeout_ms);

    // A larger operator-configured server default wins over the tool default.
    runtime.config.timeout_ms = 900_000;
    var raised = RuntimePorts.init(&runtime, .{ .tool_default_timeout_ms = 300_000 });
    try std.testing.expectEqual(@as(i64, 900_000), raised.context().timeouts.command_ms);
}
