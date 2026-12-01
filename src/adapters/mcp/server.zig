//! First-party MCP server adapter for zigars.
//! Owns routing and zigars result lifetimes over the vendored MCP protocol module
//! (`mcp`, src/adapters/mcp/protocol/), which supplies types and transports only.

const std = @import("std");
const mcp = @import("mcp");

const jsonrpc = mcp.jsonrpc;
const protocol = mcp.protocol;
const types = mcp.types;
const transport_mod = mcp.transport;
const prompts_mod = mcp.prompts;
const resources_mod = mcp.resources;
const completion_ext = @import("server/completion.zig");
const dispatch_mod = @import("server/dispatch.zig");
const era = @import("server/era.zig");
const modern_ext = @import("server/modern.zig");
const http_runner = @import("server/http_runner.zig");
const json_helpers = @import("server/json_helpers.zig");
const listen_mod = @import("server/listen.zig");
const mrtr = @import("server/mrtr.zig");
const pagination = @import("server/pagination.zig");
const protocol_client = @import("server/protocol_client.zig");
const resource_subscriptions = @import("server/resource_subscriptions.zig");
const retired_tools = @import("server/retired_tools.zig");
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
    /// Complete JSON Schema object published as `inputSchema`. It is emitted
    /// as given, so every keyword it carries (`additionalProperties`, `$defs`,
    /// `items`, and any other JSON Schema 2020-12 keyword) reaches the client.
    /// Null publishes `{"type":"object"}`.
    inputSchema: ?std.json.Value = null,
    /// Complete JSON Schema object published as `outputSchema`, emitted as
    /// given; null omits `outputSchema`.
    outputSchema: ?std.json.Value = null,
    execution: ?types.ToolExecution = null,
    icons: ?[]const types.Icon = null,
    annotations: ?mcp.tools.ToolAnnotations = null,
    handler: *const fn (user_data: ?*anyopaque, server: *Server, io: std.Io, allocator: std.mem.Allocator, arguments: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult,
    deinit_result: ?ToolResultDeinit = null,
    user_data: ?*anyopaque = null,
    /// When set, `Server.deinit` frees the schema containers (objects and
    /// arrays at every depth) with this allocator; schema strings stay
    /// borrowed. Leave null when the schemas are borrowed/static.
    schema_allocator: ?std.mem.Allocator = null,
    /// When true, a tools/call for this tool runs on a worker thread so the
    /// stdio dispatcher keeps answering lightweight requests, routes
    /// `notifications/cancelled` to the in-flight work, and queues further calls.
    /// Set for tools that spawn subprocesses or backends.
    cancellable: bool = false,
};

/// Icon advertised in `serverInfo.icons` (MCP 2025-11-25 `Icon`).
pub const Icon = types.Icon;

/// MCP log severity (`notifications/message` level, `logging/setLevel`).
pub const LogLevel = protocol.LogLevel;

/// Protocol era of a request: `handshake` (the specification's legacy era:
/// `initialize`, 2025-11-25 and earlier) or `modern` (per-request `_meta`,
/// 2026-07-28). See server/era.zig.
pub const ProtocolEra = era.Era;

/// `_meta` key on the `initialize` result that links the connection-time trust
/// manifest resource. Vendor data lives under `_meta` with a reverse-DNS
/// prefix, next to `dev.zigars/correlation` on tool results.
pub const trust_manifest_meta_key = "dev.zigars/trustManifest";

/// The server whose server-wide correlation slot (`Server.active_correlation`)
/// the calling thread installed and has not yet restored. That slot points at
/// a correlation context in the installing thread's stack frame, so only that
/// thread may read it. A thread outside request dispatch (a ZLS reader or
/// stderr pump calling `forwardLog`) sees no correlation instead of reading
/// another thread's frame without synchronization.
threadlocal var tls_correlation_owner: ?*const anyopaque = null;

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

/// Lifecycle of one MCP client: the handshake state, what the client declared
/// in `initialize`, and its `logging/setLevel` threshold. stdio serves a single
/// client straight from the `Server` fields; the HTTP transport keeps one per
/// session and swaps it in around each dispatch (`Server.swapLifecycle`).
pub const ClientLifecycle = struct {
    state: ServerState = .uninitialized,
    /// Name and version are owned by the server allocator.
    client_info: ?types.Implementation = null,
    client_capabilities: ?types.ClientCapabilities = null,
    log_level: protocol.LogLevel = .info,
    /// Resources this client subscribed to (`resources/subscribe`).
    subscriptions: resource_subscriptions.Table = .{},

    /// Frees the owned client name/version strings.
    pub fn deinit(self: *ClientLifecycle, allocator: std.mem.Allocator) void {
        if (self.client_info) |info| {
            allocator.free(info.name);
            allocator.free(info.version);
        }
        self.* = .{};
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
    capabilities: types.ServerCapabilities = .{},
    client_info: ?types.Implementation = null,
    client_capabilities: ?types.ClientCapabilities = null,
    transport: ?transport_mod.Transport = null,
    stdio_transport: ?*transport_mod.StdioTransport = null,
    correlation_generator: correlation.Generator = .{},
    /// Correlation of the message being serialized right now on the dispatcher
    /// (or HTTP) thread; tags outbound audit records. A tool worker keeps its own
    /// copy in `dispatch.Worker`. Install it with `installCorrelation` and read
    /// it through `currentCorrelation`, which hides it from other threads.
    active_correlation: ?*const correlation.Context = null,
    /// Inbound request executing on the dispatcher (or HTTP) thread, carrying its
    /// cancellation token. A tool worker keeps its own in `dispatch.Worker`.
    active_request: ?ActiveRequest = null,
    /// Reader task, tool worker, queues, and the locks that make them safe; see
    /// server/dispatch.zig.
    dispatch: dispatch_mod.State = .{},
    /// Fixed-size ring of recently completed request ids. Lets a late
    /// `notifications/cancelled` be classified as `completed_late` rather than
    /// `unknown`; oldest entries are overwritten once full. Guarded by the
    /// dispatch bookkeeping lock because a worker completes requests too.
    completed_requests: [64]CompletedRequest = @splat(.{}),
    completed_request_count: u64 = 0,
    startup_started_ns: ?i128 = null,
    /// Guards the one-shot `first_initialize` startup-phase record so only the
    /// first `initialize` contributes a timing sample.
    first_initialize_recorded: bool = false,
    audit_sink: ?app_ports.AuditSink = null,
    observability: ?app_ports.ObservabilityRecorder = null,
    transport_name: []const u8 = "unknown",
    /// Monotonic id allocator for server-initiated (outbound) JSON-RPC requests
    /// (the elicitation protocol helper). Inbound request ids come from the
    /// client and are never assigned here.
    next_request_id: i64 = 1,
    /// Outbound requests awaiting a peer response, keyed by integer id. Cleared
    /// when the matching response/error arrives so late replies are ignored.
    /// Guarded, with `next_request_id`, by the dispatch bookkeeping lock.
    pending_requests: std.AutoHashMapUnmanaged(i64, PendingRequest) = .empty,
    /// Raw inbound client frames that arrived while the dispatcher thread was
    /// blocked awaiting a server→client protocol reply (elicitation).
    /// Re-entrant dispatch during that wait is unsafe, so such frames are
    /// duped here and replayed by the message loop once the wait returns.
    /// Owned by `allocator`.
    deferred_requests: std.ArrayListUnmanaged([]u8),
    /// Minimum level for `notifications/message`; read and written atomically
    /// because a tool worker logs while the dispatcher handles logging/setLevel.
    log_level: protocol.LogLevel = .info,
    /// Registered resources that accept `resources/subscribe`, in marking order.
    /// Slices borrow the resource map keys.
    subscribable_uris: [resource_subscriptions.max_subscribable][]const u8 = undefined,
    subscribable_count: usize = 0,
    /// Resources the current client subscribed to (swapped per HTTP session).
    subscriptions: resource_subscriptions.Table = .{},
    /// Open MCP 2026-07-28 `subscriptions/listen` streams (stdio only; see
    /// server/listen.zig). Guarded by the dispatch bookkeeping lock.
    listens: [resource_subscriptions.max_listens]resource_subscriptions.Listen = @splat(.{}),
    /// Last stream generation handed out (guarded with `listens`).
    listen_generation: u64 = 0,
    /// True while `messageLoop` serves a persistent transport (stdio or a
    /// custom one), the only channel that carries notifications between replies.
    notification_stream: bool = false,
    /// Runtime log lines go to the client as `notifications/message` only
    /// while this is set: from `notifications/initialized` on a notification
    /// stream until the loop ends. Read by any logging thread; cleared under
    /// the send mutex so no forwarded line is written after the loop ends.
    log_forwarding: std.atomic.Value(bool) = .init(false),
    /// Allocator `forwardLog` hands the transport (the message loop's
    /// thread-safe wrapper); valid while `log_forwarding` is set.
    log_send_allocator: ?std.mem.Allocator = null,
    /// HMAC key protecting MCP 2026-07-28 `requestState` (server/mrtr.zig):
    /// random, drawn on first use, never leaves the process. Guarded by the
    /// dispatch bookkeeping lock.
    mrtr_key: ?[mrtr.key_len]u8 = null,
    /// Maximum accepted JSON-RPC POST body size for the built-in HTTP transport.
    pub const max_http_body_size: usize = http_runner.max_body_size;

    const Self = @This();

    /// Per-client lifecycle type swapped in by the HTTP transport's sessions.
    pub const Lifecycle = ClientLifecycle;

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
    };

    /// Outbound request bookkeeping for responses from the peer.
    pub const PendingRequest = struct {
        method: []const u8,
        timestamp: i64,
    };

    /// Currently executing inbound JSON-RPC request.
    const ActiveRequest = dispatch_mod.ActiveRequest;

    /// Recently completed request id retained to classify late cancellation notifications.
    const CompletedRequest = struct {
        request_id: correlation.RequestId = .{},
        request_id_string: [128]u8 = @splat(0),
        request_id_string_len: usize = 0,
        method: [64]u8 = @splat(0),
        method_len: usize = 0,
    };

    /// Stable classifications for protocol-helper peer responses.
    pub const ProtocolResponseStatus = protocol_client.ResponseStatus;

    /// Classifies an elicitation/create response without mutating server state.
    pub fn classifyElicitationResponse(response: ?std.json.Value) ProtocolResponseStatus {
        return protocol_client.classifyElicitationResponse(response);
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
            if (tool.inputSchema) |schema| json_helpers.deinitBorrowedJsonContainers(schema_allocator, schema);
            if (tool.outputSchema) |schema| json_helpers.deinitBorrowedJsonContainers(schema_allocator, schema);
        }
        self.tools.deinit(self.allocator);
        self.resources.deinit(self.allocator);
        self.resource_content_deinits.deinit();
        self.resource_templates.deinit(self.allocator);
        self.prompts.deinit(self.allocator);
        self.prompt_message_deinits.deinit();
        self.pending_requests.deinit(self.allocator);
        if (self.client_info) |ci| {
            self.allocator.free(ci.name);
            self.allocator.free(ci.version);
        }
        for (self.deferred_requests.items) |raw| self.allocator.free(raw);
        self.deferred_requests.deinit(self.allocator);
    }

    /// Exchanges the server's per-client lifecycle fields with `other`; a second
    /// call with the same `other` restores both sides. The HTTP transport calls
    /// it under its dispatch lock, so no request observes a half-swapped client.
    pub fn swapLifecycle(self: *Self, other: *Lifecycle) void {
        std.mem.swap(ServerState, &self.state, &other.state);
        std.mem.swap(?types.Implementation, &self.client_info, &other.client_info);
        std.mem.swap(?types.ClientCapabilities, &self.client_capabilities, &other.client_capabilities);
        const level = @atomicLoad(protocol.LogLevel, &self.log_level, .monotonic);
        @atomicStore(protocol.LogLevel, &self.log_level, other.log_level, .monotonic);
        other.log_level = level;
        dispatch_mod.lockProtocol(self);
        defer dispatch_mod.unlockProtocol(self);
        std.mem.swap(resource_subscriptions.Table, &self.subscriptions, &other.subscriptions);
    }

    // Tools, resources, templates, and prompts are registered once at startup
    // and never change afterwards (the `--profile` is fixed per process), so
    // every `listChanged` capability is false and no `*/list_changed`
    // notification exists.

    /// Add a tool to the server.
    pub fn addTool(self: *Self, tool: Tool) !void {
        try self.tools.put(self.allocator, tool.name, tool);
        self.capabilities.tools = .{ .listChanged = false };
    }

    /// Add a resource to the server
    pub fn addResource(self: *Self, resource: resources_mod.Resource) !void {
        try self.resources.put(self.allocator, resource.uri, resource);
        const subscribe = if (self.capabilities.resources) |cap| cap.subscribe else false;
        self.capabilities.resources = .{ .listChanged = false, .subscribe = subscribe };
    }

    /// Lets clients subscribe to the registered resource `uri`: after each
    /// `tools/call` or `tasks/cancel` the server re-reads it and sends
    /// `notifications/resources/updated` when its content changed.
    pub fn allowResourceSubscription(self: *Self, uri: []const u8) !void {
        const key = self.resources.getKey(uri) orelse return error.ResourceNotFound;
        if (resource_subscriptions.subscribableIndex(self, uri) != null) return;
        if (self.subscribable_count == resource_subscriptions.max_subscribable) return error.TooManySubscribableResources;
        self.subscribable_uris[self.subscribable_count] = key;
        self.subscribable_count += 1;
    }

    /// Whether the active transport carries notifications between replies.
    /// The built-in HTTP transport answers each POST with one JSON body and
    /// offers no SSE stream, so it cannot deliver log messages, progress, or
    /// resource updates.
    pub fn deliversNotifications(self: *const Self) bool {
        return !std.mem.eql(u8, self.transport_name, "http");
    }

    /// Whether `initialize` advertises (and the server honors) `resources.subscribe`.
    pub fn resourceSubscriptionsAdvertised(self: *const Self) bool {
        const enabled = if (self.capabilities.resources) |cap| cap.subscribe else false;
        return enabled and self.subscribable_count > 0 and self.deliversNotifications();
    }

    /// Whether `initialize` advertises the `logging` capability.
    pub fn loggingAdvertised(self: *const Self) bool {
        return self.capabilities.logging != null and self.deliversNotifications();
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
            self.capabilities.resources = .{ .listChanged = false };
        }
    }

    /// Add a prompt to the server
    pub fn addPrompt(self: *Self, prompt: prompts_mod.Prompt) !void {
        try self.prompts.put(self.allocator, prompt.name, prompt);
        self.capabilities.prompts = .{ .listChanged = false };
    }

    /// Add a prompt whose returned messages follow a zigars-owned cleanup contract.
    pub fn addPromptWithDeinit(self: *Self, prompt: prompts_mod.Prompt, deinit_messages: PromptMessagesDeinit) !void {
        try self.addPrompt(prompt);
        errdefer _ = self.prompts.orderedRemove(prompt.name);
        try self.prompt_message_deinits.put(prompt.name, deinit_messages);
    }

    /// Enable the logging capability: runtime log lines reach the client as
    /// `notifications/message` through `forwardLog`.
    pub fn enableLogging(self: *Self) void {
        self.capabilities.logging = .{};
    }

    /// Enable completion capability
    pub fn enableCompletions(self: *Self) void {
        self.capabilities.completions = .{};
    }

    /// Enable `resources/subscribe` for the resources marked with
    /// `allowResourceSubscription` (see server/resource_subscriptions.zig).
    pub fn enableResourceSubscriptions(self: *Self) void {
        self.capabilities.resources = .{ .listChanged = false, .subscribe = true };
    }

    /// Enable the MCP tasks surface (`tasks/get`, `tasks/result`, `tasks/list`,
    /// `tasks/cancel`) backed by zigars runtime jobs. Only `list` and `cancel`
    /// are advertised: `tasks.requests.tools.call` is deliberately absent
    /// because no tool declares `execution.taskSupport` and `tools/call` does
    /// not honor `params.task`, so claiming task-augmented calls would mislead
    /// clients into waiting for a CreateTaskResult that never comes.
    pub fn enableTasks(self: *Self, state: anytype) void {
        // Keep this logic centralized so callers observe one consistent behavior path.
        self.task_state = tasks_ext.State.init(state);
        self.capabilities.tasks = .{
            .list = .{},
            .cancel = .{},
        };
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
        const active = self.activeRequestSlot().* orelse return null;
        if (!active.cancellable) return null;
        return active.state.token();
    }

    /// Correlation of the request executing on the calling thread, if any.
    /// A tool worker reads its own slot. Any other thread reads the
    /// server-wide slot only when it installed it itself: the pointee lives
    /// in that thread's stack frame, so a thread outside request dispatch (a
    /// ZLS reader forwarding a log line) gets null rather than racing the
    /// dispatcher for a frame that may already be gone.
    pub fn currentCorrelation(self: *Self) ?*const correlation.Context {
        if (dispatch_mod.currentWorker(self)) |worker| return worker.active_correlation;
        if (tls_correlation_owner != @as(*const anyopaque, self)) return null;
        return self.active_correlation;
    }

    /// Restores the correlation a matching `installCorrelation` replaced.
    const CorrelationRestore = struct {
        slot: *?*const correlation.Context,
        previous: ?*const correlation.Context,
        previous_owner: ?*const anyopaque,

        /// Puts the previous correlation and thread ownership back.
        fn restore(self: CorrelationRestore) void {
            self.slot.* = self.previous;
            tls_correlation_owner = self.previous_owner;
        }
    };

    /// Installs `context` as the calling thread's request correlation until
    /// the returned value's `restore`. Off a tool worker it also marks this
    /// thread as the owner of the server-wide slot, so `currentCorrelation`
    /// on this thread (and only this thread) can read it.
    fn installCorrelation(self: *Self, context: *const correlation.Context) CorrelationRestore {
        const slot = self.correlationSlot();
        const saved: CorrelationRestore = .{ .slot = slot, .previous = slot.*, .previous_owner = tls_correlation_owner };
        slot.* = context;
        if (dispatch_mod.currentWorker(self) == null) tls_correlation_owner = self;
        return saved;
    }

    /// Request slot of the calling thread: the tool worker's own, else the server's.
    fn activeRequestSlot(self: *Self) *?ActiveRequest {
        if (dispatch_mod.currentWorker(self)) |worker| return &worker.active_request;
        return &self.active_request;
    }

    /// Correlation slot of the calling thread: the tool worker's own, else the server's.
    fn correlationSlot(self: *Self) *?*const correlation.Context {
        if (dispatch_mod.currentWorker(self)) |worker| return &worker.active_correlation;
        return &self.active_correlation;
    }

    /// Allocates an outbound request id and records it as pending.
    pub fn registerOutboundRequest(self: *Self, io: std.Io, method: []const u8) !i64 {
        const timestamp: i64 = @intCast(@divTrunc(std.Io.Clock.now(.real, io).nanoseconds, std.time.ns_per_ms));
        dispatch_mod.lockProtocol(self);
        defer dispatch_mod.unlockProtocol(self);
        const id = self.next_request_id;
        try self.pending_requests.put(self.allocator, id, .{ .method = method, .timestamp = timestamp });
        self.next_request_id += 1;
        return id;
    }

    /// Drops pending bookkeeping for an outbound request id.
    pub fn forgetOutboundRequest(self: *Self, id: i64) void {
        dispatch_mod.lockProtocol(self);
        defer dispatch_mod.unlockProtocol(self);
        _ = self.pending_requests.remove(id);
    }

    /// Options for running the server
    pub const HttpRunConfig = http_runner.RunConfig;
    /// Authentication the HTTP transport enforces.
    pub const HttpAuth = http_runner.Auth;
    /// Callback run once the HTTP listener is bound.
    pub const HttpBoundHook = http_runner.BoundHook;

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

    /// Main message processing loop. A reader task owns `transport.receive()`;
    /// this thread routes frames and schedules tool calls (see server/dispatch.zig).
    fn messageLoop(self: *Self, io: std.Io, base_allocator: std.mem.Allocator) !void {
        defer self.state = .stopped;
        self.notification_stream = true;
        defer self.notification_stream = false;
        // Once the loop has stopped and joined its workers, end every open
        // subscriptions/listen stream with its graceful-closure result.
        defer listen_mod.closeAll(self, io, base_allocator);
        try dispatch_mod.run(self, io, base_allocator);
    }

    /// Stops forwarding runtime log lines. Called by the message loop before
    /// its allocators go away; under the send mutex, so a line forwarded from
    /// another thread is either written before this returns or not at all.
    pub fn endLogForwarding(self: *Self, io: std.Io) void {
        self.dispatch.send_mutex.lockUncancelable(io);
        defer self.dispatch.send_mutex.unlock(io);
        self.log_forwarding.store(false, .release);
        self.log_send_allocator = null;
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
    /// timing, and a completed-request ring entry.
    ///
    /// Serves both protocol eras (server/era.zig). A request carrying the
    /// modern `_meta` (2026-07-28) needs no handshake: an unsupported version
    /// gets `UnsupportedProtocolVersionError`, a malformed envelope
    /// invalid-params, and a method outside the modern surface
    /// method-not-found; its result is stamped with `resultType` and
    /// `_meta` serverInfo in `sendResponse`. Any other request, and always
    /// `initialize`, follows the legacy lifecycle gate — before the handshake
    /// completes only `initialize` is accepted, and a second `initialize` is
    /// rejected. An unknown method gets method-not-found. `raw_payload` is the
    /// original frame bytes, forwarded to the audit sink only.
    pub fn handleRequest(self: *Self, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request, raw_payload: ?[]const u8) !void {
        const started_ns = monotonicNowNs(io);
        // `initialize` always selects legacy semantics, whatever `_meta` it carries.
        const detection: era.Detection = if (std.mem.eql(u8, request.method, "initialize")) .handshake else era.detect(request.params);
        var request_correlation = self.nextCorrelation(correlation.RequestId.from(request.id), request.method, null);
        self.adoptRequestTrace(io, &request_correlation, request.params);
        const correlation_restore = self.installCorrelation(&request_correlation);
        defer correlation_restore.restore();

        // On a tool worker the dispatcher owns the cancellation state and
        // controls its flip; adopt it so the cooperative poll observes a cancel.
        // Other requests use a request-local state and are not cancellable.
        const worker = dispatch_mod.currentWorker(self);
        var cancellation_state: cancellation.State = .{};
        const state_ptr = if (worker) |value| &value.cancellation else &cancellation_state;
        const active_slot = self.activeRequestSlot();
        const previous_active = active_slot.*;
        active_slot.* = .{
            .request_id = request_correlation.request_id,
            .method = request.method,
            .cancellable = worker != null,
            .state = state_ptr,
            .request_era = detection.context(),
        };
        defer active_slot.* = previous_active;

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

        switch (detection) {
            .handshake => {
                if (era.requiresModernMeta(request.method)) {
                    request_is_error = true;
                    return self.sendInvalidParams(io, allocator, request.id, era.modernMetaRequiredMessage(request.method));
                }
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
            },
            .modern => if (!era.servesModern(request.method)) {
                // Removed in 2026-07-28 (`ping`, `logging/setLevel`, resource
                // subscriptions, tasks) or never implemented.
                self.logWithCorrelation(io, &request_correlation, "Method not found in protocol 2026-07-28");
                request_is_error = true;
                const error_response = jsonrpc.createMethodNotFound(request.id, request.method);
                try self.sendResponse(io, allocator, .{ .error_response = error_response });
                return;
            },
            .unsupported_version => |requested| {
                self.logWithCorrelation(io, &request_correlation, "Unsupported protocol version");
                request_is_error = true;
                return modern_ext.sendUnsupportedProtocolVersion(self, io, allocator, request.id, requested);
            },
            .invalid => |message| {
                self.logWithCorrelation(io, &request_correlation, "Malformed MCP 2026-07-28 request _meta");
                request_is_error = true;
                return self.sendInvalidParams(io, allocator, request.id, message);
            },
        }

        // Handlers that read shared runtime state (resources, retained jobs) run
        // under the runtime lock so they never observe a tool worker mid-update.
        const runtime_guard: ?dispatch_mod.RuntimeGuard = if (dispatch_mod.needsRuntimeLock(request.method)) dispatch_mod.lockRuntime(self, io) else null;
        defer if (runtime_guard) |guard| guard.release();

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
        } else if (std.mem.eql(u8, request.method, "server/discover")) {
            try modern_ext.handleDiscover(self, io, allocator, request);
        } else if (std.mem.eql(u8, request.method, "subscriptions/listen")) {
            try listen_mod.handleListen(self, io, allocator, request);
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
        // After the reply: tell subscribers which runtime resources changed.
        if (resource_subscriptions.changesRuntimeState(request.method)) resource_subscriptions.publishUpdates(self, io, allocator);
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
                    self.client_capabilities = era.parseClientCapabilities(capabilities_val);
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

        // Every advertised capability is one the server honors on this
        // transport: no `*/list_changed` notification exists, and logging and
        // resource updates need a notification channel (absent over HTTP).
        var caps: std.json.ObjectMap = .empty;
        if (self.capabilities.tools) |t| {
            var tools_cap: std.json.ObjectMap = .empty;
            try tools_cap.put(response_allocator, "listChanged", .{ .bool = t.listChanged });
            try caps.put(response_allocator, "tools", .{ .object = tools_cap });
        }
        if (self.capabilities.resources) |r| {
            var res_cap: std.json.ObjectMap = .empty;
            try res_cap.put(response_allocator, "listChanged", .{ .bool = r.listChanged });
            try res_cap.put(response_allocator, "subscribe", .{ .bool = self.resourceSubscriptionsAdvertised() });
            try caps.put(response_allocator, "resources", .{ .object = res_cap });
        }
        if (self.capabilities.prompts) |p| {
            var prompts_cap: std.json.ObjectMap = .empty;
            try prompts_cap.put(response_allocator, "listChanged", .{ .bool = p.listChanged });
            try caps.put(response_allocator, "prompts", .{ .object = prompts_cap });
        }
        if (self.loggingAdvertised()) {
            try caps.put(response_allocator, "logging", .{ .object = .empty });
        }
        if (self.capabilities.completions != null) {
            try caps.put(response_allocator, "completions", .{ .object = .empty });
        }
        if (self.capabilities.tasks) |tasks| {
            // Only the task-management methods are projected. `tasks.requests`
            // (task-augmented requests such as tools/call) is never emitted:
            // zigars tools/call ignores `params.task`, so advertising it would
            // be a false capability claim (see `enableTasks`).
            var tasks_cap: std.json.ObjectMap = .empty;
            if (tasks.list != null) try tasks_cap.put(response_allocator, "list", .{ .object = .empty });
            if (tasks.cancel != null) try tasks_cap.put(response_allocator, "cancel", .{ .object = .empty });
            try caps.put(response_allocator, "tasks", .{ .object = tasks_cap });
        }
        try result.put(response_allocator, "capabilities", .{ .object = caps });

        try result.put(response_allocator, "serverInfo", try self.serverInfoValue(response_allocator));

        if (self.config.instructions) |inst| {
            try result.put(response_allocator, "instructions", .{ .string = inst });
        }
        try self.putTrustManifestMeta(response_allocator, &result);

        const response = jsonrpc.createResponse(request.id, .{ .object = result });
        try self.sendResponse(io, allocator, .{ .response = response });
    }

    /// The server's `Implementation` (name, version, and the optional title,
    /// description, website, and icons): `serverInfo` in the `initialize`
    /// result and `_meta["io.modelcontextprotocol/serverInfo"]` in every
    /// modern result. Containers live in `allocator` (a response arena).
    pub fn serverInfoValue(self: *const Self, allocator: std.mem.Allocator) !std.json.Value {
        var server_info: std.json.ObjectMap = .empty;
        try server_info.put(allocator, "name", .{ .string = self.config.name });
        try server_info.put(allocator, "version", .{ .string = self.config.version });
        if (self.config.title) |t| try server_info.put(allocator, "title", .{ .string = t });
        if (self.config.description) |d| try server_info.put(allocator, "description", .{ .string = d });
        if (self.config.websiteUrl) |u| try server_info.put(allocator, "websiteUrl", .{ .string = u });
        if (self.config.icons) |icons| try server_info.put(allocator, "icons", try iconsValue(allocator, icons));
        return .{ .object = server_info };
    }

    /// Links the connection-time trust manifest from `result._meta`. Vendor
    /// data stays out of the result's top level: the link is
    /// `_meta["dev.zigars/trustManifest"]`. No-op without a configured URI.
    pub fn putTrustManifestMeta(self: *const Self, allocator: std.mem.Allocator, result: *std.json.ObjectMap) !void {
        const uri = self.config.trustManifestUri orelse return;
        var trust_manifest: std.json.ObjectMap = .empty;
        try trust_manifest.put(allocator, "uri", .{ .string = uri });
        try trust_manifest.put(allocator, "mimeType", .{ .string = "application/json" });

        var meta: std.json.ObjectMap = .empty;
        try meta.put(allocator, trust_manifest_meta_key, .{ .object = trust_manifest });
        try result.put(allocator, "_meta", .{ .object = meta });
    }

    /// Protocol era of the request running on the calling thread; `handshake`
    /// outside a request (notification handling, startup).
    pub fn requestEra(self: *Self) ProtocolEra {
        const active = self.activeRequestSlot().* orelse return .handshake;
        return active.request_era.era;
    }

    /// Adds `ttlMs` and `cacheScope` to a cacheable result when the running
    /// request is modern; legacy results stay unchanged.
    fn putModernCacheHint(self: *Self, allocator: std.mem.Allocator, result: *std.json.ObjectMap, hint: era.CacheHint) !void {
        if (self.requestEra() != .modern) return;
        try era.putCacheHint(allocator, result, hint);
    }

    /// Sends `MissingRequiredClientCapabilityError` (-32021) for a modern
    /// request that needs a client capability it did not declare;
    /// `required_capabilities` is a `ClientCapabilities` object. No zigars
    /// request needs one today (elicitation falls back deterministically);
    /// this keeps the error shape in one place.
    pub fn sendMissingClientCapability(self: *Self, io: std.Io, allocator: std.mem.Allocator, id: types.RequestId, required_capabilities: std.json.Value) !void {
        return modern_ext.sendMissingClientCapability(self, io, allocator, id, required_capabilities);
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
    ///
    /// The order is deterministic: registration order (`tools` is an array
    /// hash map, and registration walks the manifest in a fixed order), the
    /// same for every request and every process with the same `--profile`, as
    /// MCP 2026-07-28 asks for client-side and prompt caching. A modern result
    /// carries cache hints and no `execution` member (removed in 2026-07-28).
    fn handleToolsList(self: *Self, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request) !void {
        // Translate internal outcomes into protocol-facing responses without leaking internal details.
        var response_arena = std.heap.ArenaAllocator.init(allocator);
        defer response_arena.deinit();
        const response_allocator = response_arena.allocator();
        const page = pagination.fromParams(request.params) catch return self.sendInvalidParams(io, allocator, request.id, pagination.invalid_cursor_message);
        const modern = self.requestEra() == .modern;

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

            // Schemas are complete JSON Schema objects owned by the tool
            // registration; emit them verbatim so no keyword is dropped.
            if (tool.inputSchema) |schema| {
                try tool_obj.put(response_allocator, "inputSchema", schema);
            } else {
                var input_schema: std.json.ObjectMap = .empty;
                try input_schema.put(response_allocator, "type", .{ .string = "object" });
                try tool_obj.put(response_allocator, "inputSchema", .{ .object = input_schema });
            }
            if (tool.outputSchema) |schema| try tool_obj.put(response_allocator, "outputSchema", schema);

            if (tool.annotations) |ann| {
                var ann_obj: std.json.ObjectMap = .empty;
                if (ann.title) |t| try ann_obj.put(response_allocator, "title", .{ .string = t });
                try ann_obj.put(response_allocator, "readOnlyHint", .{ .bool = ann.readOnlyHint });
                try ann_obj.put(response_allocator, "destructiveHint", .{ .bool = ann.destructiveHint });
                try ann_obj.put(response_allocator, "idempotentHint", .{ .bool = ann.idempotentHint });
                try ann_obj.put(response_allocator, "openWorldHint", .{ .bool = ann.openWorldHint });
                try tool_obj.put(response_allocator, "annotations", .{ .object = ann_obj });
            }

            // `execution` (task support) is legacy vocabulary; 2026-07-28 removed it.
            const execution = if (modern) null else tool.execution;
            if (execution) |exec| {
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
        try self.putModernCacheHint(response_allocator, &result, era.registry_hint);

        const response = jsonrpc.createResponse(request.id, .{ .object = result });
        try self.sendResponse(io, allocator, .{ .response = response });
    }

    /// Handles the tools call request and sends the JSON-RPC response or error.
    ///
    /// A 2026-07-28 call may end with an `InputRequiredResult` instead of the
    /// tool result (server/mrtr.zig): its `inputResponses` and `requestState`
    /// are checked before the tool runs (a state that fails verification is
    /// invalid params), and a tool that asks the client for input through the
    /// protocol helper gets the verified answer or leaves a pending input
    /// request that replaces its result.
    fn handleToolsCall(self: *Self, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request, request_correlation: *correlation.Context) !void {
        const tool_name = mcp.tools.getString(request.params, "name") orelse "";
        request_correlation.setToolName(tool_name);
        const arguments: ?std.json.Value = if (mcp.tools.getObject(request.params, "arguments")) |object| .{ .object = object } else null;

        if (self.tools.get(tool_name)) |tool| {
            var tool_arena = std.heap.ArenaAllocator.init(allocator);
            defer tool_arena.deinit();
            const tool_allocator = tool_arena.allocator();
            var exchange_arena = std.heap.ArenaAllocator.init(allocator);
            defer exchange_arena.deinit();
            var exchange: mrtr.Exchange = undefined;
            if (self.requestEra() == .modern) {
                exchange = .{
                    .target = mrtr.targetDigest(request.method, tool_name),
                    .key = self.mrtrKey(io),
                    .now_ms = wallClockMs(io),
                    .allocator = exchange_arena.allocator(),
                };
                switch (mrtr.parseEnvelope(request.params)) {
                    .invalid => |message| return self.sendInvalidParams(io, allocator, request.id, message),
                    .ok => |envelope| {
                        exchange.input_responses = envelope.input_responses;
                        if (envelope.request_state) |state| {
                            const key = exchange.key orelse return self.sendInvalidParams(io, allocator, request.id, "requestState cannot be verified: this server process has no request-state key");
                            switch (mrtr.verifyState(key, exchange.now_ms, exchange.target, state)) {
                                .invalid => |message| return self.sendInvalidParams(io, allocator, request.id, message),
                                .ok => |binding| exchange.verified_binding = binding,
                            }
                        }
                    },
                }
                if (self.activeRequestSlot().*) |*active| active.mrtr = &exchange;
            }
            defer if (self.activeRequestSlot().*) |*active| {
                active.mrtr = null;
            };
            const correlation_restore = self.installCorrelation(request_correlation);
            defer correlation_restore.restore();
            // Tool handlers touch shared runtime state, so they run under the
            // runtime lock; a handler releases it around blocking waits through
            // its cancellation token (see dispatch.beginBlocking).
            const runtime_guard = dispatch_mod.lockRuntime(self, io);
            const handler_result = tool.handler(tool.user_data, self, io, tool_allocator, arguments);
            runtime_guard.release();
            const tool_result = handler_result catch |err| {
                self.logWithCorrelation(io, request_correlation, "Tool handler failed");
                try self.sendToolHandlerErrorResponse(io, allocator, request, tool_name, err, request_correlation);
                return;
            };
            defer if (tool.deinit_result) |deinit_result| deinit_result(tool_allocator, tool_result);
            if (self.requestEra() == .modern) switch (exchange.outcome) {
                .none => {},
                .rejected => |message| return self.sendInvalidParams(io, allocator, request.id, message),
                .input_required => |pending| return self.sendInputRequired(io, allocator, request, pending, request_correlation),
            };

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
            // A retired id keeps the same error code but names its replacement call.
            var answer_arena = std.heap.ArenaAllocator.init(allocator);
            defer answer_arena.deinit();
            const retired = try retired_tools.answer(answer_arena.allocator(), tool_name);
            const error_response = if (retired) |found|
                jsonrpc.createErrorResponse(request.id, jsonrpc.ErrorCode.INVALID_PARAMS, found.message, found.data)
            else
                jsonrpc.createInvalidParams(request.id, "Tool not found");
            try self.sendResponse(io, allocator, .{ .error_response = error_response });
        }
    }

    /// Answers a 2026-07-28 call with an `InputRequiredResult` for `pending`
    /// (the correlation `_meta` included); `sendResponse` adds the serverInfo.
    fn sendInputRequired(self: *Self, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request, pending: mrtr.InputRequired, request_correlation: *const correlation.Context) !void {
        var response_arena = std.heap.ArenaAllocator.init(allocator);
        defer response_arena.deinit();
        const response_allocator = response_arena.allocator();
        var result = try mrtr.inputRequiredValue(response_allocator, pending);
        try request_correlation.putMeta(response_allocator, &result);
        self.logWithCorrelation(io, request_correlation, "Answered with input_required");
        const response = jsonrpc.createResponse(request.id, .{ .object = result });
        try self.sendResponse(io, allocator, .{ .response = response });
    }

    /// The per-process `requestState` key, drawn from secure randomness on
    /// first use; null when the platform cannot supply it.
    fn mrtrKey(self: *Self, io: std.Io) ?[mrtr.key_len]u8 {
        {
            dispatch_mod.lockProtocol(self);
            defer dispatch_mod.unlockProtocol(self);
            if (self.mrtr_key) |key| return key;
        }
        // Drawn outside the spin lock; the first key stored wins.
        var fresh: [mrtr.key_len]u8 = undefined;
        io.randomSecure(&fresh) catch return null;
        dispatch_mod.lockProtocol(self);
        defer dispatch_mod.unlockProtocol(self);
        if (self.mrtr_key) |key| return key;
        self.mrtr_key = fresh;
        return fresh;
    }

    /// Answers a protocol helper request from a tool running for a 2026-07-28
    /// request (server/mrtr.zig). The helper must name its `input_key`, the
    /// request must be a `tools/call`, and the client must have declared the
    /// feature for this request (form-mode elicitation); otherwise the helper
    /// is `unsupported` and the tool takes its fallback.
    pub fn resolveModernInput(self: *Self, allocator: std.mem.Allocator, request: app_ports.ProtocolRequest) !app_ports.ProtocolResponse {
        const active = self.activeRequestSlot().* orelse return modernInputUnsupported(protocol_client.modern_unsupported_reason);
        const exchange = active.mrtr orelse return modernInputUnsupported(protocol_client.modern_unsupported_reason);
        if (request.input_key.len == 0) return modernInputUnsupported(protocol_client.modern_unsupported_reason);
        const declared = switch (request.feature) {
            .elicitation => mrtr.supportsFormElicitation(active.request_era.client_capabilities),
        };
        if (!declared) return modernInputUnsupported("the MCP 2026-07-28 request did not declare form-mode elicitation in io.modelcontextprotocol/clientCapabilities");
        return mrtr.resolve(exchange, allocator, request);
    }

    fn modernInputUnsupported(reason: []const u8) app_ports.ProtocolResponse {
        return .{ .supported = false, .used = false, .status = .unsupported, .unavailable_reason = reason };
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
        try self.putModernCacheHint(response_allocator, &result, era.resource_list_hint);

        const response = jsonrpc.createResponse(request.id, .{ .object = result });
        try self.sendResponse(io, allocator, .{ .response = response });
    }

    /// Handles the resources read request and sends the JSON-RPC response or error.
    ///
    /// Every handler call runs against a per-request arena, mirroring the
    /// `tool_arena` in `handleToolsCall`: resource builders assemble transient
    /// `std.json` trees (and the dynamic handler parses source files) before
    /// serializing them to owned text, and those intermediates have no
    /// individual owner. The registered deinit contracts
    /// (`resource_content_deinits`, `dynamic_resource_deinit`) still run against
    /// the same arena allocator so a handler's documented cleanup stays coherent;
    /// the arena then reclaims everything else at the end of the request.
    fn handleResourcesRead(self: *Self, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request) !void {
        const uri = mcp.tools.getString(request.params, "uri") orelse "";

        var resource_arena = std.heap.ArenaAllocator.init(allocator);
        defer resource_arena.deinit();
        const resource_allocator = resource_arena.allocator();

        if (self.resources.get(uri)) |resource| {
            const content = resource.handler(resource.user_data, io, resource_allocator, uri) catch |err| {
                const error_response = jsonrpc.createInternalError(request.id, try resourceHandlerErrorValue(resource_allocator, uri, err));
                try self.sendResponse(io, allocator, .{ .error_response = error_response });
                return;
            };
            defer if (self.resource_content_deinits.get(uri)) |deinit_content| deinit_content(resource_allocator, content);
            try self.sendResourceContents(io, allocator, resource_allocator, request.id, uri, content);
        } else if (self.dynamic_resource_handler) |handler| {
            const content = handler(self.dynamic_resource_user_data, io, resource_allocator, uri) catch |err| {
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
                _ = try resourceHandlerErrorValue(resource_allocator, uri, err);
                const error_response = jsonrpc.createInvalidParams(request.id, "Dynamic resource not found or could not be read");
                try self.sendResponse(io, allocator, .{ .error_response = error_response });
                return;
            };
            defer if (self.dynamic_resource_deinit) |deinit_content| deinit_content(resource_allocator, content);
            try self.sendResourceContents(io, allocator, resource_allocator, request.id, uri, content);
        } else {
            const error_response = jsonrpc.createInvalidParams(request.id, "Resource not found");
            try self.sendResponse(io, allocator, .{ .error_response = error_response });
        }
    }

    /// Projects one resource content block into a `resources/read` result and
    /// sends it. The JSON containers live in `response_allocator` (the request
    /// arena); `allocator` is only used for serialization in `sendResponse`.
    fn sendResourceContents(
        self: *Self,
        io: std.Io,
        allocator: std.mem.Allocator,
        response_allocator: std.mem.Allocator,
        id: types.RequestId,
        uri: []const u8,
        content: mcp.resources.ResourceContent,
    ) !void {
        var contents_array: std.json.Array = .init(response_allocator);
        var content_obj: std.json.ObjectMap = .empty;
        try content_obj.put(response_allocator, "uri", .{ .string = uri });
        if (content.text) |text| try content_obj.put(response_allocator, "text", .{ .string = text });
        if (content.blob) |blob| try content_obj.put(response_allocator, "blob", .{ .string = blob });
        if (content.mimeType) |mime| try content_obj.put(response_allocator, "mimeType", .{ .string = mime });
        try contents_array.append(.{ .object = content_obj });

        var result: std.json.ObjectMap = .empty;
        try result.put(response_allocator, "contents", .{ .array = contents_array });
        try self.putModernCacheHint(response_allocator, &result, era.resourceReadHint(uri));

        const response = jsonrpc.createResponse(id, .{ .object = result });
        try self.sendResponse(io, allocator, .{ .response = response });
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
        try self.putModernCacheHint(response_allocator, &result, era.registry_hint);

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
        try self.putModernCacheHint(response_allocator, &result, era.registry_hint);

        const response = jsonrpc.createResponse(request.id, .{ .object = result });
        try self.sendResponse(io, allocator, .{ .response = response });
    }

    /// Handles the prompts get request and sends the JSON-RPC response or error.
    fn handlePromptsGet(self: *Self, io: std.Io, allocator: std.mem.Allocator, request: jsonrpc.Request) !void {
        // Translate internal outcomes into protocol-facing responses without leaking internal details.
        const prompt_name = mcp.tools.getString(request.params, "name") orelse "";
        const arguments: ?std.json.Value = if (mcp.tools.getObject(request.params, "arguments")) |object| .{ .object = object } else null;

        if (self.prompts.get(prompt_name)) |prompt| {
            // Same per-request arena contract as resources/read: the prompt
            // handler and the response projection share one arena, and the
            // registered deinit contract runs against it before it is released.
            var response_arena = std.heap.ArenaAllocator.init(allocator);
            defer response_arena.deinit();
            const response_allocator = response_arena.allocator();

            const messages = prompt.handler(prompt.user_data, io, response_allocator, arguments) catch |err| {
                const error_response = jsonrpc.createInternalError(request.id, try promptHandlerErrorValue(response_allocator, prompt_name, err));
                try self.sendResponse(io, allocator, .{ .error_response = error_response });
                return;
            };
            defer if (self.prompt_message_deinits.get(prompt_name)) |deinit_messages| deinit_messages(response_allocator, messages);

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
        const level = era.parseLogLevel(level_json.string) orelse {
            return self.sendInvalidParams(io, allocator, request.id, "Unsupported logging level");
        };
        @atomicStore(protocol.LogLevel, &self.log_level, level, .monotonic);

        const result: std.json.ObjectMap = .empty;
        const response = jsonrpc.createResponse(request.id, .{ .object = result });
        try self.sendResponse(io, allocator, .{ .response = response });
    }

    /// Sends a JSON-RPC invalid-params error, using the allocator only for serialization.
    pub fn sendInvalidParams(self: *Self, io: std.Io, allocator: std.mem.Allocator, id: types.RequestId, message: []const u8) !void {
        const error_response = jsonrpc.createInvalidParams(id, message);
        try self.sendResponse(io, allocator, .{ .error_response = error_response });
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
        const modern = era.notificationIsModern(notification.params);
        if (modern and std.mem.eql(u8, notification.method, "notifications/initialized")) {
            // 2026-07-28 has no handshake; a modern-tagged one must not drive
            // the legacy lifecycle.
            self.logWithCorrelation(io, &notification_correlation, "Ignoring legacy-only notification tagged with MCP 2026-07-28 _meta");
        } else if (std.mem.eql(u8, notification.method, "notifications/initialized")) {
            // Honor the lifecycle transition only from .initializing (LOW-2). A
            // notifications/initialized that arrives before a successful
            // initialize (state == .uninitialized) — or after shutdown — must not
            // force the server to .ready with default client_info/capabilities.
            if (self.state == .initializing) {
                self.state = .ready;
                if (self.notification_stream and self.loggingAdvertised()) self.log_forwarding.store(true, .release);
                self.logWithCorrelation(io, &notification_correlation, "Server initialized and ready");
            } else {
                self.logWithCorrelation(io, &notification_correlation, "Ignoring notifications/initialized outside initializing state");
            }
        } else if (std.mem.eql(u8, notification.method, "notifications/cancelled")) {
            self.handleCancellationNotification(io, notification, &notification_correlation);
            self.logWithCorrelation(io, &notification_correlation, "Cancellation notification received");
        } else if (std.mem.eql(u8, notification.method, "notifications/roots/list_changed")) {
            // Roots are deprecated (2026-07-28): zigars never asks for them;
            // the workspace is `--workspace` and paths are tool arguments.
            self.logWithCorrelation(io, &notification_correlation, "Ignoring notifications/roots/list_changed: zigars does not use client roots");
        }
    }

    /// Handles successful peer responses by clearing pending request bookkeeping.
    pub fn handleResponse(self: *Self, response: jsonrpc.Response) void {
        const id = switch (response.id) {
            .integer => |i| i,
            .string => return,
        };
        self.forgetOutboundRequest(id);
    }

    /// Handles peer error responses by clearing pending request bookkeeping and logging.
    pub fn handleErrorResponse(self: *Self, io: std.Io, err: jsonrpc.ErrorResponse) void {
        // Translate internal outcomes into protocol-facing responses without leaking internal details.
        if (err.id) |id| {
            const int_id = switch (id) {
                .integer => |i| i,
                .string => return,
            };
            self.forgetOutboundRequest(int_id);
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
        if (@backingInt(level) < @backingInt(@atomicLoad(protocol.LogLevel, &self.log_level, .monotonic))) return;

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

    /// Sends elicitation/create when supported; otherwise returns a structured fallback.
    pub fn tryElicitationCreate(self: *Self, io: std.Io, allocator: std.mem.Allocator, params: std.json.Value) !std.json.Value {
        return protocol_client.tryElicitationCreate(self, io, allocator, params);
    }

    /// Sends a protocol helper request to the active client and waits for its matching JSON-RPC response.
    pub fn requestClientProtocol(self: *Self, io: std.Io, allocator: std.mem.Allocator, request: app_ports.ProtocolRequest) !app_ports.ProtocolResponse {
        return protocol_client.requestClientProtocol(self, io, allocator, request);
    }

    /// Emits the resource updated notification through the active transport:
    /// for the legacy subscription when `subscription_id` is null, else on the
    /// `subscriptions/listen` stream with that id (tagged in `_meta`).
    pub fn notifyResourceUpdated(self: *Self, io: std.Io, allocator: std.mem.Allocator, uri: []const u8, subscription_id: ?types.RequestId) !void {
        // Keep resource response shaping centralized so capability contracts remain stable.
        var response_arena = std.heap.ArenaAllocator.init(allocator);
        defer response_arena.deinit();
        const response_allocator = response_arena.allocator();

        var params: std.json.ObjectMap = .empty;
        if (subscription_id) |id| try params.put(response_allocator, "_meta", try listen_mod.subscriptionMeta(response_allocator, id));
        try params.put(response_allocator, "uri", .{ .string = uri });
        try self.sendNotification(io, allocator, "notifications/resources/updated", .{ .object = params });
    }

    /// Longest `data` string a forwarded log line carries.
    const max_forwarded_log_bytes: usize = 2048;

    /// Whether a log line at `level` passes the client's `logging/setLevel` threshold.
    pub fn logLevelEnabled(self: *const Self, level: protocol.LogLevel) bool {
        return @backingInt(level) >= @backingInt(@atomicLoad(protocol.LogLevel, &self.log_level, .monotonic));
    }

    /// Where `forwardLog` sends a log line.
    pub const LogRoute = enum {
        /// Nowhere.
        drop,
        /// To the legacy session, filtered by `logging/setLevel`.
        session,
        /// To the 2026-07-28 request running on the calling thread, which
        /// asked for it with `_meta["io.modelcontextprotocol/logLevel"]`.
        request,
    };

    /// Where a log line at `level` goes right now (see `forwardLog`). A thread
    /// handling a 2026-07-28 request never feeds the legacy session: its lines
    /// reach only that request, and only when it carries a log level the line
    /// meets, its response is not yet out, and the transport carries
    /// notifications. Any other thread (a legacy request, a ZLS reader, the
    /// dispatcher between requests) feeds the legacy session as before.
    pub fn logRoute(self: *const Self, level: protocol.LogLevel) LogRoute {
        if (self.ownActiveRequest()) |active| {
            if (active.request_era.era == .modern) {
                const threshold = active.request_era.log_level orelse return .drop;
                if (active.responded or !self.loggingAdvertised()) return .drop;
                return if (@backingInt(level) >= @backingInt(threshold)) .request else .drop;
            }
        }
        return if (self.log_forwarding.load(.acquire) and self.logLevelEnabled(level)) .session else .drop;
    }

    /// Whether `forwardLog` would send a line at `level` right now.
    pub fn wantsLog(self: *const Self, level: protocol.LogLevel) bool {
        return self.logRoute(level) != .drop;
    }

    /// The request the calling thread is handling, or null. A tool worker
    /// reads its own slot; any other thread reads the server-wide slot only
    /// when it installed the request itself (see `currentCorrelation`), so a
    /// ZLS reader thread never reads the dispatcher's request.
    fn ownActiveRequest(self: *const Self) ?ActiveRequest {
        if (dispatch_mod.currentWorker(self)) |worker| return worker.active_request;
        if (tls_correlation_owner != @as(*const anyopaque, self)) return null;
        return self.active_request;
    }

    /// Sends one runtime log line (ZLS session, document sync, startup
    /// warnings) to the client as `notifications/message` with `logger` set to
    /// `zigars/<component>`. Callable from any thread. Where it goes follows
    /// `logRoute`: the legacy session once the handshake completed on a
    /// notification stream and the line passes `logging/setLevel`, or the
    /// 2026-07-28 request running on this thread when it set a log level the
    /// line meets (request-scoped, before that request's response). A modern
    /// request without `io.modelcontextprotocol/logLevel` never gets one.
    /// Builds the frame in a stack buffer, so it never touches the request
    /// allocators, and writes it under the send mutex only while the message
    /// loop still runs. Its audit record carries a request correlation only
    /// when the calling thread is the one handling that request (see
    /// `currentCorrelation`); a line from a ZLS reader thread has none.
    /// Per-request protocol tracing (`log`) is never forwarded.
    pub fn forwardLog(self: *Self, io: std.Io, level: protocol.LogLevel, component: []const u8, message: []const u8) void {
        const route = self.logRoute(level);
        if (route == .drop) return;
        var buffer: [16 * 1024]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&buffer);
        const allocator = fixed.allocator();
        var logger_buffer: [96]u8 = undefined;
        const logger = std.fmt.bufPrint(&logger_buffer, "zigars/{s}", .{component[0..@min(component.len, 64)]}) catch "zigars";
        var params: std.json.ObjectMap = .empty;
        params.put(allocator, "level", .{ .string = level.toString() }) catch return;
        params.put(allocator, "logger", .{ .string = logger }) catch return;
        params.put(allocator, "data", .{ .string = utf8Prefix(message, max_forwarded_log_bytes) }) catch return;
        const notification: jsonrpc.Message = .{ .notification = jsonrpc.createNotification("notifications/message", .{ .object = params }) };
        const json = jsonrpc.serializeMessage(allocator, notification) catch return;
        self.appendAudit(allocator, self.auditEventForOutboundMessage(notification, json));
        self.dispatch.send_mutex.lockUncancelable(io);
        defer self.dispatch.send_mutex.unlock(io);
        if (route == .session and !self.log_forwarding.load(.acquire)) return;
        const t = self.transport orelse return;
        t.send(io, self.log_send_allocator orelse return, json) catch {};
    }

    /// Serializes a JSON-RPC message and writes it through the active transport.
    ///
    /// stdout is reserved for this JSON-RPC frame; serialize/send failures are
    /// logged to stderr and swallowed rather than propagated, so one bad write
    /// never aborts request handling. With no transport set the message is
    /// silently dropped (e.g. during teardown).
    ///
    /// The result of a modern (2026-07-28) request is stamped here, in one
    /// place for every method: `resultType: "complete"` and
    /// `_meta["io.modelcontextprotocol/serverInfo"]` (see `era.stampResult`).
    /// Legacy results and every error response go out as built.
    pub fn sendResponse(self: *Self, io: std.Io, allocator: std.mem.Allocator, message: jsonrpc.Message) !void {
        // Keep this logic centralized so callers observe one consistent behavior path.
        if (self.transport) |t| {
            var stamp_arena = std.heap.ArenaAllocator.init(allocator);
            defer stamp_arena.deinit();
            const outbound = self.modernProjection(stamp_arena.allocator(), message) catch blk: {
                self.logError(io, "Failed to stamp a 2026-07-28 result; sending it unstamped");
                break :blk message;
            };
            const json = jsonrpc.serializeMessage(allocator, outbound) catch {
                self.logError(io, "Failed to serialize response");
                return;
            };
            defer allocator.free(json);
            self.appendAudit(allocator, self.auditEventForOutboundMessage(outbound, json));
            // Flag a worker's own response before it can reach the client, so a
            // cancel the client sends after seeing it is classified as late.
            if (dispatch_mod.currentWorker(self)) |worker| dispatch_mod.noteResponse(worker, message);
            // Request-scoped log lines stop once the request is answered.
            self.noteActiveResponse(message);
            // The dispatcher and a tool worker both write; one frame at a time.
            self.dispatch.send_mutex.lockUncancelable(io);
            defer self.dispatch.send_mutex.unlock(io);
            t.send(io, allocator, json) catch {
                self.logError(io, "Failed to send response");
                return;
            };
        }
    }

    /// Marks the request running on this thread answered when `message` is
    /// its response or error.
    fn noteActiveResponse(self: *Self, message: jsonrpc.Message) void {
        const id = switch (message) {
            .response => |response| correlation.RequestId.from(response.id),
            .error_response => |err| correlation.RequestId.fromOptional(err.id),
            else => return,
        };
        const slot = self.activeRequestSlot();
        if (slot.*) |*active| {
            if (id.eql(active.request_id)) active.responded = true;
        }
    }

    /// `message` as the client sees it: the stamped result when it answers the
    /// modern request running on this thread, else `message` unchanged. New
    /// containers live in `allocator` (an arena freed after the send).
    fn modernProjection(self: *Self, allocator: std.mem.Allocator, message: jsonrpc.Message) !jsonrpc.Message {
        const response = switch (message) {
            .response => |value| value,
            else => return message,
        };
        const active = self.activeRequestSlot().* orelse return message;
        if (active.request_era.era != .modern) return message;
        if (!correlation.RequestId.from(response.id).eql(active.request_id)) return message;
        const stamped = try era.stampResult(allocator, response.result, try self.serverInfoValue(allocator));
        return .{ .response = jsonrpc.createResponse(response.id, stamped) };
    }

    /// Classifies and applies an MCP cancellation notification: to the running
    /// tool worker or a queued call (via the dispatcher), else to the request
    /// active on this thread, else as a late cancel of a completed request.
    fn handleCancellationNotification(self: *Self, io: std.Io, notification: jsonrpc.Notification, notification_correlation: *const correlation.Context) void {
        // Translate internal outcomes into protocol-facing responses without leaking internal details.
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
        var method_buf: [64]u8 = undefined;
        const listen_closed = if (cancellationTargetRequestId(notification.params)) |raw_id| listen_mod.cancel(self, raw_id) else false;
        if (listen_closed) {
            // An open subscriptions/listen stream ends here, with no response.
            status = "subscription_closed";
            target_method = "subscriptions/listen";
        } else if (dispatch_mod.cancelTarget(self, io, target_id, reason)) |route| {
            target_method = "tools/call";
            status = switch (route) {
                .running => "requested_active",
                .queued => "requested_queued",
                .answered => "completed_late",
            };
        } else if (self.activeRequestSlot().*) |active| {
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
            if (self.completedRequestMethod(target_id, &method_buf)) |method| {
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
            .ok = std.mem.eql(u8, status, "requested_active") or std.mem.eql(u8, status, "requested_queued") or std.mem.eql(u8, status, "completed_late") or listen_closed,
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
        const active = self.currentCorrelation();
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
        dispatch_mod.lockProtocol(self);
        defer dispatch_mod.unlockProtocol(self);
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

    /// Finds the method for a recently completed request id, if still retained,
    /// copying it into `buf` because a worker may reuse the ring slot afterwards.
    fn completedRequestMethod(self: *Self, request_id: correlation.RequestId, buf: *[64]u8) ?[]const u8 {
        // Keep this logic centralized so callers observe one consistent behavior path.
        dispatch_mod.lockProtocol(self);
        defer dispatch_mod.unlockProtocol(self);
        const retained: usize = @intCast(@min(self.completed_request_count, @as(u64, self.completed_requests.len)));
        var offset: usize = 0;
        while (offset < retained) : (offset += 1) {
            const index: usize = @intCast((self.completed_request_count - 1 - @as(u64, offset)) % @as(u64, self.completed_requests.len));
            const slot = &self.completed_requests[index];
            if (requestIdEqual(slot.request_id, request_id)) {
                @memcpy(buf[0..slot.method_len], slot.method[0..slot.method_len]);
                return buf[0..slot.method_len];
            }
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
    /// Joins the W3C trace a request declared in `params._meta` (`traceparent`,
    /// `tracestate`, `baggage`; either era). The request's own span id is
    /// random so spans of separate zigars processes in one trace stay
    /// distinct. Malformed values are ignored, with a stderr note.
    fn adoptRequestTrace(self: *Self, io: std.Io, context: *correlation.Context, params: ?std.json.Value) void {
        const trace = correlation.traceFromParams(params);
        if (trace.ignored_malformed) self.logWithCorrelation(io, context, "Ignored malformed W3C trace context in request _meta");
        var span_id = context.span_id;
        if (trace.traceparent != null) {
            for (0..4) |_| {
                var bytes: [correlation.span_id_len / 2]u8 = undefined;
                io.random(&bytes);
                span_id = correlation.spanIdFromBytes(bytes) orelse continue;
                break;
            }
        }
        context.adoptTrace(trace, span_id);
    }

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

    /// Writes diagnostic text to stderr when stdio transport owns the error
    /// stream; serialized so lines from the dispatcher, reader, and worker never interleave.
    pub fn log(self: *Self, io: std.Io, message: []const u8) void {
        if (self.stdio_transport) |t| {
            self.dispatch.log_mutex.lockUncancelable(io);
            defer self.dispatch.log_mutex.unlock(io);
            t.writeStderr(io, message);
        }
    }

    /// Formats a server log error message without taking ownership of the input text.
    pub fn logError(self: *Self, io: std.Io, message: []const u8) void {
        var buf: [512]u8 = undefined;
        const formatted = std.fmt.bufPrint(&buf, "ERROR: {s}", .{message}) catch message;
        self.log(io, formatted);
    }
};

/// Longest prefix of `text` within `max_len` bytes that does not end inside a
/// UTF-8 sequence.
fn utf8Prefix(text: []const u8, max_len: usize) []const u8 {
    if (text.len <= max_len) return text;
    var end = max_len;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

/// Projects `Icon` values into the MCP JSON shape (`src`, optional `mimeType`,
/// `sizes`, and `theme`). The containers live in `allocator` (a response arena).
fn iconsValue(allocator: std.mem.Allocator, icons: []const types.Icon) !std.json.Value {
    var array: std.json.Array = .init(allocator);
    for (icons) |icon| {
        var obj: std.json.ObjectMap = .empty;
        try obj.put(allocator, "src", .{ .string = icon.src });
        if (icon.mimeType) |mime| try obj.put(allocator, "mimeType", .{ .string = mime });
        if (icon.sizes) |sizes| {
            var sizes_array: std.json.Array = .init(allocator);
            for (sizes) |size| try sizes_array.append(.{ .string = size });
            try obj.put(allocator, "sizes", .{ .array = sizes_array });
        }
        if (icon.theme) |theme| try obj.put(allocator, "theme", .{ .string = @tagName(theme) });
        try array.append(.{ .object = obj });
    }
    return .{ .array = array };
}

/// Returns whether a request handled on the dispatcher (or HTTP) thread can
/// cooperatively observe cancellation.
fn isCancellableMethod(method: []const u8) bool {
    _ = method;
    // Requests handled on the dispatcher thread block that thread, so a
    // notifications/cancelled for them cannot be read until they return; they
    // get no live token. Cancellable tools/call requests run on a tool worker
    // instead and adopt the worker's dispatcher-controlled token. Runtime jobs
    // remain cancellable through tasks/cancel.
    return false;
}

/// Extracts the target request id from an MCP cancellation notification.
fn cancellationTargetId(params: ?std.json.Value) ?correlation.RequestId {
    return correlation.RequestId.from(cancellationTargetRequestId(params) orelse return null);
}

/// The JSON-RPC `requestId` a cancellation notification names, borrowed from `params`.
fn cancellationTargetRequestId(params: ?std.json.Value) ?types.RequestId {
    const value = params orelse return null;
    if (value != .object) return null;
    const raw_id = value.object.get("requestId") orelse return null;
    return switch (raw_id) {
        .integer => |integer| .{ .integer = integer },
        .string => |string| .{ .string = string },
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
    return left.eql(right);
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

/// Wall-clock milliseconds since the Unix epoch (`requestState` expiry).
fn wallClockMs(io: std.Io) i64 {
    const ms = @divTrunc(std.Io.Clock.now(.real, io).nanoseconds, std.time.ns_per_ms);
    return std.math.cast(i64, ms) orelse 0;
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
