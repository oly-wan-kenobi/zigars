//! Stdio request dispatcher for the first-party MCP server.
//!
//! Three kinds of threads cooperate while the stdio message loop runs:
//! - a reader task (`std.Io.concurrent`) is the only caller of
//!   `transport.receive()` and pushes every owned frame into the `Inbox`;
//! - the dispatcher (the thread that entered the message loop) pops frames,
//!   answers lightweight requests inline, routes `notifications/cancelled` and
//!   client responses, and schedules `tools/call` requests;
//! - at most one tool worker (`std.Thread`) runs a cancellable `tools/call`;
//! - while it runs, up to `max_side_workers` side workers run read-only calls
//!   (`readOnlyHint` tools) that arrive with nothing queued ahead of them.
//!
//! Other tool calls and `shutdown` are serialized FIFO behind the running
//! workers. Requests that read runtime state (`resources/read`,
//! `resources/subscribe`, `subscriptions/listen`, `tasks/*`) take the runtime
//! lock, which a worker holds while its tool handler runs and releases around
//! blocking waits. A `subscriptions/listen` is acknowledged and registered,
//! then its handler returns: an open stream occupies no thread. See
//! docs/architecture.md ("Request concurrency").
//!
//! The HTTP transport reuses the worker record (`prepareWorker`, `adopt`) for
//! every request it serves on a connection thread, so each request has its own
//! cancellation token, request slots, and progress reporter there too, and
//! `beginBlocking`/`endBlocking` also run the blocking hooks of the thread's
//! call scope (call_scope.zig), which release the HTTP dispatch lock.
const std = @import("std");
const mcp = @import("mcp");
const cancellation = @import("cancellation");

const call_scope = @import("call_scope.zig");
const correlation = @import("../correlation.zig");
const era = @import("era.zig");
const inbox_mod = @import("inbox.zig");
const mrtr = @import("mrtr.zig");
const progress_mod = @import("progress.zig");

const jsonrpc = mcp.jsonrpc;
const types = mcp.types;

// Functions here take the server as `anytype` (always `*Server`) and identify
// it by its type-erased address, so this module never imports server.zig.

/// Frame queue shared by the reader task and the dispatcher.
pub const Inbox = inbox_mod.Inbox;

/// Inbound request executing on one thread, carrying its cancellation token.
pub const ActiveRequest = struct {
    request_id: correlation.RequestId,
    method: []const u8,
    cancellable: bool,
    state: *cancellation.State,
    /// Protocol era and per-request client declarations (modern requests).
    request_era: era.RequestContext = .{},
    /// The response (or error) for `request_id` has been written; set by the
    /// thread handling it. Ends request-scoped log lines.
    responded: bool = false,
    /// Multi round-trip state of a 2026-07-28 `tools/call` while its tool
    /// runs; points into the handling frame.
    mrtr: ?*mrtr.Exchange = null,
};

/// Dispatcher scheduling state embedded in `Server`. Fields documented as
/// dispatcher-owned are touched only by the thread running the message loop.
pub const State = struct {
    /// Serializes every write to the transport (responses, notifications, and
    /// server-to-client requests) so frames from different threads never interleave.
    send_mutex: std.Io.Mutex = .init,
    /// Serializes stderr diagnostics written from different threads.
    log_mutex: std.Io.Mutex = .init,
    /// Spin lock for short bookkeeping sections: outbound request ids and
    /// `pending_requests`, the completed-request ring, and `waiter`.
    protocol_mutex: std.atomic.Mutex = .unlocked,
    /// Runtime lock. Held while a tool handler or a `resources/read`,
    /// `tasks/*`, or subscription handler touches shared runtime state.
    runtime_mutex: std.Io.Mutex = .init,
    /// Inbox of the running stdio loop; null in serial mode, HTTP mode, and tests
    /// that call handlers directly. Set before any worker starts and cleared only
    /// after the worker has been joined, so a worker may read it.
    inbox: ?*Inbox = null,
    /// Allocator owning queued frames while the loop runs (dispatcher-owned).
    frame_allocator: ?std.mem.Allocator = null,
    /// Tool worker currently running (dispatcher-owned).
    worker: ?*Worker = null,
    /// Read-only calls running alongside `worker` (dispatcher-owned).
    side_workers: [max_side_workers]?*Worker = @splat(null),
    /// Worker-side client round trip awaiting its response (guarded by `protocol_mutex`).
    waiter: ?*Waiter = null,
    /// `tools/call` and `shutdown` frames waiting for the worker (FIFO, dispatcher-owned).
    tool_queue: std.ArrayListUnmanaged([]const u8) = .empty,
    /// Runtime-touching frames waiting for the runtime lock (FIFO, dispatcher-owned).
    runtime_queue: std.ArrayListUnmanaged([]const u8) = .empty,
    /// Forces the serial loop (no reader task, no worker). Tests use it to pin
    /// the fallback taken when the Io implementation cannot run tasks concurrently.
    serial: bool = false,
    /// Minimum time between progress notifications of one call (tests lower it).
    progress_interval_ms: u64 = progress_mod.default_interval_ms,
};

/// Most read-only calls that run alongside a running tool worker.
pub const max_side_workers = 2;

/// A cancellable `tools/call`, or a read-only call running alongside one, on
/// its own thread.
pub const Worker = struct {
    /// The owning `*Server`, type-erased.
    server: *anyopaque,
    io: std.Io,
    allocator: std.mem.Allocator,
    inbox: ?*Inbox,
    /// Owned raw frame and the parse that `request_id` borrows from.
    frame: []const u8,
    parsed: jsonrpc.ParsedMessage,
    request_id: correlation.RequestId,
    /// Flipped by the dispatcher when `notifications/cancelled` targets this call.
    cancellation: cancellation.State = .{},
    /// Request bookkeeping of the worker thread (mirrors `Server.active_request`).
    active_request: ?ActiveRequest = null,
    active_correlation: ?*const correlation.Context = null,
    /// Set just before the worker writes the response for `request_id`, so a
    /// cancel racing the response is classified completed_late.
    answered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Set when the request carries `params._meta.progressToken`; turns the
    /// command runner's progress samples into `notifications/progress`.
    /// Touched only by the worker thread.
    progress: ?progress_mod.Reporter = null,
    /// A read-only call started next to the main worker.
    side: bool = false,
    /// HTTP only: the call waits for its turn behind a running tool call;
    /// a cancel then drops it before it starts.
    queued: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: std.Thread = undefined,
};

/// One worker-side client round trip (elicitation) waiting for the dispatcher
/// to route the matching response.
pub const Waiter = struct {
    id: i64,
    /// Session whose response may complete the wait (`call_scope.SessionLink.uid`
    /// of the waiting request; 0 on stdio, where there is one client).
    owner: u64 = 0,
    /// Owned copy of the response frame, set by the dispatcher.
    frame: ?[]const u8 = null,
    event: std.Io.Event = .unset,
};

/// How a worker-side round trip ended.
pub const WaitOutcome = union(enum) {
    /// Owned response frame; free with the server allocator.
    frame: []const u8,
    cancelled,
    closed,
    timeout,
};

/// Where a `notifications/cancelled` was applied: the running worker's token
/// flipped, a still-queued call dropped, or the call had already answered.
pub const CancelRoute = call_scope.CancelRoute;

/// Worker that the current thread is executing, if it belongs to `server`.
threadlocal var tls_worker: ?*Worker = null;
/// Server whose runtime lock the current thread holds.
threadlocal var tls_runtime_holder: ?*const anyopaque = null;
/// Server whose runtime lock the current thread released for a blocking wait.
threadlocal var tls_runtime_released: ?*const anyopaque = null;

/// Type-erased identity of a `*Server`.
fn identity(server: anytype) *const anyopaque {
    return @ptrCast(server);
}

/// Returns the worker the calling thread runs for `server` (a stdio tool
/// worker, or an HTTP request thread that adopted its worker record), or null
/// on the dispatcher and test threads.
pub fn currentWorker(server: anytype) ?*Worker {
    const worker = tls_worker orelse return null;
    return if (@as(*const anyopaque, worker.server) == identity(server)) worker else null;
}

/// Releases a runtime lock acquired through `lockRuntime`/`tryLockRuntime`.
pub const RuntimeGuard = struct {
    /// Lock this guard acquired; null for a re-entrant (no-op) guard.
    mutex: ?*std.Io.Mutex = null,
    owner: ?*const anyopaque = null,
    io: std.Io,

    /// Unlocks when this guard acquired the lock; re-entrant guards are no-ops.
    pub fn release(self: RuntimeGuard) void {
        const mutex = self.mutex orelse return;
        tls_runtime_released = null;
        if (tls_runtime_holder != self.owner) return;
        tls_runtime_holder = null;
        mutex.unlock(self.io);
    }
};

/// Blocks until the runtime lock is held by this thread. Re-entrant per thread.
pub fn lockRuntime(server: anytype, io: std.Io) RuntimeGuard {
    if (tls_runtime_holder == identity(server)) return .{ .io = io };
    server.dispatch.runtime_mutex.lockUncancelable(io);
    tls_runtime_holder = identity(server);
    return .{ .mutex = &server.dispatch.runtime_mutex, .owner = identity(server), .io = io };
}

/// Takes the runtime lock without blocking; null while another thread holds it.
pub fn tryLockRuntime(server: anytype, io: std.Io) ?RuntimeGuard {
    if (tls_runtime_holder == identity(server)) return .{ .io = io };
    if (!server.dispatch.runtime_mutex.tryLock()) return null;
    tls_runtime_holder = identity(server);
    return .{ .mutex = &server.dispatch.runtime_mutex, .owner = identity(server), .io = io };
}

/// Temporarily releases the runtime lock held by this thread before a wait
/// that touches no shared runtime state, and wakes the dispatcher so parked
/// requests can run; then runs the blocking hook of the thread's call scope
/// (the HTTP transport releases its dispatch lock there). No-op for what the
/// thread does not hold.
pub fn beginBlocking(server: anytype, io: std.Io) void {
    if (tls_runtime_holder == identity(server)) {
        tls_runtime_holder = null;
        tls_runtime_released = identity(server);
        server.dispatch.runtime_mutex.unlock(io);
        if (server.dispatch.inbox) |inbox| inbox.wake(io);
    }
    // The scope's lock is the outer one: released after the runtime lock.
    call_scope.beginBlocking(server);
}

/// Reacquires what `beginBlocking` released, outer lock first.
pub fn endBlocking(server: anytype, io: std.Io) void {
    call_scope.endBlocking(server);
    if (tls_runtime_released != identity(server)) return;
    server.dispatch.runtime_mutex.lockUncancelable(io);
    tls_runtime_released = null;
    tls_runtime_holder = identity(server);
}

/// Acquires the short bookkeeping spin lock.
pub fn lockProtocol(server: anytype) void {
    while (!server.dispatch.protocol_mutex.tryLock()) std.atomic.spinLoopHint();
}

/// Releases the short bookkeeping spin lock.
pub fn unlockProtocol(server: anytype) void {
    server.dispatch.protocol_mutex.unlock();
}

/// Lock-guarded allocator wrapper. The dispatcher, the reader task, and a tool
/// worker allocate from the same parent concurrently; this serializes them even
/// when the parent is not thread-safe (the production `init.gpa` already is).
pub const ThreadSafeAllocator = struct {
    child_allocator: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,

    /// Returns the wrapped allocator; `self` must outlive every use of it.
    pub fn allocator(self: *ThreadSafeAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *ThreadSafeAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.child_allocator.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *ThreadSafeAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.child_allocator.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *ThreadSafeAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.child_allocator.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *ThreadSafeAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.child_allocator.rawFree(memory, alignment, ret_addr);
    }
};

/// Runs the message loop until EOF, a fatal read error, or `shutdown`. While it
/// runs, request and server allocations from the reader, dispatcher, and worker
/// threads go through a lock-guarded wrapper of `base_allocator` (and of the
/// server allocator when they differ).
pub fn run(server: anytype, io: std.Io, base_allocator: std.mem.Allocator) !void {
    var request_wrapper: ThreadSafeAllocator = .{ .child_allocator = base_allocator, .io = io };
    var server_wrapper: ThreadSafeAllocator = .{ .child_allocator = server.allocator, .io = io };
    const allocator = request_wrapper.allocator();
    const saved_server_allocator = server.allocator;
    server.allocator = if (sameAllocator(base_allocator, saved_server_allocator)) allocator else server_wrapper.allocator();
    defer server.allocator = saved_server_allocator;
    // Forwarded log lines reach the transport through the wrapper, which
    // outlives forwarding: it ends before this function returns.
    server.log_send_allocator = allocator;
    defer server.endLogForwarding(io);

    if (server.dispatch.serial) return runSerial(server, io, allocator);

    var inbox = Inbox.init(allocator);
    defer inbox.deinit();
    var reader = io.concurrent(ReaderEntry(@TypeOf(server)).run, .{ server, io, allocator, &inbox }) catch {
        server.logError(io, "Concurrent transport reader unavailable; serving requests serially");
        return runSerial(server, io, allocator);
    };
    // Teardown order (defers run in reverse): join the worker and free queued
    // frames, unpublish the inbox, stop the reader (cancellation interrupts a
    // blocked stdin read), then free the inbox.
    defer reader.cancel(io);
    server.dispatch.inbox = &inbox;
    server.dispatch.frame_allocator = allocator;
    defer {
        server.dispatch.inbox = null;
        server.dispatch.frame_allocator = null;
    }
    defer stopAll(server, io, allocator);

    while (server.state != .stopped and server.state != .shutting_down) {
        // Sample the event counter before checking predicates so a wake that
        // lands after a check still ends the wait below.
        const observed = inbox.epoch();
        if (try serviceQueues(server, io, allocator)) continue;
        if (inbox.takeDroppedLine(io)) {
            try replyLineTooLong(server, io, allocator);
            continue;
        }
        if (inbox.tryPop(io)) |frame| {
            try dispatchFrame(server, io, allocator, frame);
            continue;
        }
        if (inbox.drained(io)) {
            // Queues are empty here; without a worker nothing else can happen.
            if (!anyWorker(&server.dispatch)) {
                server.state = .shutting_down;
                break;
            }
            // A worker awaiting a client reply learns the transport closed.
            wakeWaiter(server, io);
        }
        inbox.wait(io, observed, .none);
    }
}

/// Serial fallback: the loop thread reads the transport itself and handles
/// every frame inline, so a cancellable tool is not cancellable here.
fn runSerial(server: anytype, io: std.Io, allocator: std.mem.Allocator) !void {
    while (server.state != .stopped and server.state != .shutting_down) {
        const message_data = server.transport.?.receive(io, allocator) catch |err| switch (err) {
            // EndOfStream is the clean client shutdown. ReadError and
            // ConnectionClosed mean the stream is unusable — Zig 0.16 surfaces a
            // closed stdin as a read error — so retrying would spin forever.
            error.EndOfStream, error.ReadError, error.ConnectionClosed => {
                server.state = .shutting_down;
                break;
            },
            // The transport already discarded the whole line; see `readerMain`.
            error.MessageTooLarge => {
                try replyLineTooLong(server, io, allocator);
                continue;
            },
            error.OutOfMemory => {
                server.logError(io, "Transport receive error");
                continue;
            },
        };
        if (message_data) |data| {
            defer allocator.free(data);
            try server.handleMessage(io, allocator, data);
        }
        try replayDeferredSerial(server, io, allocator);
    }
}

/// What the client is told about a stdio line dropped for its length.
pub const line_too_long_message = std.fmt.comptimePrint(
    "Invalid Request: a message line longer than {d} bytes was dropped unread",
    .{mcp.transport.max_stdio_line_len},
);

/// Answers a line the transport dropped for its length. Nothing of the line
/// was kept, so the reply cannot name the request it belonged to: it is an
/// Invalid Request error with a null id.
fn replyLineTooLong(server: anytype, io: std.Io, allocator: std.mem.Allocator) !void {
    server.logError(io, "Inbound line over the stdio size limit was dropped");
    try server.sendResponse(io, allocator, .{
        .error_response = jsonrpc.createErrorResponse(null, jsonrpc.ErrorCode.INVALID_REQUEST, line_too_long_message, null),
    });
}

/// Replays frames buffered by a dispatcher-thread client round trip, in
/// arrival order, stopping once a replayed `shutdown` ends the session.
fn replayDeferredSerial(server: anytype, io: std.Io, allocator: std.mem.Allocator) !void {
    while (server.deferred_requests.items.len > 0) {
        if (server.state == .shutting_down or server.state == .stopped) return;
        const raw = server.deferred_requests.orderedRemove(0);
        defer server.allocator.free(raw);
        try server.handleMessage(io, allocator, raw);
    }
}

/// Reader task entry point for a concrete `*Server` type.
fn ReaderEntry(comptime ServerPtr: type) type {
    return struct {
        fn run(server: ServerPtr, io: std.Io, allocator: std.mem.Allocator, inbox: *Inbox) void {
            readerMain(server, io, allocator, inbox);
        }
    };
}

/// Reader task: the only caller of `transport.receive()` while the loop runs.
fn readerMain(server: anytype, io: std.Io, allocator: std.mem.Allocator, inbox: *Inbox) void {
    defer inbox.close(io);
    const transport = server.transport orelse return;
    while (true) {
        const message = transport.receive(io, allocator) catch |err| switch (err) {
            // A canceled stdin read also lands here (the transport maps it to
            // ReadError), which is how the loop stops a reader blocked on input.
            error.EndOfStream, error.ReadError, error.ConnectionClosed => return,
            // An over-long stdio line: the transport read and discarded all
            // of it, through its newline, so the next receive starts at the
            // next line. The dispatcher sends the error reply (this task
            // only reads).
            error.MessageTooLarge => {
                inbox.noteDroppedLine(io);
                continue;
            },
            // A line that could not be buffered is discarded the same way,
            // with nothing to spare for a reply.
            error.OutOfMemory => {
                server.logError(io, "Transport receive error");
                continue;
            },
        };
        const frame = message orelse continue;
        inbox.push(io, frame) catch {
            allocator.free(frame);
            server.logError(io, "Inbound frame dropped on allocation failure");
        };
    }
}

/// Performs one unit of queued work, returning true when it did something.
fn serviceQueues(server: anytype, io: std.Io, allocator: std.mem.Allocator) !bool {
    const d = &server.dispatch;
    if (d.worker) |worker| {
        if (worker.done.load(.acquire)) {
            finishWorker(server, allocator);
            return true;
        }
    }
    for (&d.side_workers) |*slot| {
        const worker = slot.* orelse continue;
        if (!worker.done.load(.acquire)) continue;
        worker.thread.join();
        slot.* = null;
        destroyWorker(worker, allocator);
        return true;
    }
    if (d.runtime_queue.items.len > 0) {
        const maybe_guard = if (!anyWorker(d)) lockRuntime(server, io) else tryLockRuntime(server, io);
        if (maybe_guard) |guard| {
            defer guard.release();
            const frame = d.runtime_queue.orderedRemove(0);
            defer allocator.free(frame);
            try server.handleMessage(io, allocator, frame);
            return true;
        }
    }
    if (server.deferred_requests.items.len > 0) {
        const raw = server.deferred_requests.orderedRemove(0);
        defer server.allocator.free(raw);
        // Re-home the frame in the loop allocator so queues stay homogeneous.
        try dispatchFrame(server, io, allocator, try allocator.dupe(u8, raw));
        return true;
    }
    // Side workers finish first: the next queued call may run inline on this
    // thread, which must never block on a runtime lock a worker holds.
    if (!anyWorker(d) and d.tool_queue.items.len > 0) {
        try startTool(server, io, allocator, d.tool_queue.orderedRemove(0));
        return true;
    }
    return false;
}

/// True while the main worker or any side worker runs.
fn anyWorker(d: *const State) bool {
    if (d.worker != null) return true;
    for (d.side_workers) |slot| if (slot != null) return true;
    return false;
}

/// What the dispatcher does with an incoming `tools/call` or `shutdown`.
pub const ToolPlan = enum {
    /// Start now: on the main worker, or inline when not cancellable.
    start,
    /// Run on a side worker next to the running main worker.
    side,
    /// Wait FIFO for the running workers.
    queue,
};

/// Scheduling rule for tool barriers. A read-only call runs next to a running
/// main worker only when nothing is queued ahead of it (order with queued
/// calls is kept) and a side slot is free (the cap).
pub fn planTool(workers_running: bool, main_running: bool, queued: usize, side_slot_free: bool, read_only: bool) ToolPlan {
    if (queued == 0 and !workers_running) return .start;
    if (queued == 0 and main_running and read_only and side_slot_free) return .side;
    return .queue;
}

/// How the dispatcher schedules an inbound request.
const Route = enum {
    /// `tools/call` and `shutdown`: serialized FIFO behind the running worker.
    tool,
    /// Reads shared runtime state: needs the runtime lock. Also the runtime
    /// control tool calls (`runtimeControlCall`).
    runtime,
    /// Touches only server-owned registries: answered immediately.
    inline_request,
};

fn routeFor(method: []const u8) Route {
    const tool_methods = [_][]const u8{ "tools/call", "shutdown" };
    // `resources/subscribe` and `subscriptions/listen` read the resources to
    // record their baseline content.
    const runtime_methods = [_][]const u8{ "resources/read", "resources/subscribe", "subscriptions/listen", "tasks/get", "tasks/result", "tasks/list", "tasks/cancel" };
    for (tool_methods) |name| if (std.mem.eql(u8, method, name)) return .tool;
    for (runtime_methods) |name| if (std.mem.eql(u8, method, name)) return .runtime;
    return .inline_request;
}

/// Tools that act on a running job's call, as `tasks/cancel` does: a call to
/// one is scheduled like `tasks/cancel` (under the runtime lock, which the
/// running call releases while its command runs), never queued behind the
/// call it must reach, and over HTTP it takes no tool-gate turn.
const runtime_control_tools = [_][]const u8{"zigars_job_cancel"};

/// Whether `request` is a `tools/call` of a runtime control tool.
pub fn runtimeControlCall(request: jsonrpc.Request) bool {
    if (!std.mem.eql(u8, request.method, "tools/call")) return false;
    const tool_name = mcp.tools.getString(request.params, "name") orelse return false;
    for (runtime_control_tools) |name| if (std.mem.eql(u8, tool_name, name)) return true;
    return false;
}

fn requestRoute(request: jsonrpc.Request) Route {
    return if (runtimeControlCall(request)) .runtime else routeFor(request.method);
}

/// True for methods the dispatcher serializes behind a running tool worker.
pub fn isToolBarrier(method: []const u8) bool {
    return routeFor(method) == .tool;
}

/// True for methods whose handlers run under the runtime lock.
pub fn needsRuntimeLock(method: []const u8) bool {
    return routeFor(method) == .runtime;
}

/// Routes one owned frame. Ownership passes to a queue or worker when the frame
/// is scheduled; otherwise it is freed here after handling.
fn dispatchFrame(server: anytype, io: std.Io, allocator: std.mem.Allocator, frame: []const u8) !void {
    var owned = true;
    defer if (owned) allocator.free(frame);
    const parsed = jsonrpc.parseMessage(allocator, frame) catch return server.handleMessage(io, allocator, frame);
    defer parsed.deinit();
    const d = &server.dispatch;
    switch (parsed.message) {
        .response, .error_response => routeResponse(server, io, parsed.message, frame),
        .notification => |notification| try server.handleNotification(io, notification, frame),
        .request => |request| switch (requestRoute(request)) {
            .tool => switch (planTool(anyWorker(d), d.worker != null, d.tool_queue.items.len, freeSideSlot(d) != null, runsAlongside(server, parsed.message))) {
                .start => {
                    owned = false;
                    try startTool(server, io, allocator, frame);
                },
                .side => {
                    owned = false;
                    try startSideTool(server, io, allocator, frame, freeSideSlot(d).?);
                },
                .queue => {
                    try d.tool_queue.append(allocator, frame);
                    owned = false;
                },
            },
            .runtime => {
                if (anyWorker(d)) {
                    if (d.runtime_queue.items.len == 0) {
                        if (tryLockRuntime(server, io)) |guard| {
                            defer guard.release();
                            return server.handleMessage(io, allocator, frame);
                        }
                    }
                    try d.runtime_queue.append(allocator, frame);
                    owned = false;
                    return;
                }
                try server.handleMessage(io, allocator, frame);
            },
            .inline_request => try server.handleMessage(io, allocator, frame),
        },
    }
}

/// Delivers a client response to the worker waiting for it, or falls back to
/// the server's pending-request bookkeeping.
pub fn routeResponse(server: anytype, io: std.Io, message: jsonrpc.Message, frame: []const u8) void {
    switch (message) {
        .response => |response| if (!deliverResponse(server, io, response.id, frame)) server.handleResponse(response),
        .error_response => |err| {
            const delivered = if (err.id) |id| deliverResponse(server, io, id, frame) else false;
            if (!delivered) server.handleErrorResponse(io, err);
        },
        else => {},
    }
}

fn deliverResponse(server: anytype, io: std.Io, id: types.RequestId, frame: []const u8) bool {
    const int_id = switch (id) {
        .integer => |value| value,
        .string => return false,
    };
    if (!waiterExpects(server, int_id, channelOwner(server))) return false;
    // Copy outside the spin lock. A failed copy leaves the waiter's frame null
    // and it reports the reply unavailable; an unused copy is released below.
    var copy: ?[]const u8 = server.allocator.dupe(u8, frame) catch null;
    defer if (copy) |unused| server.allocator.free(unused);
    lockProtocol(server);
    defer unlockProtocol(server);
    const waiter = server.dispatch.waiter orelse return false;
    if (waiter.id != int_id or waiter.owner != channelOwner(server)) return false;
    waiter.frame = copy;
    copy = null;
    server.dispatch.waiter = null;
    waiter.event.set(io);
    return true;
}

fn waiterExpects(server: anytype, id: i64, owner: u64) bool {
    lockProtocol(server);
    defer unlockProtocol(server);
    const waiter = server.dispatch.waiter orelse return false;
    return waiter.id == id and waiter.owner == owner;
}

/// The client whose messages the calling thread handles: the HTTP session
/// uid of its call scope, or 0 (stdio and 2026-07-28 HTTP requests).
fn channelOwner(server: anytype) u64 {
    const scope = call_scope.current(server) orelse return 0;
    const session = scope.session orelse return 0;
    return session.uid;
}

/// Wakes a worker blocked on a client round trip so it re-checks cancellation
/// and transport state.
fn wakeWaiter(server: anytype, io: std.Io) void {
    lockProtocol(server);
    defer unlockProtocol(server);
    if (server.dispatch.waiter) |waiter| waiter.event.set(io);
}

/// Starts a scheduled tool-barrier frame (taking ownership): a cancellable
/// `tools/call` on a worker thread, anything else inline.
fn startTool(server: anytype, io: std.Io, allocator: std.mem.Allocator, frame: []const u8) !void {
    const wanted = wanted: {
        const parsed = jsonrpc.parseMessage(allocator, frame) catch break :wanted false;
        defer parsed.deinit();
        break :wanted wantsWorker(server, parsed.message);
    };
    if (!wanted) {
        defer allocator.free(frame);
        return server.handleMessage(io, allocator, frame);
    }
    server.dispatch.worker = spawnWorker(server, io, allocator, frame, false) catch |err| switch (err) {
        // Spawn failed: serve the call inline so it is still answered (just
        // not cancellable this time).
        error.SpawnFailed => {
            defer allocator.free(frame);
            return server.handleMessage(io, allocator, frame);
        },
        else => {
            allocator.free(frame);
            return err;
        },
    };
}

/// A free side-worker slot, or null at the cap.
fn freeSideSlot(d: *State) ?*?*Worker {
    for (&d.side_workers) |*slot| if (slot.* == null) return slot;
    return null;
}

/// Whether a call may run on a side worker: a servable `tools/call` (see
/// `servable`) for a registered tool whose derived `readOnlyHint` is true. Such
/// tools write nothing, run no command, project code, or backend (ZLS
/// included), and do not touch ZLS document state; their handlers still run
/// under the runtime lock, so they only overlap the main worker's blocking
/// sections.
fn runsAlongside(server: anytype, message: jsonrpc.Message) bool {
    if (server.dispatch.inbox == null) return false;
    const request = switch (message) {
        .request => |value| value,
        else => return false,
    };
    if (!servable(server, request)) return false;
    return readOnlyCall(server, request);
}

/// Whether `request` is a `tools/call` for a registered tool whose derived
/// `readOnlyHint` is true and that is not cancellable: it writes nothing and
/// runs no command, project code, or backend, so it never opens a blocking
/// section and may overlap a running command-backed call.
pub fn readOnlyCall(server: anytype, request: jsonrpc.Request) bool {
    if (!std.mem.eql(u8, request.method, "tools/call")) return false;
    const tool_name = mcp.tools.getString(request.params, "name") orelse return false;
    const tool = server.tools.get(tool_name) orelse return false;
    const annotations = tool.annotations orelse return false;
    return annotations.readOnlyHint and !tool.cancellable;
}

/// Starts a read-only call (taking ownership of `frame`) on a side worker in
/// `slot`; when no thread can be spawned the call waits in the queue instead.
fn startSideTool(server: anytype, io: std.Io, allocator: std.mem.Allocator, frame: []const u8, slot: *?*Worker) !void {
    const worker = spawnWorker(server, io, allocator, frame, true) catch |err| switch (err) {
        error.SpawnFailed => return server.dispatch.tool_queue.append(allocator, frame),
        else => {
            allocator.free(frame);
            return err;
        },
    };
    slot.* = worker;
}

/// Allocates a worker for an owned `tools/call` frame and starts its thread.
/// On error.SpawnFailed the frame stays owned by the caller.
fn spawnWorker(server: anytype, io: std.Io, allocator: std.mem.Allocator, frame: []const u8, side: bool) !*Worker {
    var parsed = try jsonrpc.parseMessage(allocator, frame);
    errdefer parsed.deinit();
    const worker = try allocator.create(Worker);
    errdefer allocator.destroy(worker);
    prepareWorker(worker, server, io, allocator, frame, parsed);
    worker.side = side;
    worker.thread = std.Thread.spawn(.{}, WorkerEntry(@TypeOf(server)).run, .{worker}) catch return error.SpawnFailed;
    return worker;
}

/// Fills `worker` for the request `parsed` (a parse of `frame`, which must be
/// a request): its id, the blocking hooks that release the runtime lock (and
/// the call scope's lock), and a progress reporter when the request carries a
/// progress token. `frame` and `parsed` stay owned by the caller and must
/// outlive the worker's use.
pub fn prepareWorker(worker: *Worker, server: anytype, io: std.Io, allocator: std.mem.Allocator, frame: []const u8, parsed: jsonrpc.ParsedMessage) void {
    const Entry = WorkerEntry(@TypeOf(server));
    worker.* = .{
        .server = @ptrCast(server),
        .io = io,
        .allocator = allocator,
        .inbox = server.dispatch.inbox,
        .frame = frame,
        .parsed = parsed,
        .request_id = correlation.RequestId.from(parsed.message.request.id),
    };
    worker.cancellation.blocking_hook = .{ .context = worker, .begin = Entry.begin, .end = Entry.end };
    if (progress_mod.tokenFromParams(parsed.message.request.params)) |token| {
        worker.progress = .{ .token = token, .started_ms = nowMs(io), .interval_ms = server.dispatch.progress_interval_ms };
        worker.cancellation.progress_hook = .{ .context = worker, .report = Entry.progress };
    }
}

/// Makes the calling thread run as `worker` (its request slots and token)
/// until the returned value's `restore`. The HTTP transport handles each
/// request on its connection thread this way.
pub fn adopt(worker: *Worker) Adoption {
    const saved: Adoption = .{ .previous = tls_worker };
    tls_worker = worker;
    return saved;
}

/// Restores the worker an `adopt` replaced.
pub const Adoption = struct {
    previous: ?*Worker,

    pub fn restore(self: Adoption) void {
        tls_worker = self.previous;
    }
};

/// A worker is used only for a cancellable `tools/call` that may run now
/// (see `servable`).
fn wantsWorker(server: anytype, message: jsonrpc.Message) bool {
    if (server.dispatch.inbox == null) return false;
    const request = switch (message) {
        .request => |value| value,
        else => return false,
    };
    if (!servable(server, request)) return false;
    if (!std.mem.eql(u8, request.method, "tools/call")) return false;
    const tool_name = mcp.tools.getString(request.params, "name") orelse return false;
    const tool = server.tools.get(tool_name) orelse return false;
    return tool.cancellable;
}

/// Whether a request may start tool work: after the legacy handshake, or at
/// any time when it carries the modern (2026-07-28) per-request `_meta`,
/// which needs no handshake. An invalid modern request still gets its error
/// from the handler on whichever thread runs it.
fn servable(server: anytype, request: jsonrpc.Request) bool {
    return server.state == .ready or era.declaresModern(request.params);
}

/// Thread entry points for a worker of a concrete `*Server` type.
fn WorkerEntry(comptime ServerPtr: type) type {
    return struct {
        fn serverOf(worker: *Worker) ServerPtr {
            return @ptrCast(@alignCast(worker.server));
        }

        fn run(worker: *Worker) void {
            tls_worker = worker;
            defer tls_worker = null;
            const server = serverOf(worker);
            server.handleMessage(worker.io, worker.allocator, worker.frame) catch {
                server.logError(worker.io, "Worker request handling failed");
            };
            const inbox = worker.inbox;
            worker.done.store(true, .release);
            if (inbox) |value| value.wake(worker.io);
        }

        fn begin(context: *anyopaque) void {
            const worker: *Worker = @ptrCast(@alignCast(context));
            beginBlocking(serverOf(worker), worker.io);
        }

        fn end(context: *anyopaque) void {
            const worker: *Worker = @ptrCast(@alignCast(context));
            endBlocking(serverOf(worker), worker.io);
        }

        /// Runs on the worker thread while its subprocess runs (the runtime
        /// lock is released then); sends through the serialized writer.
        fn progress(context: *anyopaque, sample: cancellation.ProgressSample) void {
            const worker: *Worker = @ptrCast(@alignCast(context));
            const reporter = if (worker.progress) |*value| value else return;
            var buffer: [192]u8 = undefined;
            const note = reporter.next(nowMs(worker.io), sample, &buffer) orelse return;
            serverOf(worker).sendProgress(worker.io, worker.allocator, reporter.token, note.progress, note.total, note.message) catch {};
        }
    };
}

fn finishWorker(server: anytype, allocator: std.mem.Allocator) void {
    const worker = server.dispatch.worker orelse return;
    worker.thread.join();
    server.dispatch.worker = null;
    destroyWorker(worker, allocator);
}

fn destroyWorker(worker: *Worker, allocator: std.mem.Allocator) void {
    worker.parsed.deinit();
    allocator.free(worker.frame);
    allocator.destroy(worker);
}

/// Loop teardown: a worker still running here means the loop failed, so ask it
/// to stop, then join it and release every queued frame.
fn stopAll(server: anytype, io: std.Io, allocator: std.mem.Allocator) void {
    const d = &server.dispatch;
    if (d.worker) |worker| worker.cancellation.request("MCP server message loop stopped");
    for (d.side_workers) |slot| if (slot) |worker| worker.cancellation.request("MCP server message loop stopped");
    wakeWaiter(server, io);
    if (d.worker != null) finishWorker(server, allocator);
    for (&d.side_workers) |*slot| {
        const worker = slot.* orelse continue;
        worker.thread.join();
        slot.* = null;
        destroyWorker(worker, allocator);
    }
    for (d.tool_queue.items) |frame| allocator.free(frame);
    d.tool_queue.deinit(allocator);
    d.tool_queue = .empty;
    for (d.runtime_queue.items) |frame| allocator.free(frame);
    d.runtime_queue.deinit(allocator);
    d.runtime_queue = .empty;
}

/// Applies `notifications/cancelled` to the running worker or drops a queued
/// call. Returns null when the target is neither (the caller classifies it).
/// Dispatcher thread only.
pub fn cancelTarget(server: anytype, io: std.Io, target: correlation.RequestId, reason: []const u8) ?CancelRoute {
    // Over HTTP a cancel reaches only the calls of the session that sent it.
    if (call_scope.current(server)) |scope| {
        const session = scope.session orelse return null;
        const route = session.cancelCall(io, target, reason) orelse return null;
        if (route == .running) wakeWaiter(server, io);
        return route;
    }
    const d = &server.dispatch;
    var running: [1 + max_side_workers]?*Worker = undefined;
    running[0] = d.worker;
    for (d.side_workers, 1..) |slot, index| running[index] = slot;
    for (running) |slot| {
        const worker = slot orelse continue;
        if (!worker.request_id.eql(target)) continue;
        // The response may already be on the wire before the worker
        // records completion; such a cancel arrived late.
        if (worker.answered.load(.acquire) or worker.done.load(.acquire)) return .answered;
        worker.cancellation.request(reason);
        wakeWaiter(server, io);
        return .running;
    }
    // A queued call has not started: drop it without a response, as the MCP
    // cancellation contract allows for requests the receiver never processed.
    const frame_allocator = d.frame_allocator orelse return null;
    for (d.tool_queue.items, 0..) |frame, index| {
        if (queuedRequestMatches(frame_allocator, frame, target)) {
            frame_allocator.free(d.tool_queue.orderedRemove(index));
            return .queued;
        }
    }
    return null;
}

/// Marks `worker` answered when `message` is the response to its own call.
/// Runs on the worker thread just before the frame is written.
pub fn noteResponse(worker: *Worker, message: jsonrpc.Message) void {
    const id = switch (message) {
        .response => |response| correlation.RequestId.from(response.id),
        .error_response => |err| correlation.RequestId.fromOptional(err.id),
        else => return,
    };
    if (id.eql(worker.request_id)) worker.answered.store(true, .release);
}

fn queuedRequestMatches(allocator: std.mem.Allocator, frame: []const u8, target: correlation.RequestId) bool {
    const parsed = jsonrpc.parseMessage(allocator, frame) catch return false;
    defer parsed.deinit();
    const request = switch (parsed.message) {
        .request => |value| value,
        else => return false,
    };
    return correlation.RequestId.from(request.id).eql(target);
}

/// Next inbound frame for a client round trip running on the dispatcher thread.
pub const PumpFrame = union(enum) {
    /// Owned frame; free with the allocator passed to `nextPumpFrame`.
    frame: []const u8,
    /// No frame before `timeout_ms`; check the deadline and try again.
    idle,
    /// The transport reported no message (one-shot HTTP transport).
    unavailable,
};

/// Reads the next frame for a dispatcher-thread round trip: from the inbox
/// while the stdio loop runs (bounded by `timeout_ms`), otherwise straight from
/// the transport. `error.EndOfStream` means no further frame can arrive.
pub fn nextPumpFrame(server: anytype, io: std.Io, allocator: std.mem.Allocator, timeout_ms: u64) mcp.transport.Transport.ReceiveError!PumpFrame {
    if (server.dispatch.inbox) |inbox| {
        return switch (inbox.popWait(io, timeout_ms)) {
            .frame => |frame| frame: {
                // Inbox frames belong to the loop allocator; hand the caller its own copy.
                defer inbox.allocator.free(frame);
                break :frame .{ .frame = try allocator.dupe(u8, frame) };
            },
            .closed => error.EndOfStream,
            .idle => .idle,
        };
    }
    const data = try server.transport.?.receive(io, allocator);
    return if (data) |frame| .{ .frame = frame } else .unavailable;
}

/// Registers `waiter` so the dispatcher routes the response with its id to it.
/// Call before sending the request so a fast reply cannot be missed. Returns
/// false, registering nothing, while another worker's round trip holds the
/// single slot (a side worker running next to the main one).
pub fn armWaiter(server: anytype, waiter: *Waiter) bool {
    waiter.owner = channelOwner(server);
    lockProtocol(server);
    defer unlockProtocol(server);
    if (server.dispatch.waiter != null) return false;
    server.dispatch.waiter = waiter;
    return true;
}

/// Unregisters `waiter` without waiting, releasing any response already delivered.
pub fn disarmWaiter(server: anytype, waiter: *Waiter) void {
    if (detachWaiter(server, waiter)) |frame| server.allocator.free(frame);
}

/// Unregisters `waiter` and takes the delivered response frame, if any. After
/// this the dispatcher can no longer deliver to it.
fn detachWaiter(server: anytype, waiter: *Waiter) ?[]const u8 {
    lockProtocol(server);
    defer unlockProtocol(server);
    if (server.dispatch.waiter == waiter) server.dispatch.waiter = null;
    const frame = waiter.frame;
    waiter.frame = null;
    return frame;
}

/// Waits (with the runtime lock released) until the dispatcher delivers the
/// response for `waiter`, the tool is cancelled, the transport closes, or
/// `timeout_ms` elapses.
pub fn awaitWaiter(server: anytype, io: std.Io, waiter: *Waiter, timeout_ms: u64) WaitOutcome {
    const worker = currentWorker(server);
    beginBlocking(server, io);
    defer endBlocking(server, io);
    const deadline = nowMs(io) +| timeout_ms;
    // The dispatcher sets the event on delivery, on a cancel, and on EOF;
    // bounded slices keep those responsive even if a wake were lost. A wake
    // with no response (a cancel aimed at another call) is not an answer.
    while (true) {
        if (waiter.event.isSet() and !wokenWithoutResponse(server, waiter)) break;
        if (waiterCancelled(worker) or transportClosed(server, io)) break;
        const now = nowMs(io);
        if (now >= deadline) break;
        waiter.event.waitTimeout(io, inbox_mod.timeoutFromMs(@min(deadline - now, 250))) catch {};
    }
    if (detachWaiter(server, waiter)) |frame| return .{ .frame = frame };
    if (waiterCancelled(worker)) return .cancelled;
    if (transportClosed(server, io)) return .closed;
    return .timeout;
}

/// Whether `waiter` was woken while still registered, so no response was
/// delivered to it (delivery unregisters the waiter before setting the
/// event, under the same lock); the event is then reset for the next wake.
fn wokenWithoutResponse(server: anytype, waiter: *Waiter) bool {
    lockProtocol(server);
    defer unlockProtocol(server);
    if (server.dispatch.waiter != waiter) return false;
    waiter.event.reset();
    return true;
}

fn waiterCancelled(worker: ?*Worker) bool {
    const value = worker orelse return false;
    return value.cancellation.token().isCancelled();
}

fn transportClosed(server: anytype, io: std.Io) bool {
    const inbox = server.dispatch.inbox orelse return false;
    return inbox.drained(io);
}

fn nowMs(io: std.Io) u64 {
    const ns = std.Io.Clock.now(.awake, io).nanoseconds;
    return std.math.cast(u64, @divTrunc(ns, std.time.ns_per_ms)) orelse 0;
}

/// Whether two allocator interfaces wrap the same instance.
pub fn sameAllocator(a: std.mem.Allocator, b: std.mem.Allocator) bool {
    return a.ptr == b.ptr and a.vtable == b.vtable;
}
