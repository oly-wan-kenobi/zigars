//! ZLS gateway: port facade over the live ZLS session.
//! Adapts the session/document/client layer to the ZlsGateway port vtable
//! consumed by use-case code. All file arguments are resolved through the
//! workspace sandbox before reaching the document layer.
//!
//! Every operation that needs ZLS (capability, sync, request, published
//! diagnostics) first makes sure the session is ready, which restarts a ZLS
//! that exited, within the session's consecutive-failure budget. Document
//! status and close never start ZLS: they only read or drop tracked state.
const std = @import("std");

const ports = @import("../../app/ports.zig");
const zls_session = @import("session.zig");
const uri_util = @import("uri.zig");
const DocumentState = @import("documents.zig").DocumentState;
const LspClient = @import("client.zig").LspClient;
const Workspace = @import("../workspace/workspace.zig").Workspace;

/// Concrete ZlsGateway implementation backed by a live ZLS process and document state.
/// All slot/state pointers are borrowed — the caller (bootstrap/runtime composition)
/// owns the storage and must outlive the Gateway.
pub const Gateway = struct {
    allocator: std.mem.Allocator,
    workspace: *Workspace,
    state: *zls_session.State,
    slots: zls_session.Slots,
    config: zls_session.Config,
    request_counter: ?*usize = null,
    cancellation_token: ?ports.CancellationToken = null,

    const Self = @This();

    /// Construction settings for a gateway; slot pointers are borrowed.
    pub const Options = struct {
        allocator: std.mem.Allocator,
        workspace: *Workspace,
        state: *zls_session.State,
        slots: zls_session.Slots = .{},
        config: zls_session.Config,
        request_counter: ?*usize = null,
        cancellation_token: ?ports.CancellationToken = null,
    };

    /// Stores borrowed workspace/session pointers and request counter.
    pub fn init(options: Options) Self {
        // Capture all required dependencies up front so later calls can stay predictable.
        return .{
            .allocator = options.allocator,
            .workspace = options.workspace,
            .state = options.state,
            .slots = options.slots,
            .config = options.config,
            .request_counter = options.request_counter,
            .cancellation_token = options.cancellation_token,
        };
    }

    /// Exposes this gateway through the ZlsGateway vtable.
    pub fn port(self: *Self) ports.ZlsGateway {
        // Keep this logic centralized so callers observe one consistent behavior path.
        return .{
            .ptr = self,
            .vtable = &.{
                .capability = capability,
                .sync = sync,
                .request = request,
                .diagnostics = diagnostics,
                .published_diagnostics = publishedDiagnostics,
                .document_status = documentStatus,
                .close = close,
                .session_status = sessionStatus,
            },
        };
    }

    /// Restarts ZLS when it is not running. A failed restart (missing binary,
    /// failed handshake, exhausted restart budget) is `Unavailable`: it says
    /// nothing about the caller's file, whatever the underlying error was.
    fn ensureReady(self: *Self) ports.PortError!void {
        zls_session.ensureReady(self.state, self.slots, self.config) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Unavailable,
        };
    }

    /// Queries a named LSP capability from the initialize response of the
    /// running session, restarting ZLS first when it has exited. Returns
    /// Unavailable when ZLS cannot be started or the response is absent.
    fn capability(ptr: *anyopaque, request_value: ports.ZlsCapabilityRequest) ports.PortError!ports.ZlsCapabilityResult {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const self: *Self = @ptrCast(@alignCast(ptr));
        try self.ensureReady();
        if (self.state.client == null) return error.Unavailable;
        const response = self.state.initialize_response orelse return error.Unavailable;
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, response, .{}) catch return error.Unavailable;
        defer parsed.deinit();
        const result = responseResult(parsed.value) orelse return error.Unavailable;
        const result_obj = switch (result) {
            .object => |object| object,
            else => return error.Unavailable,
        };
        const caps = switch (result_obj.get("capabilities") orelse .null) {
            .object => |object| object,
            else => return error.Unavailable,
        };
        const value = caps.get(request_value.capability) orelse return .{
            .capability = request_value.capability,
            .supported = false,
            .basis = "initialize_response",
        };
        return .{
            .capability = request_value.capability,
            .supported = switch (value) {
                .bool => |supported| supported,
                .object, .array => true,
                else => false,
            },
            .basis = "initialize_response",
        };
    }

    /// Syncs a file with ZLS: with content → syncText (dirty); without → ensureOpen (disk).
    /// Ensures session readiness before the sync; resolves the file path through workspace.
    fn sync(ptr: *anyopaque, allocator: std.mem.Allocator, request_value: ports.ZlsSyncRequest) ports.PortError!ports.ZlsSyncResult {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const self: *Self = @ptrCast(@alignCast(ptr));
        if (self.isCancelled()) return error.Cancelled;
        try self.ensureReady();
        const client = self.state.client orelse return error.Unavailable;
        const doc_state = self.state.documents orelse return error.Unavailable;
        client.setNotificationToken(self.cancellation_token);
        defer client.setNotificationToken(null);
        const resolved = self.workspace.resolve(request_value.file) catch |err| return mapZlsError(err);
        defer self.allocator.free(resolved);
        const uri = if (request_value.content) |content|
            doc_state.syncText(client, resolved, content, allocator) catch |err| return mapZlsError(err)
        else
            doc_state.ensureOpen(client, resolved, allocator) catch |err| return mapZlsError(err);
        return .{
            .uri = uri,
            .basis = if (request_value.content != null) "sync_text" else "ensure_open",
            .owns_uri = true,
            .version = doc_state.versionForUri(uri) orelse 0,
        };
    }

    /// The document state to read or close: the live session's, or the one
    /// kept in the slot for replay while ZLS is down.
    fn trackedDocuments(self: *Self) ?*DocumentState {
        if (self.state.documents) |docs| return docs;
        const slot = self.slots.documents orelse return null;
        return if (slot.*) |*docs| docs else null;
    }

    /// Reports the tracked state of one document. Reads only: no sync, no
    /// restart, nothing sent to ZLS, so it is safe while another call waits
    /// on ZLS (DocumentState guards its own map).
    fn documentStatus(ptr: *anyopaque, allocator: std.mem.Allocator, request_value: ports.ZlsDocumentRequest) ports.PortError!ports.ZlsDocumentStatus {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const resolved = self.workspace.resolve(request_value.file) catch |err| return mapZlsError(err);
        defer self.allocator.free(resolved);
        const uri = uri_util.pathToUri(allocator, resolved) catch return error.OutOfMemory;
        var result: ports.ZlsDocumentStatus = .{
            .uri = uri,
            .owns_uri = true,
            .session_running = self.state.running(),
        };
        const doc_state = self.trackedDocuments() orelse return result;
        if (doc_state.statusForUri(uri)) |status| {
            result.open = true;
            result.version = status.version;
            result.dirty = status.dirty;
            result.content_hash = status.content_hash;
            result.retained_bytes = status.content_bytes;
            result.open_documents = status.open_documents;
            result.max_open_documents = status.max_open_documents;
        } else {
            const summary = doc_state.summary();
            result.open_documents = summary.open_documents;
            result.max_open_documents = summary.max_open_documents;
        }
        return result;
    }

    /// Closes one document: drops its tracked state and retained unsaved
    /// text, and sends didClose when ZLS is running. Never starts ZLS.
    fn close(ptr: *anyopaque, allocator: std.mem.Allocator, request_value: ports.ZlsDocumentRequest) ports.PortError!ports.ZlsDocumentCloseResult {
        const self: *Self = @ptrCast(@alignCast(ptr));
        if (self.isCancelled()) return error.Cancelled;
        const resolved = self.workspace.resolve(request_value.file) catch |err| return mapZlsError(err);
        defer self.allocator.free(resolved);
        const uri = uri_util.pathToUri(allocator, resolved) catch return error.OutOfMemory;
        const doc_state = self.trackedDocuments() orelse return .{ .uri = uri, .owns_uri = true };
        const client: ?*LspClient = if (self.state.client) |live| (if (live.isRunning()) live else null) else null;
        if (client) |live| live.setNotificationToken(self.cancellation_token);
        defer if (client) |live| live.setNotificationToken(null);
        const was_open = doc_state.close(client, uri);
        return .{
            .uri = uri,
            .was_open = was_open,
            .notified = was_open and client != null,
            .owns_uri = true,
        };
    }

    /// Live session state, including the outcome of a restart this call made.
    fn sessionStatus(ptr: *anyopaque) ports.ZlsSessionStatus {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return .{
            .status = self.state.status,
            .last_failure = self.state.last_failure,
            .restart_attempts = self.state.restart_attempts,
            .running = self.state.running(),
        };
    }

    /// Syncs a file like `sync`, then returns the `textDocument/publishDiagnostics`
    /// notification ZLS pushes for it. If the sync sent ZLS a new version of the
    /// document (a didOpen or didChange), only a notification that arrives after
    /// the sync counts; if the document was already open and unchanged, the cached
    /// one does. A notification that names an older document version than the
    /// one synced never counts: it was computed for text the document no longer
    /// has. Either way it waits up to the request timeout for one to arrive.
    /// For ZLS builds that publish diagnostics instead of answering pull requests.
    fn publishedDiagnostics(ptr: *anyopaque, allocator: std.mem.Allocator, request_value: ports.ZlsSyncRequest) ports.PortError!ports.ZlsResponse {
        const self: *Self = @ptrCast(@alignCast(ptr));
        if (self.isCancelled()) return error.Cancelled;
        try self.ensureReady();
        const client = self.state.client orelse return error.Unavailable;
        const doc_state = self.state.documents orelse return error.Unavailable;
        client.setNotificationToken(self.cancellation_token);
        defer client.setNotificationToken(null);
        const resolved = self.workspace.resolve(request_value.file) catch |err| return mapZlsError(err);
        defer self.allocator.free(resolved);
        const uri = doc_state.uriForPath(self.allocator, resolved) catch |err| return mapZlsError(err);
        defer self.allocator.free(uri);
        const version_before = doc_state.versionForUri(uri);
        const sequence_before = client.diagnosticsSequence();
        const synced = if (request_value.content) |content|
            doc_state.syncText(client, resolved, content, self.allocator) catch |err| return mapZlsError(err)
        else
            doc_state.ensureOpen(client, resolved, self.allocator) catch |err| return mapZlsError(err);
        self.allocator.free(synced);
        const version_synced = doc_state.versionForUri(uri);
        const sent_new_version = version_before == null or version_synced != version_before;
        const payload = client.waitForDiagnostics(allocator, uri, if (sent_new_version) sequence_before else null, version_synced, self.cancellation_token) catch |err| return mapZlsError(err);
        return .{ .method = "textDocument/publishDiagnostics", .payload = payload, .owns_payload = true };
    }

    /// Forwards a raw JSON-RPC request to ZLS and returns the raw response payload.
    /// Increments the request counter when one is configured. Supports cancellation;
    /// with a token, the write and the wait run in the token's blocking section
    /// (see LspClient.sendRequestCancellable), so the stdio dispatcher serves
    /// runtime-state requests while ZLS works.
    fn request(ptr: *anyopaque, allocator: std.mem.Allocator, request_value: ports.ZlsRequest) ports.PortError!ports.ZlsResponse {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const self: *Self = @ptrCast(@alignCast(ptr));
        if (self.isCancelled()) return error.Cancelled;
        try self.ensureReady();
        const client = self.state.client orelse return error.Unavailable;
        const params_bytes = if (request_value.payload.len == 0) "{}" else request_value.payload;
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, params_bytes, .{}) catch return error.InvalidRequest;
        defer parsed.deinit();
        if (self.request_counter) |counter| counter.* += 1;
        const response = if (self.cancellation_token) |token|
            client.sendRequestCancellable(allocator, request_value.method, parsed.value, token) catch |err| return mapZlsError(err)
        else
            client.sendRequest(allocator, request_value.method, parsed.value) catch |err| return mapZlsError(err);
        return .{
            .method = request_value.method,
            .payload = response,
            .owns_payload = true,
        };
    }

    /// Returns an allocator-owned snapshot of all diagnostics collected by the live ZLS client.
    fn diagnostics(ptr: *anyopaque, allocator: std.mem.Allocator) ports.PortError!ports.ZlsDiagnosticsSnapshot {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const self: *Self = @ptrCast(@alignCast(ptr));
        const client = self.state.client orelse return error.Unavailable;
        const messages = client.diagnosticsSnapshot(allocator) catch |err| return mapZlsError(err);
        const status = client.diagnosticsStatus();
        return .{
            .messages = messages,
            .owns_messages = true,
            .status = .{
                .files = status.files,
                .retained_bytes = status.retained_bytes,
                .max_bytes = status.max_bytes,
                .evicted_files = status.evicted_files,
                .evicted_bytes = status.evicted_bytes,
                .dropped_oversized = status.dropped_oversized,
            },
        };
    }

    /// Returns whether the active request has been cancelled.
    fn isCancelled(self: *Self) bool {
        return if (self.cancellation_token) |token| token.isCancelled() else false;
    }
};

/// Extracts the "result" field from a JSON-RPC response object, if present.
fn responseResult(value: std.json.Value) ?std.json.Value {
    const obj = switch (value) {
        .object => |object| object,
        else => return null,
    };
    return obj.get("result");
}

/// Maps internal ZLS errors to the port-facing PortError set.
/// A document that cannot be read (a directory, FIFO, or device named `*.zig`,
/// or any other read failure) is the caller's file, not ZLS: InvalidRequest.
/// Errors not explicitly listed collapse to Unavailable rather than leaking internal names.
fn mapZlsError(err: anyerror) ports.PortError {
    // Preserve a single error-shaping path so callers receive consistent metadata.
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotConnected => error.Unavailable,
        error.FileNotFound => error.FileNotFound,
        error.NotRegularFile, error.FileReadError => error.InvalidRequest,
        error.AccessDenied => error.AccessDenied,
        error.PermissionDenied => error.PermissionDenied,
        error.PathOutsideWorkspace => error.PathOutsideWorkspace,
        error.PathTooLong, error.NameTooLong => error.PathTooLong,
        error.EmptyPath => error.EmptyPath,
        error.UnsafeWindowsPath => error.UnsafeWindowsPath,
        error.DocumentTooLarge => error.DocumentTooLarge,
        error.OpenDocumentLimitExceeded => error.OpenDocumentLimitExceeded,
        error.RetainedContentLimitExceeded => error.RetainedContentLimitExceeded,
        error.RequestTimeout => error.RequestTimeout,
        error.NoResponse => error.NoResponse,
        error.EndOfStream => error.EndOfStream,
        error.BrokenPipe => error.BrokenPipe,
        error.Cancelled => error.Cancelled,
        error.ZlsRestartLimitReached => error.Unavailable,
        else => error.Unavailable,
    };
}
