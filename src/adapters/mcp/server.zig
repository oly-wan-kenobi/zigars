//! First-party MCP server adapter for zigars.
//! Owns routing and zigars result lifetimes over the pinned upstream MCP dependency.

const std = @import("std");
const mcp = @import("mcp");

const jsonrpc = mcp.jsonrpc;
const protocol = mcp.protocol;
const types = mcp.types;
const transport_mod = mcp.transport;
const prompts_mod = mcp.prompts;
const resources_mod = mcp.resources;
const completion_ext = @import("server/completion.zig");
const http_runner = @import("server/http_runner.zig");
const json_helpers = @import("server/json_helpers.zig");
const mcp_result = @import("result.zig");
const pagination = @import("server/pagination.zig");
const protocol_client = @import("server/protocol_client.zig");
const resource_subscriptions = @import("server/resource_subscriptions.zig");
const tasks_ext = @import("server/tasks.zig");
const app_ports = @import("../../app/ports.zig");
const cancellation = @import("cancellation");
const correlation = @import("correlation.zig");
const tool_errors = @import("errors.zig");

/// Deinitializer for tool results whose payload storage is owned by request allocators.
pub const ToolResultDeinit = *const fn (allocator: std.mem.Allocator, result: mcp.tools.ToolResult) void;
/// Deinitializer for resource contents whose optional fields may allocate per request.
pub const ResourceContentDeinit = *const fn (allocator: std.mem.Allocator, content: mcp.resources.ResourceContent) void;
/// Deinitializer for prompt message slices produced by prompt handlers.
pub const PromptMessagesDeinit = *const fn (allocator: std.mem.Allocator, messages: []const mcp.prompts.PromptMessage) void;

/// Registered MCP tool metadata plus zigars callback and cleanup contract.
pub const Tool = struct {
    name: []const u8,
    description: ?[]const u8 = null,
    title: ?[]const u8 = null,
    inputSchema: ?types.InputSchema = null,
    outputSchema: ?types.OutputSchema = null,
    execution: ?types.ToolExecution = null,
    icons: ?[]const types.Icon = null,
    annotations: ?mcp.tools.ToolAnnotations = null,
    handler: *const fn (user_data: ?*anyopaque, server: *Server, io: std.Io, allocator: std.mem.Allocator, arguments: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult,
    deinit_result: ?ToolResultDeinit = null,
    user_data: ?*anyopaque = null,
    /// When set, `Server.deinit` frees the schema containers (property maps,
    /// enum arrays) and required-name slices with this allocator; schema
    /// strings stay borrowed. Leave null when the schemas are borrowed/static.
    schema_allocator: ?std.mem.Allocator = null,
    /// When true, a tools/call for this tool is dispatched on a worker thread so
    /// the message loop can read `notifications/cancelled` and cooperatively stop
    /// the in-flight work. Set for tools that spawn subprocesses or backends.
    cancellable: bool = false,
};

/// Callback for template-backed resource URIs that are resolved at read time.
pub const DynamicResourceHandler = *const fn (user_data: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator, uri: []const u8) mcp.resources.ResourceError!mcp.resources.ResourceContent;

/// Configuration for an MCP Server
pub const ServerConfig = struct {
    name: []const u8,
    version: []const u8,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    icons: ?[]const types.Icon = null,
    websiteUrl: ?[]const u8 = null,
    instructions: ?[]const u8 = null,
    trustManifestUri: ?[]const u8 = null,
};

/// MCP lifecycle state. Advances strictly forward: uninitialized -> initializing
/// (on `initialize`) -> ready (on `notifications/initialized`) -> shutting_down
/// -> stopped. Before `ready`, only `initialize` is accepted; the message loop
/// exits once the state reaches `shutting_down` or `stopped`.
pub const ServerState = enum {
    /// No successful `initialize` yet; every other method is rejected.
    uninitialized,
    /// `initialize` handled, awaiting the `notifications/initialized` ack.
    initializing,
    /// Handshake complete; the full method surface is live.
    ready,
    /// `shutdown` received or the transport closed; the loop is winding down.
    shutting_down,
    /// Message loop has exited; no further messages are processed.
    stopped,
};

/// Minimal lock-guarded allocator wrapper. The message loop and a tools/call
/// worker thread allocate from the same parent allocator concurrently; this
/// serializes those calls. This Zig std has no ThreadSafeAllocator wrapper, and
/// `std.Io.Mutex.lock` needs an `io` the allocator vtable cannot supply, so a
/// small io-free spinlock guards the short allocation critical sections. The
/// production parent (`std.process.Init.gpa`) is itself thread-safe, so this is
/// defensive — it keeps the worker path correct under any parent allocator.
const ThreadSafeAllocator = struct {
    child_allocator: std.mem.Allocator,
    locked: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn allocator(self: *ThreadSafeAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn lock(self: *ThreadSafeAllocator) void {
        while (self.locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }

    fn unlock(self: *ThreadSafeAllocator) void {
        self.locked.store(false, .release);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *ThreadSafeAllocator = @ptrCast(@alignCast(ctx));
        self.lock();
        defer self.unlock();
        return self.child_allocator.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *ThreadSafeAllocator = @ptrCast(@alignCast(ctx));
        self.lock();
        defer self.unlock();
        return self.child_allocator.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *ThreadSafeAllocator = @ptrCast(@alignCast(ctx));
        self.lock();
        defer self.unlock();
        return self.child_allocator.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *ThreadSafeAllocator = @ptrCast(@alignCast(ctx));
        self.lock();
        defer self.unlock();
        self.child_allocator.rawFree(memory, alignment, ret_addr);
    }
};

/// MCP Server that handles client connections and routes requests
pub const Server = struct {
    allocator: std.mem.Allocator,
    config: ServerConfig,
    state: ServerState = .uninitialized,
    tools: std.StringArrayHashMapUnmanaged(Tool),
    resources: std.StringArrayHashMapUnmanaged(resources_mod.Resource),
    resource_content_deinits: std.StringHashMap(ResourceContentDeinit),
    resource_templates: std.StringArrayHashMapUnmanaged(resources_mod.ResourceTemplate),
    prompts: std.StringArrayHashMapUnmanaged(prompts_mod.Prompt),
    prompt_message_deinits: std.StringHashMap(PromptMessagesDeinit),
    dynamic_resource_handler: ?DynamicResourceHandler = null,
    dynamic_resource_deinit: ?ResourceContentDeinit = null,
    dynamic_resource_user_data: ?*anyopaque = null,
    task_state: ?tasks_ext.State = null,
    /// Sink that ingests client-declared roots into the runtime roots snapshot.
    /// Wired by `enableRootsSync`; null leaves the roots query inert.
    roots_sync: ?RootsSync = null,
    capabilities: types.ServerCapabilities = .{},
    client_info: ?types.Implementation = null,
    client_capabilities: ?types.ClientCapabilities = null,
    transport: ?transport_mod.Transport = null,
    stdio_transport: ?*transport_mod.StdioTransport = null,
    correlation_generator: correlation.Generator = .{},
    /// Correlation of the message being serialized right now; tags outbound audit
    /// records. Distinct from `active_request`, which tracks cancellation state.
    active_correlation: ?*const correlation.Context = null,
    /// Inbound request currently executing, carrying its cancellation token.
    active_request: ?ActiveRequest = null,
    /// True while a tools/call runs on a worker thread. Read by the protocol
    /// helper path so client round-trips (elicitation/sampling) fall back instead
    /// of reading the transport, which the message loop owns during that window.
    worker_active: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Re-entrancy guard for `refreshClientRoots`: prevents a
    /// `notifications/roots/list_changed` from nesting a second `roots/list`
    /// wait inside one already in flight on the serial transport.
    roots_refresh_in_flight: bool = false,
    /// Set by the message loop before spawning a worker so the worker's
    /// `handleRequest` adopts this main-loop-owned cancellation state (whose flip
    /// the loop controls) instead of a request-local one. Null on the inline path.
    worker_cancellation: ?*cancellation.State = null,
    /// Fixed-size ring of recently completed request ids. Lets a late
    /// `notifications/cancelled` be classified as `completed_late` rather than
    /// `unknown`; oldest entries are overwritten once full.
    completed_requests: [64]CompletedRequest = [_]CompletedRequest{.{}} ** 64,
    completed_request_count: u64 = 0,
    startup_started_ns: ?i128 = null,
    /// Guards the one-shot `first_initialize` startup-phase record so only the
    /// first `initialize` contributes a timing sample.
    first_initialize_recorded: bool = false,
    audit_sink: ?app_ports.AuditSink = null,
    observability: ?app_ports.ObservabilityRecorder = null,
    transport_name: []const u8 = "unknown",
    /// Monotonic id allocator for server-initiated (outbound) JSON-RPC requests,
    /// e.g. elicitation/sampling protocol helpers. Inbound request ids come from
    /// the client and are never assigned here.
    next_request_id: i64 = 1,
    /// Outbound requests awaiting a peer response, keyed by integer id. Cleared
    /// when the matching response/error arrives so late replies are ignored.
    pending_requests: std.AutoHashMap(i64, PendingRequest),
    /// Raw inbound client frames that arrived on the serial transport while the
    /// message loop was blocked awaiting a server→client protocol reply
    /// (elicitation/sampling/roots). Re-entrant dispatch during that wait is
    /// unsafe, so such frames are duped here and replayed by the message loop
    /// once the wait returns. Owned by `allocator`.
    deferred_requests: std.ArrayListUnmanaged([]u8),
    log_level: protocol.LogLevel = .info,
    /// Maximum accepted JSON-RPC POST body size for the built-in HTTP transport.
    pub const max_http_body_size: usize = http_runner.max_body_size;

    const Self = @This();

    /// White-box test accessors kept separate from the production request API.
    pub const TestAccess = struct {
        pub fn log(server: *Self, io: std.Io, message: []const u8) void {
            server.log(io, message);
        }

        pub fn logError(server: *Self, io: std.Io, message: []const u8) void {
            server.logError(io, message);
        }

        pub fn nextCorrelation(server: *Self, request_id: correlation.RequestId, method: []const u8, tool_name: ?[]const u8) correlation.Context {
            return server.nextCorrelation(request_id, method, tool_name);
        }

        pub fn handleCancellationNotification(server: *Self, io: std.Io, notification: jsonrpc.Notification, notification_correlation: *const correlation.Context) void {
            server.handleCancellationNotification(io, notification, notification_correlation);
        }

        pub fn rememberCompletedRequest(server: *Self, request_id: correlation.RequestId, method: []const u8) void {
            server.rememberCompletedRequest(request_id, method);
        }

        pub fn requestCanObserveCancellation(method: []const u8) bool {
            return isCancellableMethod(method);
        }

        /// Exposes the cancel-frame matcher so the worker-dispatch cancel path
        /// can be unit-tested without spawning a thread (threads in the test
        /// binary break ptrace-based coverage on Linux).
        pub fn cancelReasonFor(server: *Self, allocator: std.mem.Allocator, frame: []const u8, request_id: correlation.RequestId, reason_buf: []u8) ?usize {
            return server.cancelReasonFor(allocator, frame, request_id, reason_buf);
        }
    };

    /// Outbound request bookkeeping for responses from the peer.
    pub const PendingRequest = struct {
        method: []const u8,
        timestamp: i64,
    };

    /// Currently executing inbound JSON-RPC request.
    const ActiveRequest = struct {
        request_id: correlation.RequestId,
        method: []const u8,
        cancellable: bool,
        state: *cancellation.State,
    };

    /// Recently completed request id retained to classify late cancellation notifications.
    const CompletedRequest = struct {
        request_id: correlation.RequestId = .{},
        request_id_string: [128]u8 = [_]u8{0} ** 128,
        request_id_string_len: usize = 0,
        method: [64]u8 = [_]u8{0} ** 64,
        method_len: usize = 0,
    };

    /// Stable classifications for protocol-helper peer responses.
    pub const ProtocolResponseStatus = protocol_client.ResponseStatus;

    /// Classifies an elicitation/create response without mutating server state.
    pub fn classifyElicitationResponse(response: ?std.json.Value) ProtocolResponseStatus {
        return protocol_client.classifyElicitationResponse(response);
    }

    /// Classifies a sampling/createMessage response without mutating server state.
    pub fn classifySamplingResponse(response: ?std.json.Value) ProtocolResponseStatus {
        return protocol_client.classifySamplingResponse(response);
    }

    /// Classifies a roots/list response without mutating server state.
    pub fn classifyRootsResponse(response: ?std.json.Value) ProtocolResponseStatus {
        return protocol_client.classifyRootsResponse(response);
    }

    /// Initialize a new MCP Server
    pub fn init(allocator: std.mem.Allocator, config: ServerConfig) Self {
        // Capture all required dependencies up front so later calls can stay predictable.
        return .{
            .allocator = allocator,
            .config = config,
            .tools = .empty,
            .resources = .empty,
            .resource_content_deinits = .init(allocator),
            .resource_templates = .empty,
            .prompts = .empty,
            .prompt_message_deinits = .init(allocator),
            .pending_requests = .init(allocator),
            .deferred_requests = .empty,
        };
    }

    /// Clean up server resources
    pub fn deinit(self: *Self) void {
        // Only release owned state here to avoid invalidating borrowed data.
        if (self.stdio_transport) |stdio| {
            stdio.deinit(self.allocator);
            self.allocator.destroy(stdio);
            self.stdio_transport = null;
        }
        for (self.tools.values()) |tool| {
            const schema_allocator = tool.schema_allocator orelse continue;
            if (tool.inputSchema) |schema| deinitOwnedSchema(schema_allocator, schema);
            if (tool.outputSchema) |schema| deinitOwnedSchema(schema_allocator, schema);
        }
        self.tools.deinit(self.allocator);
        self.resources.deinit(self.allocator);
        self.resource_content_deinits.deinit();
        self.resource_templates.deinit(self.allocator);
        self.prompts.deinit(self.allocator);
        self.prompt_message_deinits.deinit();
        self.pending_requests.deinit();
        if (self.client_info) |ci| {
            self.allocator.free(ci.name);
            self.allocator.free(ci.version);
        }
        for (self.deferred_requests.items) |raw| self.allocator.free(raw);
        self.deferred_requests.deinit(self.allocator);
    }

    /// Frees the owned containers of a registered tool schema: nested property
    /// maps, enum arrays, and the required-name slice. Schema strings are
    /// borrowed manifest data and stay untouched.
    fn deinitOwnedSchema(allocator: std.mem.Allocator, schema: anytype) void {
        if (schema.properties) |properties| json_helpers.deinitBorrowedJsonContainers(allocator, properties);
        if (schema.required) |required| allocator.free(required);
    }

    /// Add a tool to the server
    pub fn addTool(self: *Self, tool: Tool) !void {
        try self.tools.put(self.allocator, tool.name, tool);
        self.capabilities.tools = .{ .listChanged = true };
    }

    /// Add a resource to the server
    pub fn addResource(self: *Self, resource: resources_mod.Resource) !void {
        try self.resources.put(self.allocator, resource.uri, resource);
        const subscribe = if (self.capabilities.resources) |cap| cap.subscribe else false;
        self.capabilities.resources = .{ .listChanged = true, .subscribe = subscribe };
    }

    /// Add a resource whose returned content follows a zigars-owned cleanup contract.
    pub fn addResourceWithDeinit(self: *Self, resource: resources_mod.Resource, deinit_content: ResourceContentDeinit) !void {
        try self.addResource(resource);
        errdefer _ = self.resources.orderedRemove(resource.uri);
        try self.resource_content_deinits.put(resource.uri, deinit_content);
    }

    /// Add a resource template to the server
    pub fn addResourceTemplate(self: *Self, template: resources_mod.ResourceTemplate) !void {
        try self.resource_templates.put(self.allocator, template.name, template);
        if (self.capabilities.resources == null) {
            self.capabilities.resources = .{ .listChanged = true };
        }
    }

    /// Add a prompt to the server
    pub fn addPrompt(self: *Self, prompt: prompts_mod.Prompt) !void {
        try self.prompts.put(self.allocator, prompt.name, prompt);
        self.capabilities.prompts = .{ .listChanged = true };
    }

    /// Add a prompt whose returned messages follow a zigars-owned cleanup contract.
    pub fn addPromptWithDeinit(self: *Self, prompt: prompts_mod.Prompt, deinit_messages: PromptMessagesDeinit) !void {
        try self.addPrompt(prompt);
        errdefer _ = self.prompts.orderedRemove(prompt.name);
        try self.prompt_message_deinits.put(prompt.name, deinit_messages);
    }

    /// Enable logging capability
    pub fn enableLogging(self: *Self) void {
        self.capabilities.logging = .{};
    }

    /// Enable completion capability
    pub fn enableCompletions(self: *Self) void {
        self.capabilities.completions = .{};
    }

    /// Enable resource subscription acknowledgement.
    pub fn enableResourceSubscriptions(self: *Self) void {
        const list_changed = if (self.capabilities.resources) |cap| cap.listChanged else false;
        self.capabilities.resources = .{ .listChanged = list_changed, .subscribe = true };
    }

    /// Enable task-augmented tools/call support backed by zigars runtime jobs.
    pub fn enableTasks(self: *Self, state: anytype) void {
        // Keep this logic centralized so callers observe one consistent behavior path.
        self.task_state = tasks_ext.State.init(state);
        self.capabilities.tasks = .{
            .list = .{},
            .cancel = .{},
            .requests = .{
                .tools = .{ .call = .{} },
            },
        };
    }

    /// Runtime-owned sink that ingests client-declared roots into the roots
    /// snapshot. Mirrors the `task_state` bridge: the backing state stays
    /// runtime-owned and is reached only through this duck-typed callback, so
    /// the adapter never imports the concrete infra state.
    pub const RootsSync = struct {
        ptr: *anyopaque,
        /// Workspace root passed through as the fallback when the client reports
        /// no roots; borrowed for the process lifetime.
        workspace_root: []const u8,
        sync_fn: *const fn (*anyopaque, workspace_root: []const u8, roots_text: []const u8) void,

        /// Wraps a runtime roots store exposing `syncRoots(workspace_root, text, apply)`.
        pub fn init(backing: anytype, workspace_root: []const u8) RootsSync {
            const BackingPtr = @TypeOf(backing);
            return .{
                .ptr = backing,
                .workspace_root = workspace_root,
                .sync_fn = struct {
                    /// Bridges the typed runtime call into the type-erased callback.
                    fn call(ptr: *anyopaque, root: []const u8, text: []const u8) void {
                        const state: BackingPtr = @ptrCast(@alignCast(ptr));
                        state.syncRoots(root, text, true);
                    }
                }.call,
            };
        }

        /// Replaces the runtime roots snapshot with the supplied newline-joined text.
        fn sync(self: RootsSync, roots_text: []const u8) void {
            self.sync_fn(self.ptr, self.workspace_root, roots_text);
        }
    };

    /// Wires the runtime roots store so `roots/list` results can be ingested.
    /// Without this, `refreshClientRoots` is inert even when the client supports
    /// roots. `workspace_root` is the configured `--workspace` path used as the
    /// fallback when the client reports no roots.
    pub fn enableRootsSync(self: *Self, state: anytype, workspace_root: []const u8) void {
        self.roots_sync = RootsSync.init(state, workspace_root);
    }

    /// Register a fallback resource handler for template-backed dynamic URIs.
    pub fn setDynamicResourceHandler(self: *Self, handler: DynamicResourceHandler, user_data: ?*anyopaque, deinit_content: ?ResourceContentDeinit) void {
        self.dynamic_resource_handler = handler;
        self.dynamic_resource_user_data = user_data;
        self.dynamic_resource_deinit = deinit_content;
    }

    /// Attaches an opt-in audit sink; server stdout remains reserved for JSON-RPC.
    pub fn setAuditSink(self: *Self, sink: app_ports.AuditSink) void {
        self.audit_sink = sink;
    }

    /// Attaches the observability recorder port for adapter-level events.
    pub fn setObservability(self: *Self, recorder: app_ports.ObservabilityRecorder) void {
        self.observability = recorder;
    }

    /// Carries the monotonic bootstrap start time for startup timing records.
    pub fn setStartupStart(self: *Self, started_ns: i128) void {
        self.startup_started_ns = started_ns;
    }

    /// Returns the active cooperative cancellation token, if the current request is cancellable.
    pub fn currentCancellationToken(self: *Self) ?app_ports.CancellationToken {
        const active = self.active_request orelse return null;
        if (!active.cancellable) return null;
        return active.state.token();
    }

    /// Options for running the server
    pub const HttpRunConfig = http_runner.RunConfig;

    /// Transport choices supported by the standalone server loop.
    pub const RunOptions = union(enum) {
        stdio: void,
        http: HttpRunConfig,
    };

    /// Run the server with the specified transport
    pub fn run(self: *Self, io: std.Io, allocator: std.mem.Allocator, options: RunOptions) !void {
        // Keep this logic centralized so callers observe one consistent behavior path.
        switch (options) {
            .stdio => {
                self.log(io, "Server listening on STDIO");
                const bind_started_ns = monotonicNowNs(io);
                const stdio = try allocator.create(transport_mod.StdioTransport);
                stdio.* = .{};
                self.stdio_transport = stdio;
                self.transport = stdio.transport();
                self.transport_name = "stdio";
                self.recordStartupPhaseRange("transport_bind", bind_started_ns, monotonicNowNs(io));
                try self.messageLoop(io, allocator);
            },
            .http => |config| {
                try http_runner.serve(self, io, allocator, config);
            },
        }
    }

    /// Run the server with a custom transport
    pub fn runWithTransport(self: *Self, io: std.Io, allocator: std.mem.Allocator, t: transport_mod.Transport) !void {
        self.transport = t;
        self.transport_name = "custom";
        try self.messageLoop(io, allocator);
    }

    /// Main message processing loop
    fn messageLoop(self: *Self, io: std.Io, base_allocator: std.mem.Allocator) !void {
        // A cancellable tools/call runs on a worker thread while this loop keeps
        // reading the transport. Both threads then allocate, so wrap the request
        // allocator in a thread-safe one. The wrapper is a thin per-allocation
        // mutex over the parent; the inline (no-worker) path is unaffected.
        var thread_safe = ThreadSafeAllocator{ .child_allocator = base_allocator };
        const allocator = thread_safe.allocator();
        while (self.state != .stopped and self.state != .shutting_down) {
            const message_data = self.transport.?.receive(io, allocator) catch |err| {
                switch (err) {
                    // EndOfStream is the clean client shutdown. ReadError and
                    // ConnectionClosed mean the stream is unusable — Zig 0.16
                    // surfaces a closed stdin as a read error through the
                    // upstream transport — so retrying would spin hot without
                    // ever yielding another message.
                    error.EndOfStream, error.ReadError, error.ConnectionClosed => {
                        self.state = .shutting_down;
                        break;
                    },
                    else => {
                        self.logError(io, "Transport receive error");
                        continue;
                    },
                }
            };

            if (message_data) |data| {
                defer allocator.free(data);
                try self.dispatchFrame(io, allocator, data);
            }
            // Replay any inbound frames buffered while a dispatch was blocked on
            // a server→client protocol reply. Dispatching a buffered frame may
            // buffer further frames, so drain until stable.
            try self.drainDeferredRequests(io, allocator);
        }

        self.state = .stopped;
    }

    /// Replays inbound frames buffered while the server was blocked awaiting a
    /// server→client protocol reply. Each frame is dispatched through the normal
    /// path (which may itself buffer further frames), preserving client-visible
    /// request ordering. No-op when nothing was buffered.
    fn drainDeferredRequests(self: *Self, io: std.Io, allocator: std.mem.Allocator) !void {
        // Index-based drain avoids the O(n^2) shift of orderedRemove(0). Dispatching
        // a frame may append more to the tail, so we walk by index. On any dispatch
        // error we free the remaining buffered frames (no leak) and propagate.
        var i: usize = 0;
        while (i < self.deferred_requests.items.len) {
            // Once a drained frame (e.g. `shutdown`) moves us into a terminal
            // lifecycle state, stop dispatching further buffered requests: the
            // MCP spec only allows initialized/cancelled/exit after shutdown.
            // Remaining buffered frames are released by Server.deinit.
            if (self.state == .shutting_down or self.state == .stopped) break;
            const raw = self.deferred_requests.items[i];
            self.dispatchFrame(io, allocator, raw) catch |err| {
                self.allocator.free(raw);
                for (self.deferred_requests.items[i + 1 ..]) |remaining| self.allocator.free(remaining);
                self.deferred_requests.clearRetainingCapacity();
                return err;
            };
            self.allocator.free(raw);
            i += 1;
        }
        self.deferred_requests.clearRetainingCapacity();
    }

    /// State shared with a tools/call worker thread. Lives on the dispatching
    /// loop frame, which joins the worker before the frame returns, so all
    /// borrowed fields outlive the thread.
    const WorkerContext = struct {
        server: *Self,
        io: std.Io,
        allocator: std.mem.Allocator,
        data: []const u8,
        done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    };

    /// Worker-thread entry point: handles the request and signals completion.
    fn runWorker(ctx: *WorkerContext) void {
        ctx.server.handleMessage(ctx.io, ctx.allocator, ctx.data) catch {
            ctx.server.logError(ctx.io, "Worker request handling failed");
        };
        ctx.done.store(true, .release);
    }

    /// Routes one received frame. A tools/call for a cancellable tool runs on a
    /// worker thread (so this loop can keep reading the transport and honor a
    /// notifications/cancelled); every other frame is handled inline.
    fn dispatchFrame(self: *Self, io: std.Io, allocator: std.mem.Allocator, data: []const u8) !void {
        if (self.transport != null and !self.worker_active.load(.acquire)) {
            if (jsonrpc.parseMessage(allocator, data)) |parsed| {
                defer parsed.deinit();
                if (parsed.message == .request) {
                    const request = parsed.message.request;
                    if (std.mem.eql(u8, request.method, "tools/call")) {
                        if (mcp.tools.getString(request.params, "name")) |tool_name| {
                            if (self.tools.get(tool_name)) |tool| {
                                if (tool.cancellable) {
                                    // request_id borrows from `parsed`, which stays
                                    // alive (defer below) for the whole dispatch.
                                    const request_id = correlation.RequestId.from(request.id);
                                    return self.dispatchCancellable(io, allocator, data, request_id);
                                }
                            }
                        }
                    }
                }
            } else |_| {}
        }
        try self.handleMessage(io, allocator, data);
    }

    /// Runs a cancellable tools/call on a worker thread while this loop thread
    /// keeps reading the transport. A matching notifications/cancelled flips the
    /// shared cancellation state (cooperatively stopping subprocess work); any
    /// other frame is buffered and processed after the worker joins, preserving
    /// serial request ordering. The worker is the sole transport writer and this
    /// loop the sole reader for the duration, so no output lock is needed.
    fn dispatchCancellable(self: *Self, io: std.Io, allocator: std.mem.Allocator, data: []const u8, request_id: correlation.RequestId) !void {
        // The worker re-parses its own stable copy of the frame; the loop's `data`
        // is never shared with the worker.
        const worker_data = try allocator.dupe(u8, data);
        defer allocator.free(worker_data);

        var state: cancellation.State = .{};
        self.worker_cancellation = &state;
        self.worker_active.store(true, .release);

        var ctx: WorkerContext = .{ .server = self, .io = io, .allocator = allocator, .data = worker_data };
        var thread = std.Thread.spawn(.{}, runWorker, .{&ctx}) catch {
            // Spawn failed: serve the request inline so it is still answered
            // (just not cancellable this time).
            self.worker_active.store(false, .release);
            self.worker_cancellation = null;
            try self.handleMessage(io, allocator, data);
            return;
        };

        // While the cancellable tool runs on a worker thread, this loop stays the
        // sole transport reader. Each received frame is caller-owned (the
        // transport returns owned memory): a cancel-match is read and freed
        // immediately; any other frame is buffered for post-worker dispatch and
        // freed after that dispatch below. Only worker_data (this function's own
        // dupe) is freed above.
        var buffer: std.ArrayList([]const u8) = .empty;
        defer buffer.deinit(allocator);
        var reason_buf: [160]u8 = undefined;
        var cancelled = false;

        while (!ctx.done.load(.acquire)) {
            const message_data = self.transport.?.receive(io, allocator) catch |err| switch (err) {
                // Transport gone: stop reading, but still let the worker finish.
                error.EndOfStream, error.ReadError, error.ConnectionClosed => break,
                else => continue,
            };
            const frame = message_data orelse continue;
            if (self.cancelReasonFor(allocator, frame, request_id, &reason_buf)) |reason_len| {
                state.request(reason_buf[0..reason_len]);
                cancelled = true;
                allocator.free(frame);
            } else {
                buffer.append(allocator, frame) catch {
                    // OOM buffering: free the orphaned frame so it does not leak;
                    // the client request is dropped (logged) rather than hung.
                    allocator.free(frame);
                    self.logError(io, "Buffered frame dropped on allocation failure");
                };
            }
        }

        thread.join();
        // The worker has stopped; clear the worker markers before draining so a
        // buffered cancellable call can itself re-dispatch on a fresh worker.
        self.worker_active.store(false, .release);
        self.worker_cancellation = null;

        // Record the cancellation only now that the worker has stopped touching
        // observability state, avoiding a concurrent-write race on it.
        if (cancelled) self.recordCancellationEvent("requested_active", request_id, "tools/call");

        // Drain buffered frames in arrival order. They run inline via
        // handleMessage (a buffered cancellable call is therefore not itself
        // cancellable — an acceptable edge case, since buffering only happens
        // when a client sends frames while a prior worker is still running).
        // Each frame is owned by `buffer`; free it once dispatched.
        for (buffer.items) |frame| {
            self.handleMessage(io, allocator, frame) catch self.logError(io, "Buffered frame handling failed");
            allocator.free(frame);
        }
    }

    /// Returns the reason length written into `reason_buf` when `frame` is a
    /// notifications/cancelled targeting `request_id`; null otherwise. The reason
    /// is copied out before the transient parse is freed.
    fn cancelReasonFor(self: *Self, allocator: std.mem.Allocator, frame: []const u8, request_id: correlation.RequestId, reason_buf: []u8) ?usize {
        _ = self;
        const parsed = jsonrpc.parseMessage(allocator, frame) catch return null;
        defer parsed.deinit();
        const notification = switch (parsed.message) {
            .notification => |n| n,
            else => return null,
        };
        if (!std.mem.eql(u8, notification.method, "notifications/cancelled")) return null;
        const target = cancellationTargetId(notification.params) orelse return null;
        if (!requestIdEqual(target, request_id)) return null;
        const reason = cancellationReason(notification.params) orelse "client requested cancellation";
        const copy_len = @min(reason.len, reason_buf.len);
        @memcpy(reason_buf[0..copy_len], reason[0..copy_len]);
        return copy_len;
    }

    /// Parses one framed JSON-RPC message and routes it by kind. A parse failure
    /// is answered with a JSON-RPC parse error (and audited) rather than crashing
    /// the loop, since the transport may still carry further valid frames.
    pub fn handleMessage(self: *Self, io: std.Io, allocator: std.mem.Allocator, data: []const u8) !void {
        // Translate internal outcomes into protocol-facing responses without leaking internal details.
        const parsed_message = jsonrpc.parseMessage(allocator, data) catch {
            var parse_correlation = self.nextCorrelation(correlation.RequestId.absent(), "jsonrpc/parse", null);
            self.logWithCorrelation(io, &parse_correlation, "JSON-RPC parse error");
            self.appendAudit(allocator, .{
                .event = "parse_error",
                .direction = "inbound",
                .transport = self.transport_name,
                .mcp_method = "jsonrpc/parse",
                .payload = data,
                .is_error = true,
            });
            const error_response = jsonrpc.createParseError(null);
            try self.sendResponse(io, allocator, .{ .error_response = error_response });
            return;
        };
        defer parsed_message.deinit();

        switch (parsed_message.message) {
            .request => |req| try self.handleRequest(io, allocator, req, data),
            .notification => |notif| try self.handleNotification(io, notif, data),
            .response => |resp| self.handleResponse(resp),
            .error_response => |err| self.handleErrorResponse(io, err),
        }
    }

    /// Routes one inbound JSON-RPC request to its method handler.
    ///
    /// Establishes per-request bookkeeping for the duration of the call:
    /// correlation context, an `active_request` cancellation slot, observability
    /// timing, and a completed-request ring entry. Enforces the lifecycle gate —
    /// before the handshake completes only `initialize` is accepted, and a second
    /// `initialize` is rejected — and answers an unknown method with
    /// method-not-found. `raw_payload` is the original frame bytes, forwarded to
    /// the audit sink only.
    pub fn handleRequest(self: *Self, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request, raw_payload: ?[]const u8) !void {
        const started_ns = monotonicNowNs(io);
        var request_correlation = self.nextCorrelation(correlation.RequestId.from(request.id), request.method, null);
        const previous_correlation = self.active_correlation;
        self.active_correlation = &request_correlation;
        defer self.active_correlation = previous_correlation;

        // On the worker path the message loop pre-owns the cancellation state and
        // controls its flip; adopt it so the cooperative poll observes a cancel.
        // Inline requests use a request-local state and are not cancellable.
        var cancellation_state: cancellation.State = .{};
        const state_ptr = self.worker_cancellation orelse &cancellation_state;
        const previous_active = self.active_request;
        self.active_request = .{
            .request_id = request_correlation.request_id,
            .method = request.method,
            .cancellable = self.worker_cancellation != null,
            .state = state_ptr,
        };
        defer self.active_request = previous_active;

        var request_is_error = false;
        defer {
            const ended_ns = monotonicNowNs(io);
            self.rememberCompletedRequest(request_correlation.request_id, request.method);
            if (self.observability) |recorder| {
                recorder.recordMcpRequest(request.method, elapsedMs(started_ns, ended_ns), request_is_error);
            }
            if (std.mem.eql(u8, request.method, "initialize") and !self.first_initialize_recorded) {
                self.first_initialize_recorded = true;
                self.recordStartupPhaseRange("first_initialize", started_ns, ended_ns);
            }
        }
        // Declared after the recording defer so it runs first (defers unwind
        // LIFO): an error return flips the flag before the metrics defer reads it,
        // marking the request failed for observability.
        errdefer request_is_error = true;

        self.appendAudit(allocator, .{
            .event = "request",
            .direction = "inbound",
            .transport = self.transport_name,
            .mcp_method = request.method,
            .mcp_request_id_type = request_correlation.request_id.typeName(),
            .mcp_request_id_value = request_correlation.request_id.valueString(),
            .correlation = auditCorrelation(&request_correlation),
            .tool_name = request_correlation.tool_name,
            .payload = raw_payload,
        });
        self.logWithCorrelation(io, &request_correlation, "Received request");

        if (self.state == .uninitialized and !std.mem.eql(u8, request.method, "initialize")) {
            self.logWithCorrelation(io, &request_correlation, "Server not initialized");
            request_is_error = true;
            const error_response = jsonrpc.createErrorResponse(
                request.id,
                jsonrpc.ErrorCode.SERVER_NOT_INITIALIZED,
                "Server not initialized",
                null,
            );
            try self.sendResponse(io, allocator, .{ .error_response = error_response });
            return;
        }

        if (std.mem.eql(u8, request.method, "initialize")) {
            if (self.state != .uninitialized) {
                self.logWithCorrelation(io, &request_correlation, "Server already initialized");
                request_is_error = true;
                const error_response = jsonrpc.createErrorResponse(
                    request.id,
                    jsonrpc.ErrorCode.INVALID_REQUEST,
                    "Server already initialized",
                    null,
                );
                try self.sendResponse(io, allocator, .{ .error_response = error_response });
                return;
            }
            try self.handleInitialize(io, allocator, request);
        } else if (std.mem.eql(u8, request.method, "shutdown")) {
            try self.handleShutdown(io, allocator, request);
        } else if (std.mem.eql(u8, request.method, "ping")) {
            try self.handlePing(io, allocator, request);
        } else if (std.mem.eql(u8, request.method, "tools/list")) {
            try self.handleToolsList(io, allocator, request);
        } else if (std.mem.eql(u8, request.method, "tools/call")) {
            try self.handleToolsCall(io, allocator, request, &request_correlation);
        } else if (std.mem.eql(u8, request.method, "resources/list")) {
            try self.handleResourcesList(io, allocator, request);
        } else if (std.mem.eql(u8, request.method, "resources/read")) {
            try self.handleResourcesRead(io, allocator, request);
        } else if (std.mem.eql(u8, request.method, "resources/templates/list")) {
            try self.handleResourceTemplatesList(io, allocator, request);
        } else if (std.mem.eql(u8, request.method, "resources/subscribe")) {
            try resource_subscriptions.handleSubscribe(self, io, allocator, request);
        } else if (std.mem.eql(u8, request.method, "resources/unsubscribe")) {
            try resource_subscriptions.handleUnsubscribe(self, io, allocator, request);
        } else if (std.mem.eql(u8, request.method, "prompts/list")) {
            try self.handlePromptsList(io, allocator, request);
        } else if (std.mem.eql(u8, request.method, "prompts/get")) {
            try self.handlePromptsGet(io, allocator, request);
        } else if (std.mem.eql(u8, request.method, "logging/setLevel")) {
            try self.handleSetLogLevel(io, allocator, request);
        } else if (std.mem.eql(u8, request.method, "completion/complete")) {
            try completion_ext.handle(self, io, allocator, request);
        } else if (std.mem.eql(u8, request.method, "tasks/get")) {
            try tasks_ext.handleGet(self, io, allocator, request);
        } else if (std.mem.eql(u8, request.method, "tasks/result")) {
            try tasks_ext.handleResult(self, io, allocator, request);
        } else if (std.mem.eql(u8, request.method, "tasks/list")) {
            try tasks_ext.handleList(self, io, allocator, request);
        } else if (std.mem.eql(u8, request.method, "tasks/cancel")) {
            try tasks_ext.handleCancel(self, io, allocator, request);
        } else {
            self.logWithCorrelation(io, &request_correlation, "Method not found");
            request_is_error = true;
            const error_response = jsonrpc.createMethodNotFound(request.id, request.method);
            try self.sendResponse(io, allocator, .{ .error_response = error_response });
        }
    }

    /// Handles the initialize request and sends the JSON-RPC response or error.
    fn handleInitialize(self: *Self, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request) !void {
        self.state = .initializing;
        var response_arena = std.heap.ArenaAllocator.init(allocator);
        defer response_arena.deinit();
        const response_allocator = response_arena.allocator();

        if (request.params) |params| {
            if (params == .object) {
                const obj = params.object;

                if (obj.get("clientInfo")) |client_info_val| {
                    if (client_info_val == .object) {
                        const ci = client_info_val.object;
                        // `request.params` is freed when `handleMessage` returns,
                        // so the borrowed name/version strings must be copied into
                        // the server-owned allocator before being stored; otherwise
                        // `self.client_info` would dangle for the server's lifetime.
                        const name_src = if (ci.get("name")) |n| if (n == .string) n.string else "unknown" else "unknown";
                        const version_src = if (ci.get("version")) |v| if (v == .string) v.string else "0.0.0" else "0.0.0";
                        const name_owned = try self.allocator.dupe(u8, name_src);
                        const version_owned = self.allocator.dupe(u8, version_src) catch {
                            self.allocator.free(name_owned);
                            return error.OutOfMemory;
                        };
                        if (self.client_info) |prev| {
                            self.allocator.free(prev.name);
                            self.allocator.free(prev.version);
                        }
                        self.client_info = .{ .name = name_owned, .version = version_owned };
                    }
                }
                if (obj.get("capabilities")) |capabilities_val| {
                    self.client_capabilities = parseClientCapabilities(capabilities_val);
                }
            }
        }

        // use client's requested version if supported
        var negotiated_version: []const u8 = protocol.VERSION;
        if (request.params) |params| {
            if (params == .object) {
                if (params.object.get("protocolVersion")) |pv| {
                    if (pv == .string) {
                        for (protocol.SUPPORTED_VERSIONS) |sv| {
                            if (std.mem.eql(u8, pv.string, sv)) {
                                negotiated_version = sv;
                                break;
                            }
                        }
                    }
                }
            }
        }

        var result: std.json.ObjectMap = .empty;

        try result.put(response_allocator, "protocolVersion", .{ .string = negotiated_version });

        var caps: std.json.ObjectMap = .empty;
        if (self.capabilities.tools) |t| {
            var tools_cap: std.json.ObjectMap = .empty;
            try tools_cap.put(response_allocator, "listChanged", .{ .bool = t.listChanged });
            try caps.put(response_allocator, "tools", .{ .object = tools_cap });
        }
        if (self.capabilities.resources) |r| {
            var res_cap: std.json.ObjectMap = .empty;
            try res_cap.put(response_allocator, "listChanged", .{ .bool = r.listChanged });
            try res_cap.put(response_allocator, "subscribe", .{ .bool = r.subscribe });
            try caps.put(response_allocator, "resources", .{ .object = res_cap });
        }
        if (self.capabilities.prompts) |p| {
            var prompts_cap: std.json.ObjectMap = .empty;
            try prompts_cap.put(response_allocator, "listChanged", .{ .bool = p.listChanged });
            try caps.put(response_allocator, "prompts", .{ .object = prompts_cap });
        }
        if (self.capabilities.logging != null) {
            try caps.put(response_allocator, "logging", .{ .object = .empty });
        }
        if (self.capabilities.completions != null) {
            try caps.put(response_allocator, "completions", .{ .object = .empty });
        }
        if (self.capabilities.tasks) |tasks| {
            var tasks_cap: std.json.ObjectMap = .empty;
            if (tasks.list != null) try tasks_cap.put(response_allocator, "list", .{ .object = .empty });
            if (tasks.cancel != null) try tasks_cap.put(response_allocator, "cancel", .{ .object = .empty });
            if (tasks.requests) |requests| {
                var requests_obj: std.json.ObjectMap = .empty;
                if (requests.tools) |tools| {
                    var tools_obj: std.json.ObjectMap = .empty;
                    if (tools.call != null) try tools_obj.put(response_allocator, "call", .{ .object = .empty });
                    // Touch the map so the optimizer keeps the (possibly empty)
                    // nested object materialized; it must serialize as `{}` to
                    // advertise the tasks/requests capability shape.
                    std.mem.doNotOptimizeAway(tools_obj.count());
                    try requests_obj.put(response_allocator, "tools", .{ .object = tools_obj });
                }
                std.mem.doNotOptimizeAway(requests_obj.count());
                try tasks_cap.put(response_allocator, "requests", .{ .object = requests_obj });
            }
            try caps.put(response_allocator, "tasks", .{ .object = tasks_cap });
        }
        try result.put(response_allocator, "capabilities", .{ .object = caps });

        var server_info: std.json.ObjectMap = .empty;
        try server_info.put(response_allocator, "name", .{ .string = self.config.name });
        try server_info.put(response_allocator, "version", .{ .string = self.config.version });
        if (self.config.title) |t| {
            try server_info.put(response_allocator, "title", .{ .string = t });
        }
        if (self.config.description) |d| {
            try server_info.put(response_allocator, "description", .{ .string = d });
        }
        if (self.config.websiteUrl) |u| {
            try server_info.put(response_allocator, "websiteUrl", .{ .string = u });
        }
        try result.put(response_allocator, "serverInfo", .{ .object = server_info });

        if (self.config.instructions) |inst| {
            try result.put(response_allocator, "instructions", .{ .string = inst });
        }
        if (self.config.trustManifestUri) |uri| {
            var trust_manifest: std.json.ObjectMap = .empty;
            try trust_manifest.put(response_allocator, "uri", .{ .string = uri });
            try trust_manifest.put(response_allocator, "mimeType", .{ .string = "application/json" });

            var zigars: std.json.ObjectMap = .empty;
            try zigars.put(response_allocator, "trust_manifest", .{ .object = trust_manifest });
            try result.put(response_allocator, "zigars", .{ .object = zigars });
        }

        const response = jsonrpc.createResponse(request.id, .{ .object = result });
        try self.sendResponse(io, allocator, .{ .response = response });
    }

    /// Handles the shutdown request and sends the JSON-RPC response or error.
    fn handleShutdown(self: *Self, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request) !void {
        self.state = .shutting_down;
        const result: std.json.ObjectMap = .empty;
        const response = jsonrpc.createResponse(request.id, .{ .object = result });
        try self.sendResponse(io, allocator, .{ .response = response });
    }

    /// Handles the ping request and sends the JSON-RPC response or error.
    fn handlePing(self: *Self, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request) !void {
        var result: std.json.ObjectMap = .empty;
        defer result.deinit(allocator);

        const response = jsonrpc.createResponse(request.id, .{ .object = result });
        try self.sendResponse(io, allocator, .{ .response = response });
    }

    /// Handles the tools list request and sends the JSON-RPC response or error.
    fn handleToolsList(self: *Self, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request) !void {
        // Translate internal outcomes into protocol-facing responses without leaking internal details.
        var response_arena = std.heap.ArenaAllocator.init(allocator);
        defer response_arena.deinit();
        const response_allocator = response_arena.allocator();
        const page = pagination.fromParams(request.params) catch return self.sendInvalidParams(io, allocator, request.id, pagination.invalid_cursor_message);

        var tools_array: std.json.Array = .init(response_allocator);

        var iter = self.tools.iterator();
        var index: usize = 0;
        while (iter.next()) |entry| : (index += 1) {
            if (!pagination.shouldIncludeIndex(page, index)) continue;
            const tool = entry.value_ptr.*;
            var tool_obj: std.json.ObjectMap = .empty;
            try tool_obj.put(response_allocator, "name", .{ .string = tool.name });
            if (tool.description) |desc| {
                try tool_obj.put(response_allocator, "description", .{ .string = desc });
            }
            if (tool.title) |t| {
                try tool_obj.put(response_allocator, "title", .{ .string = t });
            }

            var input_schema: std.json.ObjectMap = .empty;
            if (tool.inputSchema) |schema| {
                try input_schema.put(response_allocator, "type", .{ .string = schema.type });

                if (schema.@"$schema") |s| try input_schema.put(response_allocator, "$schema", .{ .string = s });
                if (schema.description) |d| try input_schema.put(response_allocator, "description", .{ .string = d });
                if (schema.properties) |p| try input_schema.put(response_allocator, "properties", p);

                if (schema.required) |req| {
                    var arr: std.json.Array = .init(response_allocator);
                    for (req) |name| try arr.append(.{ .string = name });
                    try input_schema.put(response_allocator, "required", .{ .array = arr });
                }
            } else {
                try input_schema.put(response_allocator, "type", .{ .string = "object" });
            }
            try tool_obj.put(response_allocator, "inputSchema", .{ .object = input_schema });

            if (tool.outputSchema) |schema| {
                var output_schema: std.json.ObjectMap = .empty;
                try output_schema.put(response_allocator, "type", .{ .string = schema.type });
                if (schema.@"$schema") |s| try output_schema.put(response_allocator, "$schema", .{ .string = s });
                if (schema.properties) |p| try output_schema.put(response_allocator, "properties", p);
                if (schema.required) |req| {
                    var arr: std.json.Array = .init(response_allocator);
                    for (req) |name| try arr.append(.{ .string = name });
                    try output_schema.put(response_allocator, "required", .{ .array = arr });
                }
                try tool_obj.put(response_allocator, "outputSchema", .{ .object = output_schema });
            }

            if (tool.annotations) |ann| {
                var ann_obj: std.json.ObjectMap = .empty;
                if (ann.title) |t| try ann_obj.put(response_allocator, "title", .{ .string = t });
                try ann_obj.put(response_allocator, "readOnlyHint", .{ .bool = ann.readOnlyHint });
                try ann_obj.put(response_allocator, "destructiveHint", .{ .bool = ann.destructiveHint });
                try ann_obj.put(response_allocator, "idempotentHint", .{ .bool = ann.idempotentHint });
                try ann_obj.put(response_allocator, "openWorldHint", .{ .bool = ann.openWorldHint });
                try tool_obj.put(response_allocator, "annotations", .{ .object = ann_obj });
            }

            if (tool.execution) |exec| {
                var exec_obj: std.json.ObjectMap = .empty;
                if (exec.taskSupport) |ts| {
                    try exec_obj.put(response_allocator, "taskSupport", .{ .string = ts });
                }
                try tool_obj.put(response_allocator, "execution", .{ .object = exec_obj });
            }

            try tools_array.append(.{ .object = tool_obj });
        }

        var result: std.json.ObjectMap = .empty;
        try result.put(response_allocator, "tools", .{ .array = tools_array });
        try pagination.maybePutNextCursor(response_allocator, &result, page, self.tools.count());

        const response = jsonrpc.createResponse(request.id, .{ .object = result });
        try self.sendResponse(io, allocator, .{ .response = response });
    }

    /// Handles the tools call request and sends the JSON-RPC response or error.
    fn handleToolsCall(self: *Self, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request, request_correlation: *correlation.Context) !void {
        const tool_name = mcp.tools.getString(request.params, "name") orelse "";
        request_correlation.setToolName(tool_name);
        const arguments: ?std.json.Value = if (mcp.tools.getObject(request.params, "arguments")) |object| .{ .object = object } else null;

        if (self.tools.get(tool_name)) |tool| {
            var tool_arena = std.heap.ArenaAllocator.init(allocator);
            defer tool_arena.deinit();
            const tool_allocator = tool_arena.allocator();
            const previous_correlation = self.active_correlation;
            self.active_correlation = request_correlation;
            defer self.active_correlation = previous_correlation;
            const tool_result = tool.handler(tool.user_data, self, io, tool_allocator, arguments) catch |err| {
                self.logWithCorrelation(io, request_correlation, "Tool handler failed");
                try self.sendToolHandlerErrorResponse(io, allocator, request, tool_name, err, request_correlation);
                return;
            };
            defer if (tool.deinit_result) |deinit_result| deinit_result(tool_allocator, tool_result);

            // Ownership handoff: while building, the array is freed on any early
            // error. Once placed in `result`, `deinitToolCallResponseObject`
            // owns its cleanup instead, so the flag disarms this fallback.
            var content_array: std.json.Array = .init(allocator);
            var content_array_in_result = false;
            defer if (!content_array_in_result) json_helpers.deinitBorrowedJsonContainers(allocator, .{ .array = content_array });
            for (tool_result.content) |content_item| {
                try json_helpers.appendToolContentValue(allocator, &content_array, content_item);
            }

            var result: std.json.ObjectMap = .empty;
            defer json_helpers.deinitToolCallResponseObject(allocator, &result);
            try result.put(allocator, "content", .{ .array = content_array });
            content_array_in_result = true;
            try result.put(allocator, "isError", .{ .bool = tool_result.is_error });
            if (tool_result.structuredContent) |sc| {
                try result.put(allocator, "structuredContent", sc);
            }
            try request_correlation.putMeta(allocator, &result);

            const response = jsonrpc.createResponse(request.id, .{ .object = result });
            try self.sendResponse(io, allocator, .{ .response = response });
        } else {
            self.logWithCorrelation(io, request_correlation, "Tool not found");
            const error_response = jsonrpc.createInvalidParams(request.id, "Tool not found");
            try self.sendResponse(io, allocator, .{ .error_response = error_response });
        }
    }

    /// Sends a structured tools/call error response using transient JSON owned by the response arena.
    fn sendToolHandlerErrorResponse(self: *Self, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request, tool_name: []const u8, err: anyerror, request_correlation: *const correlation.Context) !void {
        var response_arena = std.heap.ArenaAllocator.init(allocator);
        defer response_arena.deinit();
        const response_allocator = response_arena.allocator();

        var content_array: std.json.Array = .init(response_allocator);
        // Client-visible content carries the coarsened, protocol-stable error
        // kind, never the raw Zig `@errorName` (LOW-1). The raw name stays in the
        // stderr log only (logged by the caller before this fallback runs).
        try json_helpers.appendToolContentValue(response_allocator, &content_array, .{ .text = .{ .text = tool_errors.kindForError(err) } });

        var result: std.json.ObjectMap = .empty;
        try result.put(response_allocator, "content", .{ .array = content_array });
        try result.put(response_allocator, "isError", .{ .bool = true });
        try result.put(response_allocator, "structuredContent", try toolHandlerErrorValue(response_allocator, tool_name, err));
        try request_correlation.putMeta(response_allocator, &result);

        const response = jsonrpc.createResponse(request.id, .{ .object = result });
        try self.sendResponse(io, allocator, .{ .response = response });
    }

    /// Returns the structured JSON payload for a failed tool callback.
    fn toolHandlerErrorValue(allocator: std.mem.Allocator, tool_name: []const u8, err: anyerror) !std.json.Value {
        // Keep this logic centralized so callers observe one consistent behavior path.
        return tool_errors.valueFromErrorKindOnly(allocator, .{
            .tool = tool_name,
            .operation = "dispatch_tool",
            .phase = "tool_handler",
            .code = "unexpected_tool_handler_error",
            .category = "server_state",
            .resolution = "Inspect zigars stderr logs, fix the tool handler failure, then retry. Expected user errors should return structured tool_error results before this fallback.",
        }, err);
    }

    /// Handles the resources list request and sends the JSON-RPC response or error.
    fn handleResourcesList(self: *Self, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request) !void {
        // Translate internal outcomes into protocol-facing responses without leaking internal details.
        var response_arena = std.heap.ArenaAllocator.init(allocator);
        defer response_arena.deinit();
        const response_allocator = response_arena.allocator();
        const page = pagination.fromParams(request.params) catch return self.sendInvalidParams(io, allocator, request.id, pagination.invalid_cursor_message);

        var resources_array: std.json.Array = .init(response_allocator);

        var iter = self.resources.iterator();
        var index: usize = 0;
        while (iter.next()) |entry| : (index += 1) {
            if (!pagination.shouldIncludeIndex(page, index)) continue;
            const resource = entry.value_ptr.*;
            var resource_obj: std.json.ObjectMap = .empty;
            try resource_obj.put(response_allocator, "uri", .{ .string = resource.uri });
            try resource_obj.put(response_allocator, "name", .{ .string = resource.name });
            if (resource.title) |t| {
                try resource_obj.put(response_allocator, "title", .{ .string = t });
            }
            if (resource.description) |desc| {
                try resource_obj.put(response_allocator, "description", .{ .string = desc });
            }
            if (resource.mimeType) |mime| {
                try resource_obj.put(response_allocator, "mimeType", .{ .string = mime });
            }
            if (resource.size) |s| {
                try resource_obj.put(response_allocator, "size", .{ .integer = @intCast(s) });
            }
            try resources_array.append(.{ .object = resource_obj });
        }

        var result: std.json.ObjectMap = .empty;
        try result.put(response_allocator, "resources", .{ .array = resources_array });
        try pagination.maybePutNextCursor(response_allocator, &result, page, self.resources.count());

        const response = jsonrpc.createResponse(request.id, .{ .object = result });
        try self.sendResponse(io, allocator, .{ .response = response });
    }

    /// Handles the resources read request and sends the JSON-RPC response or error.
    fn handleResourcesRead(self: *Self, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request) !void {
        const uri = mcp.tools.getString(request.params, "uri") orelse "";

        if (self.resources.get(uri)) |resource| {
            const content = resource.handler(resource.user_data, io, allocator, uri) catch |err| {
                var response_arena = std.heap.ArenaAllocator.init(allocator);
                defer response_arena.deinit();
                const error_response = jsonrpc.createInternalError(request.id, try resourceHandlerErrorValue(response_arena.allocator(), uri, err));
                try self.sendResponse(io, allocator, .{ .error_response = error_response });
                return;
            };
            defer if (self.resource_content_deinits.get(uri)) |deinit_content| deinit_content(allocator, content);

            var response_arena = std.heap.ArenaAllocator.init(allocator);
            defer response_arena.deinit();
            const response_allocator = response_arena.allocator();

            var contents_array: std.json.Array = .init(response_allocator);
            var content_obj: std.json.ObjectMap = .empty;
            try content_obj.put(response_allocator, "uri", .{ .string = uri });
            if (content.text) |text| {
                try content_obj.put(response_allocator, "text", .{ .string = text });
            }
            if (content.blob) |blob| {
                try content_obj.put(response_allocator, "blob", .{ .string = blob });
            }
            if (content.mimeType) |mime| {
                try content_obj.put(response_allocator, "mimeType", .{ .string = mime });
            }
            try contents_array.append(.{ .object = content_obj });

            var result: std.json.ObjectMap = .empty;
            try result.put(response_allocator, "contents", .{ .array = contents_array });

            const response = jsonrpc.createResponse(request.id, .{ .object = result });
            try self.sendResponse(io, allocator, .{ .response = response });
        } else if (self.dynamic_resource_handler) |handler| {
            const content = handler(self.dynamic_resource_user_data, io, allocator, uri) catch |err| {
                var response_arena = std.heap.ArenaAllocator.init(allocator);
                defer response_arena.deinit();
                // Any dynamic-handler failure (NotFound, ReadFailed, AccessDenied,
                // …) collapses to one invalid-params response, mirroring the
                // no-handler "Resource not found" branch below: a URI the fallback
                // handler cannot resolve or read is a client-addressing outcome, not
                // an internal fault in an advertised resource (the registered path
                // above does surface a structured internal error). Fine-grained
                // detail is not lost where it matters — production handlers in
                // src/adapters/mcp/resources.zig emit structured resource_error
                // payloads as resource *content* for the failures they can describe,
                // so only a bare miss reaches this catch. The value below is otherwise
                // unused; it is built only so an OOM while preparing diagnostics still
                // propagates via `try` — createInvalidParams does not allocate and
                // sendResponse swallows serialization OOM, making this the sole
                // OOM-propagation point on this path.
                _ = try resourceHandlerErrorValue(response_arena.allocator(), uri, err);
                const error_response = jsonrpc.createInvalidParams(request.id, "Dynamic resource not found or could not be read");
                try self.sendResponse(io, allocator, .{ .error_response = error_response });
                return;
            };
            defer if (self.dynamic_resource_deinit) |deinit_content| deinit_content(allocator, content);

            var response_arena = std.heap.ArenaAllocator.init(allocator);
            defer response_arena.deinit();
            const response_allocator = response_arena.allocator();

            var contents_array: std.json.Array = .init(response_allocator);
            var content_obj: std.json.ObjectMap = .empty;
            try content_obj.put(response_allocator, "uri", .{ .string = uri });
            if (content.text) |text| try content_obj.put(response_allocator, "text", .{ .string = text });
            if (content.blob) |blob| try content_obj.put(response_allocator, "blob", .{ .string = blob });
            if (content.mimeType) |mime| try content_obj.put(response_allocator, "mimeType", .{ .string = mime });
            try contents_array.append(.{ .object = content_obj });

            var result: std.json.ObjectMap = .empty;
            try result.put(response_allocator, "contents", .{ .array = contents_array });

            const response = jsonrpc.createResponse(request.id, .{ .object = result });
            try self.sendResponse(io, allocator, .{ .response = response });
        } else {
            const error_response = jsonrpc.createInvalidParams(request.id, "Resource not found");
            try self.sendResponse(io, allocator, .{ .error_response = error_response });
        }
    }

    /// Returns the structured JSON payload for a failed resource callback.
    fn resourceHandlerErrorValue(allocator: std.mem.Allocator, uri: []const u8, err: anyerror) !std.json.Value {
        // Keep resource response shaping centralized so capability contracts remain stable.
        return tool_errors.valueFromErrorKindOnly(allocator, .{
            .tool = "resources/read",
            .operation = "read_resource",
            .phase = "resource_handler",
            .code = "unexpected_resource_handler_error",
            .category = "server_state",
            .resolution = "Inspect zigars stderr logs, fix the resource handler failure, then retry.",
            .details = &.{.{ .key = "resource_uri", .value = .{ .string = uri } }},
        }, err);
    }

    /// Handles the resource templates list request and sends the JSON-RPC response or error.
    fn handleResourceTemplatesList(self: *Self, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request) !void {
        // Translate internal outcomes into protocol-facing responses without leaking internal details.
        var response_arena = std.heap.ArenaAllocator.init(allocator);
        defer response_arena.deinit();
        const response_allocator = response_arena.allocator();
        const page = pagination.fromParams(request.params) catch return self.sendInvalidParams(io, allocator, request.id, pagination.invalid_cursor_message);

        var templates_array: std.json.Array = .init(response_allocator);

        var iter = self.resource_templates.iterator();
        var index: usize = 0;
        while (iter.next()) |entry| : (index += 1) {
            if (!pagination.shouldIncludeIndex(page, index)) continue;
            const template = entry.value_ptr.*;
            var template_obj: std.json.ObjectMap = .empty;
            try template_obj.put(response_allocator, "uriTemplate", .{ .string = template.uriTemplate });
            try template_obj.put(response_allocator, "name", .{ .string = template.name });
            if (template.title) |t| {
                try template_obj.put(response_allocator, "title", .{ .string = t });
            }
            if (template.description) |desc| {
                try template_obj.put(response_allocator, "description", .{ .string = desc });
            }
            if (template.mimeType) |mime| {
                try template_obj.put(response_allocator, "mimeType", .{ .string = mime });
            }
            try templates_array.append(.{ .object = template_obj });
        }

        var result: std.json.ObjectMap = .empty;
        try result.put(response_allocator, "resourceTemplates", .{ .array = templates_array });
        try pagination.maybePutNextCursor(response_allocator, &result, page, self.resource_templates.count());

        const response = jsonrpc.createResponse(request.id, .{ .object = result });
        try self.sendResponse(io, allocator, .{ .response = response });
    }

    /// Handles the prompts list request and sends the JSON-RPC response or error.
    fn handlePromptsList(self: *Self, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request) !void {
        // Translate internal outcomes into protocol-facing responses without leaking internal details.
        var response_arena = std.heap.ArenaAllocator.init(allocator);
        defer response_arena.deinit();
        const response_allocator = response_arena.allocator();
        const page = pagination.fromParams(request.params) catch return self.sendInvalidParams(io, allocator, request.id, pagination.invalid_cursor_message);

        var prompts_array: std.json.Array = .init(response_allocator);

        var iter = self.prompts.iterator();
        var index: usize = 0;
        while (iter.next()) |entry| : (index += 1) {
            if (!pagination.shouldIncludeIndex(page, index)) continue;
            const prompt = entry.value_ptr.*;
            var prompt_obj: std.json.ObjectMap = .empty;
            try prompt_obj.put(response_allocator, "name", .{ .string = prompt.name });
            if (prompt.description) |desc| {
                try prompt_obj.put(response_allocator, "description", .{ .string = desc });
            }
            if (prompt.title) |t| {
                try prompt_obj.put(response_allocator, "title", .{ .string = t });
            }

            if (prompt.arguments) |args| {
                var args_array: std.json.Array = .init(response_allocator);
                for (args) |arg| {
                    var arg_obj: std.json.ObjectMap = .empty;
                    try arg_obj.put(response_allocator, "name", .{ .string = arg.name });
                    if (arg.title) |t| {
                        try arg_obj.put(response_allocator, "title", .{ .string = t });
                    }
                    if (arg.description) |d| {
                        try arg_obj.put(response_allocator, "description", .{ .string = d });
                    }
                    try arg_obj.put(response_allocator, "required", .{ .bool = arg.required });
                    try args_array.append(.{ .object = arg_obj });
                }
                try prompt_obj.put(response_allocator, "arguments", .{ .array = args_array });
            }

            try prompts_array.append(.{ .object = prompt_obj });
        }

        var result: std.json.ObjectMap = .empty;
        try result.put(response_allocator, "prompts", .{ .array = prompts_array });
        try pagination.maybePutNextCursor(response_allocator, &result, page, self.prompts.count());

        const response = jsonrpc.createResponse(request.id, .{ .object = result });
        try self.sendResponse(io, allocator, .{ .response = response });
    }

    /// Handles the prompts get request and sends the JSON-RPC response or error.
    fn handlePromptsGet(self: *Self, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request) !void {
        // Translate internal outcomes into protocol-facing responses without leaking internal details.
        const prompt_name = mcp.tools.getString(request.params, "name") orelse "";
        const arguments: ?std.json.Value = if (mcp.tools.getObject(request.params, "arguments")) |object| .{ .object = object } else null;

        if (self.prompts.get(prompt_name)) |prompt| {
            const messages = prompt.handler(prompt.user_data, io, allocator, arguments) catch |err| {
                var response_arena = std.heap.ArenaAllocator.init(allocator);
                defer response_arena.deinit();
                const error_response = jsonrpc.createInternalError(request.id, try promptHandlerErrorValue(response_arena.allocator(), prompt_name, err));
                try self.sendResponse(io, allocator, .{ .error_response = error_response });
                return;
            };
            defer if (self.prompt_message_deinits.get(prompt_name)) |deinit_messages| deinit_messages(allocator, messages);

            var response_arena = std.heap.ArenaAllocator.init(allocator);
            defer response_arena.deinit();
            const response_allocator = response_arena.allocator();

            var messages_array: std.json.Array = .init(response_allocator);
            for (messages) |msg| {
                var msg_obj: std.json.ObjectMap = .empty;
                try msg_obj.put(response_allocator, "role", .{ .string = msg.role.toString() });
                var content_obj: std.json.ObjectMap = .empty;
                switch (msg.content) {
                    .text => |text| {
                        try content_obj.put(response_allocator, "type", .{ .string = "text" });
                        try content_obj.put(response_allocator, "text", .{ .string = text.text });
                    },
                    .image => |img| {
                        try content_obj.put(response_allocator, "type", .{ .string = "image" });
                        try content_obj.put(response_allocator, "data", .{ .string = img.data });
                        try content_obj.put(response_allocator, "mimeType", .{ .string = img.mimeType });
                    },
                    .audio => |aud| {
                        try content_obj.put(response_allocator, "type", .{ .string = "audio" });
                        try content_obj.put(response_allocator, "data", .{ .string = aud.data });
                        try content_obj.put(response_allocator, "mimeType", .{ .string = aud.mimeType });
                    },
                    .resource_link => |link| {
                        try content_obj.put(response_allocator, "type", .{ .string = "resource_link" });
                        try content_obj.put(response_allocator, "uri", .{ .string = link.uri });
                        try content_obj.put(response_allocator, "name", .{ .string = link.name });
                    },
                    .resource => |res| {
                        try content_obj.put(response_allocator, "type", .{ .string = "resource" });
                        var res_inner: std.json.ObjectMap = .empty;
                        try res_inner.put(response_allocator, "uri", .{ .string = res.resource.uri });
                        if (res.resource.text) |text| try res_inner.put(response_allocator, "text", .{ .string = text });
                        try content_obj.put(response_allocator, "resource", .{ .object = res_inner });
                    },
                }
                try msg_obj.put(response_allocator, "content", .{ .object = content_obj });
                try messages_array.append(.{ .object = msg_obj });
            }

            var result: std.json.ObjectMap = .empty;
            try result.put(response_allocator, "messages", .{ .array = messages_array });
            if (prompt.description) |desc| {
                try result.put(response_allocator, "description", .{ .string = desc });
            }

            const response = jsonrpc.createResponse(request.id, .{ .object = result });
            try self.sendResponse(io, allocator, .{ .response = response });
        } else {
            const error_response = jsonrpc.createInvalidParams(request.id, "Prompt not found");
            try self.sendResponse(io, allocator, .{ .error_response = error_response });
        }
    }

    /// Returns the structured JSON payload for a failed prompt callback.
    fn promptHandlerErrorValue(allocator: std.mem.Allocator, prompt_name: []const u8, err: anyerror) !std.json.Value {
        // Keep this logic centralized so callers observe one consistent behavior path.
        return tool_errors.valueFromErrorKindOnly(allocator, .{
            .tool = "prompts/get",
            .operation = "get_prompt",
            .phase = "prompt_handler",
            .code = "unexpected_prompt_handler_error",
            .category = "server_state",
            .resolution = "Inspect zigars stderr logs, fix the prompt handler failure, then retry.",
            .details = &.{.{ .key = "prompt", .value = .{ .string = prompt_name } }},
        }, err);
    }

    /// Handles the set log level request and sends the JSON-RPC response or error.
    fn handleSetLogLevel(self: *Self, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request) !void {
        // Translate internal outcomes into protocol-facing responses without leaking internal details.
        const shape_error = "logging/setLevel requires params.level to be a string";
        const level_value = request.params orelse return self.sendInvalidParams(io, allocator, request.id, shape_error);
        if (level_value != .object) return self.sendInvalidParams(io, allocator, request.id, shape_error);
        const level_json = level_value.object.get("level") orelse return self.sendInvalidParams(io, allocator, request.id, shape_error);
        if (level_json != .string) {
            return self.sendInvalidParams(io, allocator, request.id, shape_error);
        }
        self.log_level = parseLogLevel(level_json.string) orelse {
            return self.sendInvalidParams(io, allocator, request.id, "Unsupported logging level");
        };

        const result: std.json.ObjectMap = .empty;
        const response = jsonrpc.createResponse(request.id, .{ .object = result });
        try self.sendResponse(io, allocator, .{ .response = response });
    }

    /// Sends a JSON-RPC invalid-params error, using the allocator only for serialization.
    pub fn sendInvalidParams(self: *Self, io: std.Io, allocator: std.mem.Allocator, id: types.RequestId, message: []const u8) !void {
        const error_response = jsonrpc.createInvalidParams(id, message);
        try self.sendResponse(io, allocator, .{ .error_response = error_response });
    }

    /// Parses log level, returning null when the field is absent.
    fn parseLogLevel(level: []const u8) ?protocol.LogLevel {
        // Normalize input here so downstream paths can rely on validated shape.
        if (std.mem.eql(u8, level, "debug")) return .debug;
        if (std.mem.eql(u8, level, "info")) return .info;
        if (std.mem.eql(u8, level, "notice")) return .notice;
        if (std.mem.eql(u8, level, "warning")) return .warning;
        if (std.mem.eql(u8, level, "error")) return .@"error";
        if (std.mem.eql(u8, level, "critical")) return .critical;
        if (std.mem.eql(u8, level, "alert")) return .alert;
        if (std.mem.eql(u8, level, "emergency")) return .emergency;
        return null;
    }

    /// Parses the subset of client capabilities needed by protocol helper scaffolds.
    fn parseClientCapabilities(value: std.json.Value) types.ClientCapabilities {
        // Normalize input here so downstream paths can rely on validated shape.
        if (value != .object) return .{};
        const obj = value.object;
        return .{
            .roots = if (obj.get("roots")) |roots| parseRootsCapability(roots) else null,
            .sampling = if (obj.get("sampling")) |sampling| parseSamplingCapability(sampling) else null,
            .elicitation = if (obj.get("elicitation")) |elicitation| parseElicitationCapability(elicitation) else null,
        };
    }

    /// Parses roots/listChanged support without retaining borrowed JSON.
    fn parseRootsCapability(value: std.json.Value) ?types.RootsCapability {
        if (value != .object) return .{};
        return .{ .listChanged = if (value.object.get("listChanged")) |list_changed| list_changed == .bool and list_changed.bool else false };
    }

    /// Parses sampling support without retaining borrowed JSON.
    fn parseSamplingCapability(value: std.json.Value) ?types.SamplingCapability {
        if (value != .object) return .{};
        const obj = value.object;
        return .{
            .context = if (obj.get("context")) |_| .{} else null,
            .tools = if (obj.get("tools")) |_| .{} else null,
        };
    }

    /// Parses elicitation support without retaining borrowed JSON.
    fn parseElicitationCapability(value: std.json.Value) ?types.ElicitationCapability {
        if (value != .object) return .{};
        const obj = value.object;
        return .{
            .form = if (obj.get("form")) |_| .{} else null,
            .url = if (obj.get("url")) |_| .{} else null,
        };
    }

    /// Handles inbound JSON-RPC notifications and updates local server state.
    pub fn handleNotification(self: *Self, io: std.Io, notification: jsonrpc.Notification, raw_payload: ?[]const u8) !void {
        var notification_correlation = self.nextCorrelation(correlation.RequestId.absent(), notification.method, null);
        self.appendAudit(self.allocator, .{
            .event = "notification",
            .direction = "inbound",
            .transport = self.transport_name,
            .mcp_method = notification.method,
            .correlation = auditCorrelation(&notification_correlation),
            .payload = raw_payload,
        });
        if (std.mem.eql(u8, notification.method, "notifications/initialized")) {
            // Honor the lifecycle transition only from .initializing (LOW-2). A
            // notifications/initialized that arrives before a successful
            // initialize (state == .uninitialized) — or after shutdown — must not
            // force the server to .ready with default client_info/capabilities.
            if (self.state == .initializing) {
                self.state = .ready;
                self.logWithCorrelation(io, &notification_correlation, "Server initialized and ready");
                // Pull the client's declared roots once the handshake completes so
                // the runtime snapshot reflects them from the start (advisory only).
                self.refreshClientRoots(io, self.allocator);
            } else {
                self.logWithCorrelation(io, &notification_correlation, "Ignoring notifications/initialized outside initializing state");
            }
        } else if (std.mem.eql(u8, notification.method, "notifications/cancelled")) {
            self.handleCancellationNotification(io, notification, &notification_correlation);
            self.logWithCorrelation(io, &notification_correlation, "Cancellation notification received");
        } else if (std.mem.eql(u8, notification.method, "notifications/roots/list_changed")) {
            self.logWithCorrelation(io, &notification_correlation, "Roots list changed");
            // React to the change by re-querying the client's roots instead of
            // only logging, keeping the runtime snapshot current.
            self.refreshClientRoots(io, self.allocator);
        }
    }

    /// Handles successful peer responses by clearing pending request bookkeeping.
    pub fn handleResponse(self: *Self, response: jsonrpc.Response) void {
        const id = switch (response.id) {
            .integer => |i| i,
            .string => return,
        };
        _ = self.pending_requests.remove(id);
    }

    /// Handles peer error responses by clearing pending request bookkeeping and logging.
    pub fn handleErrorResponse(self: *Self, io: std.Io, err: jsonrpc.ErrorResponse) void {
        // Translate internal outcomes into protocol-facing responses without leaking internal details.
        if (err.id) |id| {
            const int_id = switch (id) {
                .integer => |i| i,
                .string => return,
            };
            _ = self.pending_requests.remove(int_id);
        }
        self.logError(io, err.@"error".message);
    }

    /// Sends a JSON-RPC notification, using the allocator only for serialization.
    pub fn sendNotification(self: *Self, io: std.Io, allocator: std.mem.Allocator, method: []const u8, params: ?std.json.Value) !void {
        const notification = jsonrpc.createNotification(method, params);
        try self.sendResponse(io, allocator, .{ .notification = notification });
    }

    /// Sends a log notification when it meets the configured level threshold.
    pub fn sendLogMessage(self: *Self, io: std.Io, allocator: std.mem.Allocator, level: protocol.LogLevel, message: []const u8) !void {
        // Keep this logic centralized so callers observe one consistent behavior path.
        if (@intFromEnum(level) < @intFromEnum(self.log_level)) return;

        var response_arena = std.heap.ArenaAllocator.init(allocator);
        defer response_arena.deinit();
        const response_allocator = response_arena.allocator();

        var params: std.json.ObjectMap = .empty;
        try params.put(response_allocator, "level", .{ .string = level.toString() });
        try params.put(response_allocator, "data", .{ .string = message });

        try self.sendNotification(io, allocator, "notifications/message", .{ .object = params });
    }

    /// Sends a progress notification with transient params owned by a response arena.
    pub fn sendProgress(self: *Self, io: std.Io, allocator: std.mem.Allocator, token: std.json.Value, prog: f64, total: ?f64, message: ?[]const u8) !void {
        // Keep this logic centralized so callers observe one consistent behavior path.
        var response_arena = std.heap.ArenaAllocator.init(allocator);
        defer response_arena.deinit();
        const response_allocator = response_arena.allocator();

        var params: std.json.ObjectMap = .empty;
        try params.put(response_allocator, "progressToken", token);
        try params.put(response_allocator, "progress", .{ .float = prog });
        if (total) |t| {
            try params.put(response_allocator, "total", .{ .float = t });
        }
        if (message) |m| {
            try params.put(response_allocator, "message", .{ .string = m });
        }
        try self.sendNotification(io, allocator, "notifications/progress", .{ .object = params });
    }

    /// Returns whether the initialized client advertised elicitation support.
    pub fn supportsElicitation(self: *Self) bool {
        return protocol_client.supportsElicitation(self);
    }

    /// Returns whether the initialized client advertised sampling support.
    pub fn supportsSampling(self: *Self) bool {
        return protocol_client.supportsSampling(self);
    }

    /// Sends elicitation/create when supported; otherwise returns a structured fallback.
    pub fn tryElicitationCreate(self: *Self, io: std.Io, allocator: std.mem.Allocator, params: std.json.Value) !std.json.Value {
        return protocol_client.tryElicitationCreate(self, io, allocator, params);
    }

    /// Sends sampling/createMessage when supported; otherwise returns a structured fallback.
    pub fn trySamplingCreateMessage(self: *Self, io: std.Io, allocator: std.mem.Allocator, params: std.json.Value) !std.json.Value {
        return protocol_client.trySamplingCreateMessage(self, io, allocator, params);
    }

    /// Sends a protocol helper request to the active client and waits for its matching JSON-RPC response.
    pub fn requestClientProtocol(self: *Self, io: std.Io, allocator: std.mem.Allocator, request: app_ports.ProtocolRequest) !app_ports.ProtocolResponse {
        return protocol_client.requestClientProtocol(self, io, allocator, request);
    }

    /// Returns whether the initialized client advertised roots support.
    pub fn supportsRoots(self: *Self) bool {
        return protocol_client.supportsRoots(self);
    }

    /// Bounded deadline for the advisory roots/list query. Kept short so the
    /// startup pull cannot stall the serial loop the way the 30s helper default
    /// would; roots are advisory, so a slow client simply yields no roots.
    const roots_query_timeout_ms: u64 = 3_000;

    /// Queries the client's declared roots via `roots/list` and feeds them into
    /// the runtime roots snapshot so zigars surfaces the client's actual roots
    /// (in the `zigars://workspace/roots` resource and `zigars_workspace_map`).
    /// Advisory only: the `--workspace` path stays the sole enforced file
    /// boundary; client roots never widen or narrow path access. No-op when the
    /// client did not advertise roots, no transport is attached, or no roots
    /// sink was wired via `enableRootsSync`.
    pub fn refreshClientRoots(self: *Self, io: std.Io, allocator: std.mem.Allocator) void {
        const sink = self.roots_sync orelse return;
        if (!self.supportsRoots() or self.transport == null) return;
        // Re-entrancy guard: a `notifications/roots/list_changed` arriving while
        // we are already mid-`roots/list` wait would nest a second wait on the
        // serial transport and consume the outer reply, starving the outer call
        // to its 3s timeout. Drop the re-entrant refresh instead.
        if (self.roots_refresh_in_flight) return;
        self.roots_refresh_in_flight = true;
        defer self.roots_refresh_in_flight = false;

        const response = self.requestClientProtocol(io, allocator, .{
            .feature = .roots,
            .method = "roots/list",
            .params = .{ .object = .empty },
            .timeout_ms = roots_query_timeout_ms,
        }) catch return; // Advisory refresh: an OOM here is skipped, not fatal.
        defer if (response.owns_result) {
            if (response.result) |result| mcp_result.deinitOwnedValue(allocator, result);
        };

        if (response.status != .accepted) {
            self.logError(io, "Client roots/list request returned no roots");
            return;
        }
        const text = clientRootsText(allocator, response.result) catch return;
        defer allocator.free(text);
        sink.sync(text);
    }

    /// Builds a newline-joined list of client root URIs from a roots/list result.
    /// Non-object entries and entries without a string `uri` are skipped. The
    /// runtime root sink strips any `file://` prefix when ingesting the text.
    fn clientRootsText(allocator: std.mem.Allocator, result: ?std.json.Value) ![]const u8 {
        // Always returns an allocator-owned slice (empty when there are no usable
        // roots) so the caller can free it unconditionally.
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(allocator);
        if (result) |value| {
            if (value == .object) {
                if (value.object.get("roots")) |roots| {
                    if (roots == .array) {
                        for (roots.array.items) |item| {
                            if (item != .object) continue;
                            const uri = item.object.get("uri") orelse continue;
                            if (uri != .string) continue;
                            if (buf.items.len > 0) try buf.append(allocator, '\n');
                            try buf.appendSlice(allocator, uri.string);
                        }
                    }
                }
            }
        }
        return buf.toOwnedSlice(allocator);
    }

    /// Emits the tools changed notification through the active transport.
    pub fn notifyToolsChanged(self: *Self, io: std.Io, allocator: std.mem.Allocator) !void {
        try self.sendNotification(io, allocator, "notifications/tools/list_changed", null);
    }

    /// Emits the resources changed notification through the active transport.
    pub fn notifyResourcesChanged(self: *Self, io: std.Io, allocator: std.mem.Allocator) !void {
        try self.sendNotification(io, allocator, "notifications/resources/list_changed", null);
    }

    /// Emits the resource updated notification through the active transport.
    pub fn notifyResourceUpdated(self: *Self, io: std.Io, allocator: std.mem.Allocator, uri: []const u8) !void {
        // Keep resource response shaping centralized so capability contracts remain stable.
        var response_arena = std.heap.ArenaAllocator.init(allocator);
        defer response_arena.deinit();
        const response_allocator = response_arena.allocator();

        var params: std.json.ObjectMap = .empty;
        try params.put(response_allocator, "uri", .{ .string = uri });
        try self.sendNotification(io, allocator, "notifications/resources/updated", .{ .object = params });
    }

    /// Emits the prompts changed notification through the active transport.
    pub fn notifyPromptsChanged(self: *Self, io: std.Io, allocator: std.mem.Allocator) !void {
        try self.sendNotification(io, allocator, "notifications/prompts/list_changed", null);
    }

    /// Serializes a JSON-RPC message and writes it through the active transport.
    ///
    /// stdout is reserved for this JSON-RPC frame; serialize/send failures are
    /// logged to stderr and swallowed rather than propagated, so one bad write
    /// never aborts request handling. With no transport set the message is
    /// silently dropped (e.g. during teardown).
    pub fn sendResponse(self: *Self, io: std.Io, allocator: std.mem.Allocator, message: jsonrpc.Message) !void {
        // Keep this logic centralized so callers observe one consistent behavior path.
        if (self.transport) |t| {
            const json = jsonrpc.serializeMessage(allocator, message) catch {
                self.logError(io, "Failed to serialize response");
                return;
            };
            defer allocator.free(json);
            self.appendAudit(allocator, self.auditEventForOutboundMessage(message, json));
            t.send(io, allocator, json) catch {
                self.logError(io, "Failed to send response");
                return;
            };
        }
    }

    /// Classifies and applies an MCP cancellation notification to the currently active request.
    fn handleCancellationNotification(self: *Self, io: std.Io, notification: jsonrpc.Notification, notification_correlation: *const correlation.Context) void {
        // Translate internal outcomes into protocol-facing responses without leaking internal details.
        _ = io;
        var target_id = cancellationTargetId(notification.params) orelse {
            self.recordCancellationEvent("malformed", correlation.RequestId.absent(), null);
            self.appendAudit(self.allocator, .{
                .event = "cancellation",
                .direction = "inbound",
                .transport = self.transport_name,
                .mcp_method = notification.method,
                .correlation = auditCorrelation(notification_correlation),
                .ok = false,
                .is_error = true,
            });
            return;
        };
        const reason = cancellationReason(notification.params) orelse "client requested cancellation";

        var status: []const u8 = "unknown";
        var target_method: ?[]const u8 = null;
        if (self.active_request) |active| {
            if (requestIdEqual(active.request_id, target_id)) {
                target_method = active.method;
                if (active.cancellable) {
                    active.state.request(reason);
                    status = "requested_active";
                } else {
                    status = "not_cancellable";
                }
            }
        }
        if (std.mem.eql(u8, status, "unknown")) {
            if (self.completedRequestMethod(target_id)) |method| {
                status = "completed_late";
                target_method = method;
            }
        }

        self.recordCancellationEvent(status, target_id, target_method);
        self.appendAudit(self.allocator, .{
            .event = "cancellation",
            .direction = "inbound",
            .transport = self.transport_name,
            .mcp_method = notification.method,
            .mcp_request_id_type = target_id.typeName(),
            .mcp_request_id_value = target_id.valueString(),
            .correlation = auditCorrelation(notification_correlation),
            .ok = std.mem.eql(u8, status, "requested_active") or std.mem.eql(u8, status, "completed_late"),
            .is_error = std.mem.eql(u8, status, "unknown") or std.mem.eql(u8, status, "not_cancellable"),
        });
    }

    /// Appends an audit record when audit logging is enabled; audit failures never touch stdout or fail the request.
    fn appendAudit(self: *Self, allocator: std.mem.Allocator, event: app_ports.AuditEvent) void {
        const sink = self.audit_sink orelse return;
        sink.append(allocator, event) catch |err| {
            if (self.observability) |recorder| recorder.recordAuditWriteError(@errorName(err));
            return;
        };
        if (self.observability) |recorder| recorder.recordAuditWriteOk();
    }

    /// Builds the audit record for an outbound JSON-RPC message after serialization.
    fn auditEventForOutboundMessage(self: *Self, message: jsonrpc.Message, payload: []const u8) app_ports.AuditEvent {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const active = self.active_correlation;
        const corr = if (active) |context| auditCorrelation(context) else null;
        return switch (message) {
            .request => |request| blk: {
                var request_id = correlation.RequestId.from(request.id);
                break :blk .{
                    .event = "request",
                    .direction = "outbound",
                    .transport = self.transport_name,
                    .mcp_method = request.method,
                    .mcp_request_id_type = request_id.typeName(),
                    .mcp_request_id_value = request_id.valueString(),
                    .correlation = corr,
                    .payload = payload,
                };
            },
            .notification => |notification| .{
                .event = "notification",
                .direction = "outbound",
                .transport = self.transport_name,
                .mcp_method = notification.method,
                .correlation = corr,
                .payload = payload,
            },
            .response => |response| blk: {
                var request_id = correlation.RequestId.from(response.id);
                break :blk .{
                    .event = "response",
                    .direction = "outbound",
                    .transport = self.transport_name,
                    .mcp_method = if (active) |context| context.mcp_method else null,
                    .mcp_request_id_type = request_id.typeName(),
                    .mcp_request_id_value = request_id.valueString(),
                    .correlation = corr,
                    .tool_name = if (active) |context| context.tool_name else null,
                    .ok = true,
                    .payload = payload,
                };
            },
            .error_response => |err| blk: {
                var request_id = correlation.RequestId.fromOptional(err.id);
                break :blk .{
                    .event = "response",
                    .direction = "outbound",
                    .transport = self.transport_name,
                    .mcp_method = if (active) |context| context.mcp_method else null,
                    .mcp_request_id_type = request_id.typeName(),
                    .mcp_request_id_value = request_id.valueString(),
                    .correlation = corr,
                    .tool_name = if (active) |context| context.tool_name else null,
                    .ok = false,
                    .is_error = true,
                    .payload = payload,
                };
            },
        };
    }

    /// Records a completed request id in a fixed-size ring for late cancellation classification.
    fn rememberCompletedRequest(self: *Self, request_id: correlation.RequestId, method: []const u8) void {
        // Keep this logic centralized so callers observe one consistent behavior path.
        if (request_id.kind == .absent) return;
        const index: usize = @intCast(self.completed_request_count % @as(u64, self.completed_requests.len));
        const slot = &self.completed_requests[index];
        slot.* = .{};
        slot.request_id.kind = request_id.kind;
        slot.request_id.integer = request_id.integer;
        slot.request_id.integer_text = request_id.integer_text;
        slot.request_id.integer_text_len = request_id.integer_text_len;
        if (request_id.kind == .string) {
            const len = @min(request_id.string.len, slot.request_id_string.len);
            @memcpy(slot.request_id_string[0..len], request_id.string[0..len]);
            slot.request_id_string_len = len;
            slot.request_id.string = slot.request_id_string[0..len];
        }
        slot.method_len = @min(method.len, slot.method.len);
        @memcpy(slot.method[0..slot.method_len], method[0..slot.method_len]);
        self.completed_request_count +|= 1;
    }

    /// Finds the method for a recently completed request id, if still retained.
    fn completedRequestMethod(self: *Self, request_id: correlation.RequestId) ?[]const u8 {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const retained: usize = @intCast(@min(self.completed_request_count, @as(u64, self.completed_requests.len)));
        var offset: usize = 0;
        while (offset < retained) : (offset += 1) {
            const index: usize = @intCast((self.completed_request_count - 1 - @as(u64, offset)) % @as(u64, self.completed_requests.len));
            const slot = &self.completed_requests[index];
            if (requestIdEqual(slot.request_id, request_id)) return slot.method[0..slot.method_len];
        }
        return null;
    }

    /// Records a cancellation event through the observability recorder when present.
    fn recordCancellationEvent(self: *Self, status: []const u8, request_id: correlation.RequestId, method: ?[]const u8) void {
        if (self.observability) |recorder| {
            recorder.recordCancellation(status, request_id.typeName(), request_id.valueString(), method);
        }
    }

    /// Records a startup phase range relative to the bootstrap start time.
    pub fn recordStartupPhaseRange(self: *Self, name: []const u8, phase_start_ns: i128, phase_end_ns: i128) void {
        const recorder = self.observability orelse return;
        const startup_start_ns = self.startup_started_ns orelse phase_start_ns;
        recorder.recordStartupPhase(name, elapsedMs(startup_start_ns, phase_start_ns), elapsedMs(phase_start_ns, phase_end_ns));
    }

    /// Allocates the next process-local request correlation context.
    fn nextCorrelation(self: *Self, request_id: correlation.RequestId, method: []const u8, tool_name: ?[]const u8) correlation.Context {
        return self.correlation_generator.next(request_id, method, tool_name);
    }

    /// Writes request-scoped diagnostics with compact correlation fields.
    fn logWithCorrelation(self: *Self, io: std.Io, context: *const correlation.Context, message: []const u8) void {
        var request_id_buffer: [64]u8 = undefined;
        var prefix_buffer: [256]u8 = undefined;
        const prefix = context.formatLogPrefix(&prefix_buffer, &request_id_buffer);
        var line_buffer: [768]u8 = undefined;
        const line = std.fmt.bufPrint(&line_buffer, "[{s}] {s}", .{ prefix, message }) catch message;
        self.log(io, line);
    }

    /// Writes diagnostic text to stderr when stdio transport owns the error stream.
    fn log(self: *Self, io: std.Io, message: []const u8) void {
        if (self.stdio_transport) |t| {
            t.writeStderr(io, message);
        }
    }

    /// Formats a server log error message without taking ownership of the input text.
    fn logError(self: *Self, io: std.Io, message: []const u8) void {
        if (self.stdio_transport) |t| {
            var buf: [512]u8 = undefined;
            const formatted = std.fmt.bufPrint(&buf, "ERROR: {s}", .{message}) catch message;
            t.writeStderr(io, formatted);
        }
    }
};

/// Returns whether a foreground request method can cooperatively observe cancellation.
fn isCancellableMethod(method: []const u8) bool {
    _ = method;
    // The current stdio and HTTP transports dispatch inbound messages serially.
    // A notifications/cancelled message for an active request cannot be handled
    // until that request returns, so no normal request should receive a live
    // cooperative cancellation token. Runtime jobs remain cancellable through
    // tasks/cancel because those jobs run outside the foreground request.
    return false;
}

/// Extracts the target request id from an MCP cancellation notification.
fn cancellationTargetId(params: ?std.json.Value) ?correlation.RequestId {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const value = params orelse return null;
    if (value != .object) return null;
    const raw_id = value.object.get("requestId") orelse return null;
    return switch (raw_id) {
        .integer => |integer| correlation.RequestId.from(.{ .integer = integer }),
        .string => |string| correlation.RequestId.from(.{ .string = string }),
        else => null,
    };
}

/// Extracts the optional human-readable cancellation reason.
fn cancellationReason(params: ?std.json.Value) ?[]const u8 {
    const value = params orelse return null;
    if (value != .object) return null;
    const reason = value.object.get("reason") orelse return null;
    return if (reason == .string) reason.string else null;
}

/// Compares normalized MCP request ids without conflating integer and string forms.
fn requestIdEqual(left: correlation.RequestId, right: correlation.RequestId) bool {
    if (left.kind != right.kind) return false;
    return switch (left.kind) {
        .integer => left.integer == right.integer,
        .string => std.mem.eql(u8, left.string, right.string),
        .absent => true,
    };
}

/// Captures adapter correlation metadata for the audit sink.
fn auditCorrelation(context: *const correlation.Context) app_ports.AuditCorrelation {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return .{
        .schema_version = 1,
        .mcp_request_id_type = context.request_id.typeName(),
        .mcp_request_id_value = context.request_id.valueString(),
        .mcp_method = context.mcp_method,
        .tool_name = context.tool_name,
        .trace_id = context.traceId(),
        .span_id = context.spanId(),
        .parent_span_id = context.parent_span_id,
        .tool_call_id = context.toolCallId(),
    };
}

/// Monotonic nanoseconds for latency and startup phase measurements.
fn monotonicNowNs(io: std.Io) i128 {
    return std.Io.Clock.now(.awake, io).nanoseconds;
}

/// Converts a monotonic range to milliseconds, saturating pathological overflow.
fn elapsedMs(start_ns: i128, end_ns: i128) u64 {
    if (end_ns <= start_ns) return 0;
    const milliseconds = @divTrunc(end_ns - start_ns, std.time.ns_per_ms);
    return std.math.cast(u64, milliseconds) orelse std.math.maxInt(u64);
}

/// App-facing protocol helper adapter bound to the currently executing tools/call.
pub const ProtocolClientAdapter = protocol_client.Adapter(Server);
