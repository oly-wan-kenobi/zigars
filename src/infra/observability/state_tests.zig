//! Tests for observability state mutation: counter accuracy, ring eviction
//! ordering, ZLS deduplication, capacity-drop accounting, truncation flags,
//! and concurrent recording. Rings are read through the production snapshot
//! reader (metrics.zig); their JSON rendering is the MCP adapter's
//! (src/adapters/mcp/tools/runtime_metrics.zig) and is tested with it.

const std = @import("std");
const observability = @import("state.zig");
const metrics = @import("metrics.zig");

test "tool latency stats aggregate calls and errors" {
    var state = observability.State{};
    state.recordToolCall("zig_build", 4, false);
    state.recordToolCall("zig_build", 10, true);
    state.recordToolCall("zig_check", 3, false);
    state.recordCommand("zig build", &.{ "zig", "build" }, 11, true, null);

    try std.testing.expectEqual(@as(u64, 3), state.total_tool_calls);
    try std.testing.expectEqual(@as(u64, 1), state.total_tool_errors);
    try std.testing.expectEqual(@as(usize, 2), state.tool_stat_count);
    const build = state.tool_stats[0];
    try std.testing.expectEqualStrings("zig_build", build.name);
    try std.testing.expectEqual(@as(u64, 2), build.calls);
    try std.testing.expectEqual(@as(u64, 1), build.errors);
    try std.testing.expectEqual(@as(u64, 14), build.total_latency_ms);
    try std.testing.expectEqual(@as(u64, 10), build.max_latency_ms);
    try std.testing.expectEqual(@as(u64, 10), build.last_latency_ms);
    try std.testing.expect(build.last_error);
    try std.testing.expectEqual(@as(usize, 2), build.latency.retained());
    try std.testing.expectEqualStrings("zig_check", state.tool_stats[1].name);

    try std.testing.expectEqual(@as(u64, 1), state.command_event_count);
    try std.testing.expectEqual(@as(u64, 11), state.total_command_duration_ms);
    try std.testing.expectEqual(@as(usize, 1), state.command_latency.retained());
}

test "backend and zls histories keep chronological bounded events" {
    var state = observability.State{};
    var i: usize = 0;
    while (i < observability.max_backend_events + 2) : (i += 1) {
        state.recordBackendProbe("zls", i % 2 == 0, "ok", "backend command completed");
    }
    state.recordZlsStatus("not started", null, 0);
    state.recordZlsStatus("connected", null, 0);
    // A repeat of the latest status is not a transition.
    state.recordZlsStatus("connected", null, 0);
    state.recordZlsStatus("FileNotFound", "FileNotFound", 1);

    var reader = metrics.Reader.init(&state);
    const snapshot = try reader.port().snapshot(std.testing.allocator);
    defer snapshot.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u64, observability.max_backend_events + 2), snapshot.backend_event_count);
    try std.testing.expectEqual(@as(usize, observability.max_backend_events), snapshot.backend_events.len);
    // The two oldest probes were evicted; the rest stay in recording order.
    try std.testing.expectEqual(@as(u64, 3), snapshot.backend_events[0].sequence);
    try std.testing.expectEqual(@as(u64, observability.max_backend_events + 2), snapshot.backend_events[snapshot.backend_events.len - 1].sequence);

    try std.testing.expectEqual(@as(u64, 3), snapshot.zls_event_count);
    try std.testing.expectEqual(@as(usize, 3), snapshot.zls_events.len);
    try std.testing.expectEqualStrings("connected", snapshot.zls_events[1].status);
    try std.testing.expectEqualStrings("FileNotFound", snapshot.zls_events[2].failure.?);
    try std.testing.expectEqual(@as(u64, 1), snapshot.zls_events[2].restart_attempts);
}

test "populated rings keep command failures and per-tool errors" {
    var state = observability.State{};
    state.recordToolCall("zig_version", 10, false);
    state.recordToolCall("zig_version", 20, true);
    state.recordBackendProbe("zig", true, "ok", "backend command completed");
    state.recordCommand("empty argv", &.{}, -1, false, "Timeout");
    state.recordZlsStatus("failed", "FileNotFound", 1);

    var reader = metrics.Reader.init(&state);
    const snapshot = try reader.port().snapshot(std.testing.allocator);
    defer snapshot.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u64, 2), snapshot.total_tool_calls);
    try std.testing.expectEqual(@as(u64, 1), snapshot.total_tool_errors);
    try std.testing.expectEqual(@as(u64, 1), snapshot.backend_event_count);
    // An empty argv records an empty argv0, and a negative duration clamps to 0.
    const command = snapshot.command_events[0];
    try std.testing.expectEqualStrings("", command.argv0);
    try std.testing.expectEqualStrings("Timeout", command.error_name.?);
    try std.testing.expectEqual(@as(i64, 0), command.duration_ms);
    try std.testing.expect(!command.ok);
    try std.testing.expectEqualStrings("failed", snapshot.zls_events[0].status);

    // An empty state snapshots empty rings.
    var empty_state = observability.State{};
    var empty_reader = metrics.Reader.init(&empty_state);
    const empty = try empty_reader.port().snapshot(std.testing.allocator);
    defer empty.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), empty.zls_events.len);
    try std.testing.expectEqual(@as(usize, 0), empty.command_events.len);
}

test "retention counters report capacity drops and truncated identifiers" {
    var state = observability.State{};
    var tool_names: [observability.max_tool_stats + 1][16]u8 = undefined;
    for (tool_names[0..], 0..) |*buffer, index| {
        const name = try std.fmt.bufPrint(buffer, "tool_{d}", .{index});
        state.recordToolCall(name, 1, false);
    }
    const long_request_id: [observability.max_request_id_value_len + 8]u8 = @splat('r');
    state.recordToolCallWithCorrelation("tool_0", 2, false, .{
        .mcp_request_id_type = "string",
        .mcp_request_id_value = long_request_id[0..],
        .trace_id = "0123456789abcdef0123456789abcdef",
        .span_id = "0123456789abcdef",
        .tool_call_id = "tool-call-id-longer-than-twenty-two",
    });

    const long_method: [80]u8 = @splat('m');
    state.recordMcpRequest(long_method[0..], 1, false);
    var method_names: [observability.max_method_stats][20]u8 = undefined;
    for (method_names[0..], 0..) |*buffer, index| {
        const name = try std.fmt.bufPrint(buffer, "method/{d}", .{index});
        state.recordMcpRequest(name, 1, false);
    }
    state.recordCancellation("unknown", "string", long_request_id[0..], long_method[0..]);

    // One tool name past capacity is counted as dropped, not stored.
    try std.testing.expectEqual(@as(usize, observability.max_tool_stats), state.tool_stat_count);
    try std.testing.expectEqual(@as(u64, 1), state.dropped_tool_stat_observations);
    try std.testing.expectEqual(@as(u64, observability.max_tool_stats + 2), state.total_tool_calls);
    // Over-long identifiers are truncated and counted.
    try std.testing.expectEqual(@as(u64, 1), state.truncated_tool_call_request_ids);
    try std.testing.expectEqual(@as(u64, 1), state.truncated_tool_call_ids);
    const correlation = state.tool_call_correlations[0];
    try std.testing.expect(correlation.mcp_request_id_truncated);
    try std.testing.expect(correlation.tool_call_id_truncated);
    try std.testing.expectEqual(@as(usize, observability.max_request_id_value_len), correlation.requestIdValue().?.len);

    try std.testing.expectEqual(@as(usize, observability.max_method_stats), state.method_stat_count);
    try std.testing.expectEqual(@as(u64, 1), state.dropped_method_stat_observations);
    try std.testing.expectEqual(@as(u64, 1), state.truncated_method_names);
    try std.testing.expect(state.method_stats[0].name_truncated);

    try std.testing.expectEqual(@as(u64, 1), state.truncated_cancellation_request_ids);
    try std.testing.expectEqual(@as(u64, 1), state.truncated_cancellation_methods);
    try std.testing.expectEqual(@as(u64, 1), state.cancellation_unknown);
    const cancellation = state.cancellation_events[0];
    try std.testing.expect(cancellation.mcp_request_id_truncated);
    try std.testing.expect(cancellation.method_truncated);
}

test "concurrent recorders keep exact totals and snapshots are consistent copies" {
    var state = observability.State{};
    const Recorder = struct {
        fn run(target: *observability.State, index: usize) void {
            var method_buf: [32]u8 = undefined;
            const method = std.fmt.bufPrint(&method_buf, "method/{d}", .{index % 3}) catch unreachable;
            for (0..500) |_| {
                // The method names live on this stack frame; the slot copies them.
                target.recordMcpRequest(method, 1, false);
                target.recordCancellation("requested_active", "integer", "7", "tools/call");
                target.recordToolCall("static_tool", 2, false);
            }
        }
    };
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*thread, index| thread.* = try std.Thread.spawn(.{}, Recorder.run, .{ &state, index });
    for (threads) |thread| thread.join();

    const snapshot = state.snapshot();
    try std.testing.expectEqual(@as(u64, 2000), snapshot.total_mcp_requests);
    try std.testing.expectEqual(@as(u64, 2000), snapshot.total_tool_calls);
    try std.testing.expectEqual(@as(u64, 2000), snapshot.cancellation_requested);
    try std.testing.expectEqual(@as(usize, 3), snapshot.method_stat_count);
    var method_calls: u64 = 0;
    for (snapshot.method_stats[0..snapshot.method_stat_count]) |stat| method_calls += stat.calls;
    try std.testing.expectEqual(@as(u64, 2000), method_calls);
    // The copy carries an unlocked mutex, so it can be recorded into directly.
    var copy = snapshot;
    copy.recordAuditWriteOk();
    try std.testing.expectEqual(@as(u64, 1), copy.audit_records_written);
}

test "command events keep their title and executable after the argv is freed" {
    var state = observability.State{};
    const argv = try std.testing.allocator.alloc([]const u8, 2);
    argv[0] = try std.testing.allocator.dupe(u8, "/opt/zig/zig");
    argv[1] = try std.testing.allocator.dupe(u8, "test");
    const title = try std.testing.allocator.dupe(u8, "zig test");
    state.recordCommand(title, argv, 5, true, null);
    state.recordCommand(title, argv, 6, true, null);
    for (argv) |arg| std.testing.allocator.free(arg);
    std.testing.allocator.free(argv);
    std.testing.allocator.free(title);

    const snapshot = state.snapshot();
    try std.testing.expectEqualStrings("/opt/zig/zig", snapshot.command_events[0].argv0);
    try std.testing.expectEqualStrings("zig test", snapshot.command_events[1].title);
    // Repeated names share one stored copy.
    try std.testing.expectEqual(@as(usize, 2), state.command_names.count);

    // Once the table is full, new names are recorded empty rather than borrowed.
    var full = observability.State{};
    var name_buffer: [16]u8 = undefined;
    for (0..observability.max_command_names) |index| {
        const name = try std.fmt.bufPrint(&name_buffer, "cmd-{d}", .{index});
        _ = full.command_names.intern(name);
    }
    full.recordCommand("brand new", &.{"/bin/new"}, 1, true, null);
    try std.testing.expectEqualStrings("", full.command_events[0].title);
    try std.testing.expectEqualStrings("", full.command_events[0].argv0);
}
