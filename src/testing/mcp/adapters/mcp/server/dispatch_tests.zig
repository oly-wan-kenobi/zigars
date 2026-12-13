//! Stdio dispatcher liveness tests. A thread-safe in-memory transport plays a
//! scripted client while fake slow tools run on the tool worker, pinning that:
//! lightweight requests are answered while a tool runs; queued tool calls start
//! without any further client frame; notifications/cancelled reaches the running
//! tool, drops a queued call, and is classified completed_late afterwards; EOF
//! during a running tool shuts down cleanly; a worker-side client round trip gets
//! its response routed; runtime-state requests wait for the runtime lock but are
//! served while the tool is in a blocking section, including a real LspClient request
//! waiting on a scripted ZLS; and the serial fallback keeps
//! request order.

const std = @import("std");
const mcp = @import("mcp");

const server_mod = @import("../../../../../adapters/mcp/server.zig");
const observability_mod = @import("../../../../../infra/observability/state.zig");
const logging = @import("../../../../../infra/observability/logging.zig");
const LspClient = @import("../../../../../infra/zls/client.zig").LspClient;
const LspTransport = @import("../../../../../infra/zls/transport.zig").LspTransport;
const zls_support = @import("../../../../../infra/zls/client_test_support.zig");

const Server = server_mod.Server;
const ToolResult = mcp.tools.ToolResult;
const ToolError = mcp.tools.ToolError;

/// Upper bound for every wait in this file; a regression fails instead of hanging.
const wait_budget_ms: u64 = 10_000;

/// Thread-safe scripted client. `receive` runs on the server's reader task and
/// `send` on the dispatcher and the tool worker, while tool fixtures and the test
/// thread inspect the sent frames.
const ChannelTransport = struct {
    io: std.Io,
    script: []const Step,
    index: usize = 0,
    /// After the script: hold the stream open until a sent frame contains this
    /// needle (or `wait_budget_ms` elapses), then report EndOfStream.
    hold_until: ?[]const u8 = null,
    hold_timed_out: bool = false,
    mutex: std.Io.Mutex = .init,
    sent: std.ArrayList([]u8) = .empty,

    const Step = struct {
        frame: []const u8,
        /// Deliver this frame only after a sent frame contains the needle.
        after_sent: ?[]const u8 = null,
    };

    fn deinit(self: *ChannelTransport) void {
        for (self.sent.items) |message| std.testing.allocator.free(message);
        self.sent.deinit(std.testing.allocator);
    }

    fn transport(self: *ChannelTransport) mcp.transport.Transport {
        return .{ .ptr = self, .vtable = &.{ .send = send, .receive = receive, .close = close } };
    }

    fn send(ptr: *anyopaque, _: std.Io, _: std.mem.Allocator, message: []const u8) mcp.transport.Transport.SendError!void {
        const self: *ChannelTransport = @ptrCast(@alignCast(ptr));
        const owned = std.testing.allocator.dupe(u8, message) catch return error.OutOfMemory;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.sent.append(std.testing.allocator, owned) catch {
            std.testing.allocator.free(owned);
            return error.OutOfMemory;
        };
    }

    fn receive(ptr: *anyopaque, _: std.Io, allocator: std.mem.Allocator) mcp.transport.Transport.ReceiveError!?[]const u8 {
        const self: *ChannelTransport = @ptrCast(@alignCast(ptr));
        if (self.index < self.script.len) {
            const step = self.script[self.index];
            self.index += 1;
            if (step.after_sent) |needle| _ = self.waitSent(needle);
            return allocator.dupe(u8, step.frame) catch return error.OutOfMemory;
        }
        if (self.hold_until) |needle| {
            self.hold_until = null;
            if (!self.waitSent(needle)) self.hold_timed_out = true;
        }
        return error.EndOfStream;
    }

    fn close(_: *anyopaque) void {}

    /// Index of the first sent frame containing `needle`.
    fn sentIndex(self: *ChannelTransport, needle: []const u8) ?usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.sent.items, 0..) |message, index| {
            if (std.mem.indexOf(u8, message, needle) != null) return index;
        }
        return null;
    }

    fn sawSent(self: *ChannelTransport, needle: []const u8) bool {
        return self.sentIndex(needle) != null;
    }

    /// Polls until a sent frame contains `needle`; false after the wait budget.
    fn waitSent(self: *ChannelTransport, needle: []const u8) bool {
        const started = nowMs(self.io);
        while (nowMs(self.io) - started < wait_budget_ms) {
            if (self.sawSent(needle)) return true;
            sleepMs(self.io, 2);
        }
        return false;
    }

    fn sentCount(self: *ChannelTransport) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.sent.items.len;
    }
};

fn nowMs(io: std.Io) u64 {
    const ns = std.Io.Clock.now(.awake, io).nanoseconds;
    return @intCast(@divTrunc(ns, std.time.ns_per_ms));
}

fn sleepMs(io: std.Io, ms: i64) void {
    io.sleep(std.Io.Duration.fromMilliseconds(ms), .awake) catch {};
}

/// Shared state handed to fake tools through `Tool.user_data`.
const Fixture = struct {
    transport: *ChannelTransport,
    observability: ?*observability_mod.State = null,
    zls_client: ?*LspClient = null,
    slow_zls: ?*SlowZls = null,
    /// Token of the running fake job (`fakeJobTool`); set before the tool
    /// announces itself, read by `fakeJobCancelTool`.
    job_token: ?@import("cancellation").Token = null,
};

fn fixtureFrom(user_data: ?*anyopaque) *Fixture {
    return @ptrCast(@alignCast(user_data.?));
}

/// Static single-text-block result; no deinit callback is needed.
fn textResult(comptime text: []const u8) ToolResult {
    const content = comptime [_]mcp.types.ContentBlock{.{ .text = .{ .text = text } }};
    return .{ .content = &content };
}

fn addTool(server: *Server, name: []const u8, cancellable: bool, fixture: *Fixture, handler: anytype) !void {
    try server.addTool(.{ .name = name, .handler = handler, .user_data = fixture, .cancellable = cancellable });
}

/// Waits until the ping with id 3 was answered, proving the dispatcher served it
/// while this tool still ran.
fn waitForPingTool(user_data: ?*anyopaque, _: *Server, _: std.Io, _: std.mem.Allocator, _: ?std.json.Value) ToolError!ToolResult {
    const fixture = fixtureFrom(user_data);
    if (fixture.transport.waitSent("\"id\":3")) return textResult("ping-answered-during-tool");
    return textResult("ping-not-answered");
}

fn slowTool(_: ?*anyopaque, _: *Server, io: std.Io, _: std.mem.Allocator, _: ?std.json.Value) ToolError!ToolResult {
    sleepMs(io, 100);
    return textResult("slow-done");
}

fn fastTool(_: ?*anyopaque, _: *Server, _: std.Io, _: std.mem.Allocator, _: ?std.json.Value) ToolError!ToolResult {
    return textResult("fast-done");
}

/// Polls the cooperative cancellation token the way subprocess runners do.
fn cancellableTool(_: ?*anyopaque, server: *Server, io: std.Io, _: std.mem.Allocator, _: ?std.json.Value) ToolError!ToolResult {
    const token = server.currentCancellationToken() orelse return textResult("no-token");
    const started = nowMs(io);
    while (nowMs(io) - started < wait_budget_ms) {
        if (token.isCancelled()) return textResult("observed-cancellation");
        sleepMs(io, 2);
    }
    return textResult("cancellation-never-arrived");
}

/// Holds the worker until the dispatcher recorded the cancellation of the
/// queued call, so the cancel provably arrives while the call is still queued.
fn holdUntilQueuedCancelTool(user_data: ?*anyopaque, _: *Server, io: std.Io, _: std.mem.Allocator, _: ?std.json.Value) ToolError!ToolResult {
    const state = fixtureFrom(user_data).observability.?;
    const started = nowMs(io);
    while (nowMs(io) - started < wait_budget_ms) {
        if (state.snapshot().cancellation_event_count >= 1) return textResult("queued-cancel-seen");
        sleepMs(io, 2);
    }
    return textResult("queued-cancel-missing");
}

/// Runs an elicitation round trip from the worker thread.
fn elicitingTool(_: ?*anyopaque, server: *Server, io: std.Io, allocator: std.mem.Allocator, _: ?std.json.Value) ToolError!ToolResult {
    const response = server.requestClientProtocol(io, allocator, .{
        .feature = .elicitation,
        .method = "elicitation/create",
        .params = .{ .object = .empty },
        .timeout_ms = wait_budget_ms,
    }) catch return error.OutOfMemory;
    if (response.status == .accepted and response.used) return textResult("elicitation-accepted");
    if (response.status == .cancelled) return textResult("elicitation-cancelled");
    if (response.status == .timeout and std.mem.indexOf(u8, response.unavailable_reason, "transport closed") != null) {
        return textResult("elicitation-transport-closed");
    }
    return textResult("elicitation-not-accepted");
}

/// Holds the runtime lock (as every tool handler does), checks that a
/// resources/read stays parked while ping is still answered, then opens a
/// blocking section and expects the parked read to be served inside it.
fn runtimeLockTool(user_data: ?*anyopaque, server: *Server, io: std.Io, allocator: std.mem.Allocator, _: ?std.json.Value) ToolError!ToolResult {
    const transport = fixtureFrom(user_data).transport;
    // Tell the scripted client the handler (and so the runtime lock) is live;
    // it sends the resources/read and ping only after this frame.
    server.sendLogMessage(io, allocator, .info, "tool-holds-runtime-lock") catch return error.OutOfMemory;
    if (!transport.waitSent("\"id\":4")) return textResult("ping-blocked-by-runtime-lock");
    if (transport.sawSent("\"id\":3")) return textResult("resource-read-ignored-runtime-lock");
    const token = server.currentCancellationToken() orelse return textResult("no-token");
    token.beginBlocking();
    const served = transport.waitSent("\"id\":3");
    token.endBlocking();
    if (served) return textResult("resource-served-in-blocking-section");
    return textResult("resource-not-served-in-blocking-section");
}

fn staticResource(_: ?*anyopaque, _: std.Io, _: std.mem.Allocator, uri: []const u8) mcp.resources.ResourceError!mcp.resources.ResourceContent {
    return .{ .uri = uri, .mimeType = "text/plain", .text = "resource-body" };
}

fn initTransport(script: []const ChannelTransport.Step, hold_until: ?[]const u8) ChannelTransport {
    return .{ .io = std.testing.io, .script = script, .hold_until = hold_until };
}

fn expectSentContains(transport: *ChannelTransport, needle: []const u8) !void {
    if (!transport.sawSent(needle)) {
        std.debug.print("missing sent frame containing {s}\n", .{needle});
        return error.TestExpectedEqual;
    }
}

test "ping is answered while a cancellable tool runs on the worker" {
    var transport = initTransport(&.{
        .{ .frame =
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"wait_for_ping","arguments":{}}}
        },
        .{ .frame =
        \\{"jsonrpc":"2.0","id":3,"method":"ping"}
        },
    }, "\"id\":2");
    defer transport.deinit();
    var fixture: Fixture = .{ .transport = &transport };
    var server = Server.init(std.testing.allocator, .{ .name = "dispatch", .version = "1" });
    defer server.deinit();
    server.state = .ready;
    try addTool(&server, "wait_for_ping", true, &fixture, waitForPingTool);

    try server.runWithTransport(std.testing.io, std.testing.allocator, transport.transport());

    try std.testing.expect(!transport.hold_timed_out);
    try expectSentContains(&transport, "ping-answered-during-tool");
    // The ping response went out before the tool response.
    try std.testing.expect(transport.sentIndex("\"id\":3").? < transport.sentIndex("\"id\":2").?);
    try std.testing.expectEqual(server_mod.ServerState.stopped, server.state);
}

test "queued tool calls run FIFO without waiting for another client frame" {
    var transport = initTransport(&.{
        .{ .frame =
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"slow","arguments":{}}}
        },
        .{ .frame =
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"slow","arguments":{}}}
        },
        .{ .frame =
        \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"fast_inline","arguments":{}}}
        },
    }, "\"id\":4");
    defer transport.deinit();
    var fixture: Fixture = .{ .transport = &transport };
    var server = Server.init(std.testing.allocator, .{ .name = "dispatch", .version = "1" });
    defer server.deinit();
    server.state = .ready;
    try addTool(&server, "slow", true, &fixture, slowTool);
    try addTool(&server, "fast_inline", false, &fixture, fastTool);

    try server.runWithTransport(std.testing.io, std.testing.allocator, transport.transport());

    // The reader holds the stream open after the script, so every queued call
    // had to start from the worker-completion wakeup alone.
    try std.testing.expect(!transport.hold_timed_out);
    const first = transport.sentIndex("\"id\":2").?;
    const second = transport.sentIndex("\"id\":3").?;
    const third = transport.sentIndex("\"id\":4").?;
    try std.testing.expect(first < second and second < third);
    try expectSentContains(&transport, "fast-done");
}

test "cancellation reaches the running tool and later cancels are completed_late" {
    var transport = initTransport(&.{
        .{ .frame =
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"cancellable","arguments":{}}}
        },
        .{ .frame =
        \\{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":2,"reason":"user stopped"}}
        },
        .{ .frame =
        \\{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":2,"reason":"again"}}
        , .after_sent = "\"id\":2" },
        .{ .frame =
        \\{"jsonrpc":"2.0","id":9,"method":"ping"}
        },
    }, "\"id\":9");
    defer transport.deinit();
    var state = observability_mod.State{};
    var fixture: Fixture = .{ .transport = &transport };
    var server = Server.init(std.testing.allocator, .{ .name = "dispatch", .version = "1" });
    defer server.deinit();
    server.state = .ready;
    server.setObservability(state.recorder());
    try addTool(&server, "cancellable", true, &fixture, cancellableTool);

    try server.runWithTransport(std.testing.io, std.testing.allocator, transport.transport());

    try std.testing.expect(!transport.hold_timed_out);
    try expectSentContains(&transport, "observed-cancellation");
    const snapshot = state.snapshot();
    try std.testing.expectEqual(@as(u64, 2), snapshot.cancellation_event_count);
    try std.testing.expectEqualStrings("requested_active", snapshot.cancellation_events[0].status);
    try std.testing.expectEqualStrings("completed_late", snapshot.cancellation_events[1].status);
}

test "a modern tools/call runs on the worker without a handshake and observes cancellation" {
    // No initialize: the 2026-07-28 request carries its own _meta, so the
    // dispatcher must still start it on the worker (where a cancel reaches it)
    // and the reply must be stamped for the modern era.
    var transport = initTransport(&.{
        .{ .frame =
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"cancellable","arguments":{},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}
        },
        .{ .frame =
        \\{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":2,"reason":"user stopped"}}
        },
        .{ .frame =
        \\{"jsonrpc":"2.0","id":3,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}
        , .after_sent = "\"id\":2" },
    }, "\"id\":3");
    defer transport.deinit();
    var fixture: Fixture = .{ .transport = &transport };
    var server = Server.init(std.testing.allocator, .{ .name = "dispatch", .version = "1" });
    defer server.deinit();
    try addTool(&server, "cancellable", true, &fixture, cancellableTool);

    try server.runWithTransport(std.testing.io, std.testing.allocator, transport.transport());

    try std.testing.expect(!transport.hold_timed_out);
    try expectSentContains(&transport, "observed-cancellation");
    try expectSentContains(&transport, "\"resultType\":\"complete\"");
    try expectSentContains(&transport, "\"ttlMs\":3600000");
    try std.testing.expectEqual(server_mod.ServerState.stopped, server.state);
    try std.testing.expect(server.client_info == null);
}

test "cancelling a queued tool call drops it without a response" {
    var transport = initTransport(&.{
        .{ .frame =
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hold","arguments":{}}}
        },
        .{ .frame =
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"fast","arguments":{}}}
        },
        .{ .frame =
        \\{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":3}}
        },
    }, "\"id\":2");
    defer transport.deinit();
    var state = observability_mod.State{};
    var fixture: Fixture = .{ .transport = &transport, .observability = &state };
    var server = Server.init(std.testing.allocator, .{ .name = "dispatch", .version = "1" });
    defer server.deinit();
    server.state = .ready;
    server.setObservability(state.recorder());
    try addTool(&server, "hold", true, &fixture, holdUntilQueuedCancelTool);
    try addTool(&server, "fast", true, &fixture, fastTool);

    try server.runWithTransport(std.testing.io, std.testing.allocator, transport.transport());

    try std.testing.expect(!transport.hold_timed_out);
    try expectSentContains(&transport, "queued-cancel-seen");
    try std.testing.expect(!transport.sawSent("\"id\":3"));
    try std.testing.expect(!transport.sawSent("fast-done"));
    const snapshot = state.snapshot();
    try std.testing.expectEqualStrings("requested_queued", snapshot.cancellation_events[0].status);
}

test "EOF while a tool runs still answers it and shuts down cleanly" {
    var transport = initTransport(&.{
        .{ .frame =
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"slow","arguments":{}}}
        },
    }, null);
    defer transport.deinit();
    var fixture: Fixture = .{ .transport = &transport };
    var server = Server.init(std.testing.allocator, .{ .name = "dispatch", .version = "1" });
    defer server.deinit();
    server.state = .ready;
    try addTool(&server, "slow", true, &fixture, slowTool);

    try server.runWithTransport(std.testing.io, std.testing.allocator, transport.transport());

    try expectSentContains(&transport, "slow-done");
    try std.testing.expectEqual(server_mod.ServerState.stopped, server.state);
    try std.testing.expect(server.dispatch.worker == null);
    try std.testing.expect(server.dispatch.inbox == null);
}

test "worker-side client round trips get their response routed by the dispatcher" {
    var transport = initTransport(&.{
        .{ .frame =
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"elicit","arguments":{}}}
        },
        .{ .frame =
        \\{"jsonrpc":"2.0","id":1,"result":{"action":"accept","content":{"confirm":true}}}
        , .after_sent = "elicitation/create" },
    }, "\"id\":2");
    defer transport.deinit();
    var fixture: Fixture = .{ .transport = &transport };
    var server = Server.init(std.testing.allocator, .{ .name = "dispatch", .version = "1" });
    defer server.deinit();
    server.state = .ready;
    server.client_capabilities = .{ .elicitation = .{ .form = .{} } };
    try addTool(&server, "elicit", true, &fixture, elicitingTool);

    try server.runWithTransport(std.testing.io, std.testing.allocator, transport.transport());

    try std.testing.expect(!transport.hold_timed_out);
    try expectSentContains(&transport, "elicitation-accepted");
    try std.testing.expectEqual(@as(usize, 0), server.pending_requests.count());
}

test "cancelling a tool blocked on a client round trip ends the wait" {
    var transport = initTransport(&.{
        .{ .frame =
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"elicit","arguments":{}}}
        },
        .{ .frame =
        \\{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":2}}
        , .after_sent = "elicitation/create" },
    }, "\"id\":2");
    defer transport.deinit();
    var fixture: Fixture = .{ .transport = &transport };
    var server = Server.init(std.testing.allocator, .{ .name = "dispatch", .version = "1" });
    defer server.deinit();
    server.state = .ready;
    server.client_capabilities = .{ .elicitation = .{ .form = .{} } };
    try addTool(&server, "elicit", true, &fixture, elicitingTool);

    try server.runWithTransport(std.testing.io, std.testing.allocator, transport.transport());

    try std.testing.expect(!transport.hold_timed_out);
    try expectSentContains(&transport, "elicitation-cancelled");
    try std.testing.expectEqual(@as(usize, 0), server.pending_requests.count());
}

test "EOF while a tool awaits a client round trip reports the closed transport" {
    var transport = initTransport(&.{
        .{ .frame =
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"elicit","arguments":{}}}
        },
    }, "elicitation/create");
    defer transport.deinit();
    var fixture: Fixture = .{ .transport = &transport };
    var server = Server.init(std.testing.allocator, .{ .name = "dispatch", .version = "1" });
    defer server.deinit();
    server.state = .ready;
    server.client_capabilities = .{ .elicitation = .{ .form = .{} } };
    try addTool(&server, "elicit", true, &fixture, elicitingTool);

    try server.runWithTransport(std.testing.io, std.testing.allocator, transport.transport());

    try std.testing.expect(!transport.hold_timed_out);
    try expectSentContains(&transport, "elicitation-transport-closed");
    try std.testing.expectEqual(server_mod.ServerState.stopped, server.state);
}

test "runtime-state requests wait for the runtime lock and run in blocking sections" {
    var transport = initTransport(&.{
        .{ .frame =
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"runtime_lock","arguments":{}}}
        },
        .{ .frame =
        \\{"jsonrpc":"2.0","id":3,"method":"resources/read","params":{"uri":"zigars://test/resource"}}
        , .after_sent = "tool-holds-runtime-lock" },
        .{ .frame =
        \\{"jsonrpc":"2.0","id":4,"method":"ping"}
        },
    }, "\"id\":2");
    defer transport.deinit();
    var fixture: Fixture = .{ .transport = &transport };
    var server = Server.init(std.testing.allocator, .{ .name = "dispatch", .version = "1" });
    defer server.deinit();
    server.state = .ready;
    try server.addResource(.{ .uri = "zigars://test/resource", .name = "test resource", .handler = staticResource });
    try addTool(&server, "runtime_lock", true, &fixture, runtimeLockTool);

    try server.runWithTransport(std.testing.io, std.testing.allocator, transport.transport());

    try std.testing.expect(!transport.hold_timed_out);
    try expectSentContains(&transport, "resource-served-in-blocking-section");
    try expectSentContains(&transport, "resource-body");
}

test "serial dispatch fallback answers requests in order without a worker" {
    var transport = initTransport(&.{
        .{ .frame =
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"cancellable","arguments":{}}}
        },
        .{ .frame =
        \\{"jsonrpc":"2.0","id":3,"method":"ping"}
        },
    }, null);
    defer transport.deinit();
    var fixture: Fixture = .{ .transport = &transport };
    var server = Server.init(std.testing.allocator, .{ .name = "dispatch", .version = "1" });
    defer server.deinit();
    server.state = .ready;
    server.dispatch.serial = true;
    try addTool(&server, "cancellable", true, &fixture, cancellableTool);

    try server.runWithTransport(std.testing.io, std.testing.allocator, transport.transport());

    // Inline on the loop thread a tool gets no live cancellation token.
    try expectSentContains(&transport, "no-token");
    try std.testing.expect(transport.sentIndex("\"id\":2").? < transport.sentIndex("\"id\":3").?);
    try std.testing.expectEqual(@as(usize, 2), transport.sentCount());
}

test "dispatcher routing classifies tool barriers and runtime-locked methods" {
    const dispatch = @import("../../../../../adapters/mcp/server/dispatch.zig");
    try std.testing.expect(dispatch.isToolBarrier("tools/call"));
    try std.testing.expect(dispatch.isToolBarrier("shutdown"));
    try std.testing.expect(!dispatch.isToolBarrier("ping"));
    for ([_][]const u8{ "resources/read", "resources/subscribe", "tasks/get", "tasks/result", "tasks/list", "tasks/cancel" }) |method| {
        try std.testing.expect(dispatch.needsRuntimeLock(method));
    }
    for ([_][]const u8{ "ping", "tools/list", "resources/list", "prompts/get", "completion/complete", "logging/setLevel" }) |method| {
        try std.testing.expect(!dispatch.needsRuntimeLock(method));
    }
}

test "a zigars_job_cancel tool call is a runtime control call, not a tool barrier" {
    const dispatch = @import("../../../../../adapters/mcp/server/dispatch.zig");
    const frames = [_]struct { frame: []const u8, control: bool }{
        .{ .frame = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"zigars_job_cancel\",\"arguments\":{\"job_id\":\"job-1\"}}}", .control = true },
        .{ .frame = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"zigars_job_start\",\"arguments\":{}}}", .control = false },
        .{ .frame = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tasks/cancel\",\"params\":{\"name\":\"zigars_job_cancel\"}}", .control = false },
        .{ .frame = "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{}}", .control = false },
    };
    for (frames) |case| {
        const parsed = try mcp.jsonrpc.parseMessage(std.testing.allocator, case.frame);
        defer parsed.deinit();
        try std.testing.expectEqual(case.control, dispatch.runtimeControlCall(parsed.message.request));
    }
}

/// A command-backed job: records its token for the cancel tool, announces
/// itself, then waits for cancellation in a blocking section (as the command
/// runner does while a command runs, releasing the runtime lock).
fn fakeJobTool(user_data: ?*anyopaque, server: *Server, io: std.Io, allocator: std.mem.Allocator, _: ?std.json.Value) ToolError!ToolResult {
    const fixture = fixtureFrom(user_data);
    const token = server.currentCancellationToken() orelse return textResult("no-token");
    fixture.job_token = token;
    server.sendLogMessage(io, allocator, .info, "fake-job-running") catch return error.OutOfMemory;
    token.beginBlocking();
    defer token.endBlocking();
    const started = nowMs(io);
    while (nowMs(io) - started < wait_budget_ms) {
        if (token.isCancelled()) return textResult("job-stopped-by-cancel-tool");
        sleepMs(io, 2);
    }
    return textResult("job-cancel-never-arrived");
}

/// Stands in for `zigars_job_cancel`: stops the running job's call.
fn fakeJobCancelTool(user_data: ?*anyopaque, _: *Server, _: std.Io, _: std.mem.Allocator, _: ?std.json.Value) ToolError!ToolResult {
    const token = fixtureFrom(user_data).job_token orelse return textResult("no-running-job");
    _ = token.request("zigars_job_cancel");
    return textResult("job-cancel-delivered");
}

test "zigars_job_cancel reaches a running job instead of queueing behind it" {
    var transport = initTransport(&.{
        .{ .frame =
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"fake_job","arguments":{}}}
        },
        .{ .frame =
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"zigars_job_cancel","arguments":{"job_id":"job-1"}}}
        , .after_sent = "fake-job-running" },
    }, "\"id\":2");
    defer transport.deinit();
    var fixture: Fixture = .{ .transport = &transport };
    var server = Server.init(std.testing.allocator, .{ .name = "dispatch", .version = "1" });
    defer server.deinit();
    server.state = .ready;
    try addTool(&server, "fake_job", true, &fixture, fakeJobTool);
    try addTool(&server, "zigars_job_cancel", false, &fixture, fakeJobCancelTool);

    try server.runWithTransport(std.testing.io, std.testing.allocator, transport.transport());

    try std.testing.expect(!transport.hold_timed_out);
    try expectSentContains(&transport, "job-cancel-delivered");
    try expectSentContains(&transport, "job-stopped-by-cancel-tool");
    // The cancel was answered while the job still ran, not after it.
    try std.testing.expect(transport.sentIndex("\"id\":3").? < transport.sentIndex("\"id\":2").?);
}

/// Reports two subprocess samples through the call's token, as the command
/// runner does while it polls a running command.
fn reportingTool(_: ?*anyopaque, server: *Server, _: std.Io, _: std.mem.Allocator, _: ?std.json.Value) ToolError!ToolResult {
    const token = server.currentCancellationToken() orelse return textResult("no-token");
    token.reportProgress(.{ .argv = &.{ "zig", "build" }, .elapsed_ms = 1_200, .stderr_lines = 3 });
    token.reportProgress(.{ .argv = &.{ "zig", "build" }, .elapsed_ms = 1_300, .stderr_lines = 5 });
    return textResult("reported");
}

/// Counts sent frames that contain `needle`.
fn sentContainingCount(transport: *ChannelTransport, needle: []const u8) usize {
    transport.mutex.lockUncancelable(transport.io);
    defer transport.mutex.unlock(transport.io);
    var count: usize = 0;
    for (transport.sent.items) |message| {
        if (std.mem.indexOf(u8, message, needle) != null) count += 1;
    }
    return count;
}

test "a call with a progress token gets notifications/progress from its worker" {
    var transport = initTransport(&.{
        .{ .frame =
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"reporting","arguments":{},"_meta":{"progressToken":"p-1"}}}
        },
        .{ .frame =
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"reporting","arguments":{}}}
        },
    }, "\"id\":3");
    defer transport.deinit();
    var fixture: Fixture = .{ .transport = &transport };
    var server = Server.init(std.testing.allocator, .{ .name = "dispatch", .version = "1" });
    defer server.deinit();
    server.state = .ready;
    server.dispatch.progress_interval_ms = 0;
    try addTool(&server, "reporting", true, &fixture, reportingTool);

    try server.runWithTransport(std.testing.io, std.testing.allocator, transport.transport());

    try std.testing.expect(!transport.hold_timed_out);
    // Only the call that sent a token gets progress, and all of it precedes its reply.
    try std.testing.expectEqual(@as(usize, 2), sentContainingCount(&transport, "\"method\":\"notifications/progress\""));
    try std.testing.expectEqual(@as(usize, 2), sentContainingCount(&transport, "\"progressToken\":\"p-1\""));
    try std.testing.expectEqual(@as(usize, 1), sentContainingCount(&transport, "zig build: 1.3s, stdout 0 lines, stderr 5 lines"));
    try std.testing.expect(transport.sentIndex("notifications/progress").? < transport.sentIndex("\"id\":2").?);
    try std.testing.expectEqual(@as(usize, 0), sentContainingCount(&transport, "\"total\""));
}

/// Waits, outside the runtime lock, until the read-only call (id 3) answered.
fn holdForReadOnlyTool(user_data: ?*anyopaque, server: *Server, _: std.Io, _: std.mem.Allocator, _: ?std.json.Value) ToolError!ToolResult {
    const token = server.currentCancellationToken() orelse return textResult("no-token");
    token.beginBlocking();
    const answered = fixtureFrom(user_data).transport.waitSent("\"id\":3");
    token.endBlocking();
    return if (answered) textResult("read-only-answered-alongside") else textResult("read-only-waited-for-tool");
}

/// Registers a pure in-memory tool whose derived readOnlyHint is true.
fn addReadOnlyTool(server: *Server, name: []const u8, fixture: *Fixture) !void {
    try server.addTool(.{
        .name = name,
        .handler = fastTool,
        .user_data = fixture,
        .annotations = .{ .readOnlyHint = true, .destructiveHint = false, .idempotentHint = true, .openWorldHint = false },
    });
}

test "a read-only call runs on a side worker while a cancellable tool runs" {
    var transport = initTransport(&.{
        .{ .frame =
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hold","arguments":{}}}
        },
        .{ .frame =
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"read_only","arguments":{}}}
        },
    }, "\"id\":2");
    defer transport.deinit();
    var fixture: Fixture = .{ .transport = &transport };
    var server = Server.init(std.testing.allocator, .{ .name = "dispatch", .version = "1" });
    defer server.deinit();
    server.state = .ready;
    try addTool(&server, "hold", true, &fixture, holdForReadOnlyTool);
    try addReadOnlyTool(&server, "read_only", &fixture);

    try server.runWithTransport(std.testing.io, std.testing.allocator, transport.transport());

    try std.testing.expect(!transport.hold_timed_out);
    try expectSentContains(&transport, "read-only-answered-alongside");
    try std.testing.expect(transport.sentIndex("\"id\":3").? < transport.sentIndex("\"id\":2").?);
}

test "a read-only call keeps its place behind calls already queued" {
    var transport = initTransport(&.{
        .{ .frame =
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"slow","arguments":{}}}
        },
        .{ .frame =
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"fast_inline","arguments":{}}}
        },
        .{ .frame =
        \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"read_only","arguments":{}}}
        },
    }, "\"id\":4");
    defer transport.deinit();
    var fixture: Fixture = .{ .transport = &transport };
    var server = Server.init(std.testing.allocator, .{ .name = "dispatch", .version = "1" });
    defer server.deinit();
    server.state = .ready;
    try addTool(&server, "slow", true, &fixture, slowTool);
    try addTool(&server, "fast_inline", false, &fixture, fastTool);
    try addReadOnlyTool(&server, "read_only", &fixture);

    try server.runWithTransport(std.testing.io, std.testing.allocator, transport.transport());

    try std.testing.expect(!transport.hold_timed_out);
    const first = transport.sentIndex("\"id\":2").?;
    const second = transport.sentIndex("\"id\":3").?;
    const third = transport.sentIndex("\"id\":4").?;
    try std.testing.expect(first < second and second < third);
}

test "side workers are capped and only take read-only calls with nothing queued" {
    const dispatch = @import("../../../../../adapters/mcp/server/dispatch.zig");
    // Nothing running: start (the main worker, or inline).
    try std.testing.expectEqual(dispatch.ToolPlan.start, dispatch.planTool(false, false, 0, true, true));
    // Main worker running: a read-only call with a free slot runs alongside.
    try std.testing.expectEqual(dispatch.ToolPlan.side, dispatch.planTool(true, true, 0, true, true));
    // At the cap, behind a queued call, or not read-only: queue.
    try std.testing.expectEqual(dispatch.ToolPlan.queue, dispatch.planTool(true, true, 0, false, true));
    try std.testing.expectEqual(dispatch.ToolPlan.queue, dispatch.planTool(true, true, 1, true, true));
    try std.testing.expectEqual(dispatch.ToolPlan.queue, dispatch.planTool(true, true, 0, true, false));
    // Only side workers left: new calls wait for them.
    try std.testing.expectEqual(dispatch.ToolPlan.queue, dispatch.planTool(true, false, 0, true, true));
    try std.testing.expect(dispatch.max_side_workers >= 1);
}

test "only one worker at a time holds the client round-trip slot" {
    const dispatch = @import("../../../../../adapters/mcp/server/dispatch.zig");
    var server = Server.init(std.testing.allocator, .{ .name = "dispatch", .version = "1" });
    defer server.deinit();
    var first: dispatch.Waiter = .{ .id = 1 };
    var second: dispatch.Waiter = .{ .id = 2 };
    try std.testing.expect(dispatch.armWaiter(&server, &first));
    try std.testing.expect(!dispatch.armWaiter(&server, &second));
    dispatch.disarmWaiter(&server, &first);
    try std.testing.expect(dispatch.armWaiter(&server, &second));
    dispatch.disarmWaiter(&server, &second);
}

test "a wake that delivers no response does not end a client round trip" {
    const dispatch = @import("../../../../../adapters/mcp/server/dispatch.zig");
    const io = std.testing.io;
    var server = Server.init(std.testing.allocator, .{ .name = "dispatch", .version = "1" });
    defer server.deinit();
    var waiter: dispatch.Waiter = .{ .id = 7 };
    try std.testing.expect(dispatch.armWaiter(&server, &waiter));
    // A cancel aimed at another call wakes the single waiter slot without a
    // response; the round trip must keep waiting instead of giving up.
    waiter.event.set(io);
    const started = std.Io.Clock.now(.awake, io).nanoseconds;
    const outcome = dispatch.awaitWaiter(&server, io, &waiter, 300);
    const elapsed_ms = @divTrunc(std.Io.Clock.now(.awake, io).nanoseconds - started, std.time.ns_per_ms);
    try std.testing.expect(outcome == .timeout);
    try std.testing.expect(elapsed_ms >= 250);
}

/// Scripted ZLS for the ZLS-wait test. It answers the first request only once
/// the dispatcher has answered both parked runtime requests (`resources/read`
/// id 3 and `tasks/list` id 4), so they can only be served while the tool waits
/// on ZLS. A regression that kept the runtime lock through the wait would make
/// it give up after `wait_budget_ms` and answer anyway; the tool reports which.
const SlowZls = struct {
    io: std.Io,
    transport: *ChannelTransport,
    read_end: std.Io.File,
    write_end: std.Io.File,
    runtime_requests_first: std.atomic.Value(bool) = .init(false),

    fn run(self: *SlowZls) void {
        defer self.read_end.close(self.io);
        defer self.write_end.close(self.io);
        var reader = LspTransport.Reader.init(self.read_end, self.io);
        var first = true;
        while (true) {
            const message = (reader.readMessage(std.heap.smp_allocator) catch return) orelse return;
            defer std.heap.smp_allocator.free(message);
            const parsed = std.json.parseFromSlice(std.json.Value, std.heap.smp_allocator, message, .{}) catch return;
            defer parsed.deinit();
            const id = switch (parsed.value.object.get("id") orelse continue) {
                .integer => |value| value,
                else => continue,
            };
            if (first) {
                first = false;
                const served = self.transport.waitSent("\"id\":3") and self.transport.waitSent("\"id\":4");
                self.runtime_requests_first.store(served, .release);
            }
            var buffer: [128]u8 = undefined;
            const body = std.fmt.bufPrint(&buffer, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":null}}", .{id}) catch return;
            LspTransport.writeMessage(self.write_end, self.io, body) catch return;
        }
    }
};

/// Sends one ZLS request through a real LspClient with the call's token, the
/// way the ZLS gateway does, after telling the client the handler holds the
/// runtime lock.
fn zlsWaitTool(user_data: ?*anyopaque, server: *Server, io: std.Io, allocator: std.mem.Allocator, _: ?std.json.Value) ToolError!ToolResult {
    const fixture = fixtureFrom(user_data);
    const client = fixture.zls_client.?;
    const zls = fixture.slow_zls.?;
    server.sendLogMessage(io, allocator, .info, "tool-holds-runtime-lock") catch return error.OutOfMemory;
    const token = server.currentCancellationToken() orelse return textResult("no-token");
    const response = client.sendRequestCancellable(allocator, "textDocument/hover", .{}, token) catch return textResult("zls-request-failed");
    allocator.free(response);
    if (zls.runtime_requests_first.load(.acquire)) return textResult("runtime-requests-served-while-zls-worked");
    return textResult("runtime-requests-waited-for-zls");
}

test "resources/read and tasks/list are served while a tool waits on ZLS" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var transport = initTransport(&.{
        .{ .frame =
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"zls_wait","arguments":{}}}
        },
        .{ .frame =
        \\{"jsonrpc":"2.0","id":3,"method":"resources/read","params":{"uri":"zigars://test/resource"}}
        , .after_sent = "tool-holds-runtime-lock" },
        .{ .frame =
        \\{"jsonrpc":"2.0","id":4,"method":"tasks/list","params":{}}
        },
    }, "\"id\":2");
    defer transport.deinit();

    var zls_threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer zls_threaded.deinit();
    const zls_io = zls_threaded.io();
    const to_server = try zls_support.testPipe();
    const from_server = try zls_support.testPipe();
    var slow: SlowZls = .{ .io = zls_io, .transport = &transport, .read_end = to_server.read_end, .write_end = from_server.write_end };
    const zls_thread = try std.Thread.spawn(.{}, SlowZls.run, .{&slow});
    var client = LspClient.initWithTimeout(std.testing.allocator, zls_io, @intCast(wait_budget_ms * 2));
    client.setLogger(logging.Logger.disabled());
    defer {
        client.deinit();
        zls_thread.join();
    }
    try client.connect(to_server.write_end, from_server.read_end, null);

    var fixture: Fixture = .{ .transport = &transport, .zls_client = &client, .slow_zls = &slow };
    var server = Server.init(std.testing.allocator, .{ .name = "dispatch", .version = "1" });
    defer server.deinit();
    server.state = .ready;
    try server.addResource(.{ .uri = "zigars://test/resource", .name = "test resource", .handler = staticResource });
    try addTool(&server, "zls_wait", true, &fixture, zlsWaitTool);

    try server.runWithTransport(std.testing.io, std.testing.allocator, transport.transport());

    try std.testing.expect(!transport.hold_timed_out);
    try expectSentContains(&transport, "runtime-requests-served-while-zls-worked");
    try expectSentContains(&transport, "resource-body");
    // Both runtime requests were answered before the tool call.
    try std.testing.expect(transport.sentIndex("\"id\":3").? < transport.sentIndex("\"id\":2").?);
    try std.testing.expect(transport.sentIndex("\"id\":4").? < transport.sentIndex("\"id\":2").?);
}
