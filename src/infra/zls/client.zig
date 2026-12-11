//! LSP client over ZLS: drives JSON-RPC request/response correlation and
//! retains publishDiagnostics notifications in a bounded in-memory cache.
//!
//! Lifecycle: init -> connect -> [send*] -> disconnect/deinit.
//! Reader and stderr background threads are joined in disconnect.
//! All errors are propagated to callers or recorded via rememberLastError;
//! no error is silently discarded.
const std = @import("std");
const builtin = @import("builtin");
const transport = @import("transport.zig");
const LspTransport = transport.LspTransport;
const diagnostics_cache = @import("diagnostics_cache.zig");
const cancellation = @import("cancellation");
const json_rpc = @import("json_rpc.zig");
const logging = @import("../observability/logging.zig");
const Mutex = @import("../process/sync.zig").Mutex;

/// Public diagnostics cache type owned by LSP clients.
pub const DiagnosticsCache = diagnostics_cache.DiagnosticsCache;
/// Snapshot type for diagnostics cache memory and eviction counters.
pub const DiagnosticsStatus = DiagnosticsCache.Status;

/// Pending request waiting for a response from ZLS.
const PendingRequest = struct {
    response: ?[]const u8 = null,
    event: std.Io.Event = .unset,
    allocator: std.mem.Allocator,
    /// Set when the response dupe allocation failed so the waiter can surface
    /// error.OutOfMemory instead of the misleading error.NoResponse.
    response_oom: bool = false,
};

/// ZLS configuration sent with `initialize` as `initializationOptions`.
pub const InitializeOptions = struct {
    /// Absolute Zig executable ZLS should use (ZLS `zig_exe_path`); null lets
    /// ZLS find `zig` on PATH. ZLS rejects relative paths, so callers pass
    /// only absolute ones.
    zig_exe_path: ?[]const u8 = null,
};

/// Builds the allocator-owned `initialize` request body. String values are
/// JSON-escaped; `initializationOptions` is present only when an option is set.
pub fn buildInitializeMessage(allocator: std.mem.Allocator, id: i64, workspace_uri: []const u8, options: InitializeOptions) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try aw.writer.print(
        \\{{"jsonrpc":"2.0","id":{d},"method":"initialize","params":{{"processId":null,"rootUri":"
    , .{id});
    try writeJsonStringBody(&aw.writer, workspace_uri);
    try aw.writer.writeAll(
        \\","capabilities":{"textDocument":{"hover":{"contentFormat":["markdown","plaintext"]},"completion":{"completionItem":{"snippetSupport":false}},"signatureHelp":{"signatureInformation":{"documentationFormat":["markdown","plaintext"]}},"publishDiagnostics":{"relatedInformation":true}}}
    );
    if (options.zig_exe_path) |zig_exe_path| {
        try aw.writer.writeAll(
            \\,"initializationOptions":{"zig_exe_path":"
        );
        try writeJsonStringBody(&aw.writer, zig_exe_path);
        try aw.writer.writeAll("\"}");
    }
    try aw.writer.writeAll("}}");
    return aw.toOwnedSlice();
}

/// Writes `value` as the body of a JSON string (no surrounding quotes),
/// escaping quotes, backslashes, and control bytes.
fn writeJsonStringBody(writer: *std.Io.Writer, value: []const u8) !void {
    for (value) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            0...0x1f => try writer.print("\\u{x:0>4}", .{c}),
            else => try writer.writeByte(c),
        }
    }
}

/// LSP Client: manages request/response correlation with the ZLS child process.
///
/// Architecture:
/// - Main thread calls sendRequest() which blocks until reader thread delivers the response.
/// - Reader thread runs readerLoop() reading ZLS stdout and dispatching responses/notifications.
pub const LspClient = struct {
    /// Default retained diagnostic notification budget.
    pub const default_max_diagnostics_bytes: usize = DiagnosticsCache.default_max_bytes;
    /// Default short timeout for graceful shutdown requests.
    pub const default_shutdown_timeout_ms: i64 = 500;
    /// How long the reader thread waits for an in-progress write before it
    /// leaves a server request unanswered.
    const server_reply_wait_ms: i64 = 50;
    /// How long a best-effort message (`$/cancelRequest`, a reply to a server
    /// request) may wait for room in ZLS's input before it is dropped.
    const best_effort_write_ms: i64 = 50;

    /// Failures of one framed write to ZLS (see `writeFrame`).
    pub const FrameError = transport.WriteWithinError || error{NotConnected};

    zls_stdin: ?std.Io.File,
    zls_stdout: ?std.Io.File,
    next_id: std.atomic.Value(i64) = std.atomic.Value(i64).init(1),
    pending: std.AutoHashMapUnmanaged(i64, *PendingRequest),
    // Lock ordering: request tracking may take pending_mutex before
    // last_error_mutex on response-allocation failure. write_mutex is kept
    // independent and must not be held while acquiring either state mutex.
    pending_mutex: Mutex = .{},
    write_mutex: Mutex = .{},
    diagnostics: DiagnosticsCache,
    last_error: ?[]const u8 = null,
    last_error_mutex: Mutex = .{},
    reader_thread: ?std.Thread = null,
    allocator: std.mem.Allocator,
    io: std.Io,
    request_timeout_ms: i64 = 30_000,
    shutdown_timeout_ms: i64 = default_shutdown_timeout_ms,
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    closing: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Set once ZLS's input can no longer be trusted: a write waited the whole
    /// timeout for ZLS to read, or stopped partway through a frame, or ZLS did
    /// not answer a request in time. Writes then fail with NotConnected and
    /// the client reports not running, so the session replaces ZLS on its
    /// next call. Cleared by `connect`.
    unusable: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Token of the call using the client now. A notification (document
    /// sync) stops waiting for room in ZLS's input once it fires; requests
    /// carry their own token. Set per call by the gateway (ZLS calls never
    /// overlap, see `sendRawRequestWithCancellation`).
    notification_token: ?cancellation.Token = null,
    stderr_thread: ?std.Thread = null,
    zls_stderr: ?std.Io.File = null,
    logger: logging.Logger = .disabled(),
    /// Ends the peer process during `disconnect`; null when the peer is not
    /// a process this client's owner controls (in-process test fakes).
    terminator: ?Terminator = null,

    /// Hook that stops the process behind the pipes. `disconnect` calls it
    /// after the bounded `shutdown`/`exit` attempt and before it joins the
    /// reader threads, which only return once the peer's pipes reach EOF.
    pub const Terminator = struct {
        ptr: *anyopaque,
        /// `exit_requested` is true when the peer answered `shutdown` and was
        /// sent `exit`, so it may be given a moment to leave on its own. The
        /// call must return in bounded time with the process gone.
        stop: *const fn (ptr: *anyopaque, exit_requested: bool) void,
    };

    /// Initializes a disconnected client with the default request timeout.
    pub fn init(allocator: std.mem.Allocator, io: std.Io) LspClient {
        return initWithTimeout(allocator, io, 30_000);
    }

    /// Initializes a disconnected client and clamps timeout to at least one millisecond.
    pub fn initWithTimeout(allocator: std.mem.Allocator, io: std.Io, request_timeout_ms: i64) LspClient {
        // Capture all required dependencies up front so later calls can stay predictable.
        return .{
            .zls_stdin = null,
            .zls_stdout = null,
            .pending = .empty,
            .pending_mutex = Mutex.init(io),
            .write_mutex = Mutex.init(io),
            .diagnostics = DiagnosticsCache.init(allocator, io, default_max_diagnostics_bytes),
            .last_error_mutex = Mutex.init(io),
            .allocator = allocator,
            .io = io,
            .request_timeout_ms = @max(1, request_timeout_ms),
            .shutdown_timeout_ms = default_shutdown_timeout_ms,
            .logger = logging.Logger.stderr(io),
        };
    }

    /// Replaces the logger used by background reader and stderr threads.
    pub fn setLogger(self: *LspClient, logger: logging.Logger) void {
        self.logger = logger;
    }

    /// Sets the hook `disconnect` uses to end the peer process. The pointer
    /// must stay valid until `disconnect` has returned.
    pub fn setTerminator(self: *LspClient, terminator: ?Terminator) void {
        self.terminator = terminator;
    }

    /// Sets the token checked by notification writes (see `notification_token`).
    pub fn setNotificationToken(self: *LspClient, token: ?cancellation.Token) void {
        self.notification_token = token;
    }

    /// Attach ZLS pipe handles and start the background reader (and optional stderr) threads.
    /// The caller transfers ownership of the file handles, even when this
    /// fails (a thread could not be started): disconnect closes them, so the
    /// caller must not close them again.
    pub fn connect(self: *LspClient, stdin: std.Io.File, stdout: std.Io.File, stderr: ?std.Io.File) !void {
        // Keep this logic centralized so callers observe one consistent behavior path.
        self.zls_stdin = stdin;
        self.zls_stdout = stdout;
        self.zls_stderr = stderr;
        self.closing.store(false, .release);
        self.unusable.store(false, .release);
        self.running.store(true, .release);
        // A thread that cannot be started leaves the client stopped, still
        // owning the pipes: `deinit` closes them and joins any thread that did
        // start, without a shutdown handshake.
        errdefer self.running.store(false, .release);

        self.reader_thread = try std.Thread.spawn(.{}, readerLoop, .{self});
        if (builtin.is_test and fail_next_connect_for_test) {
            fail_next_connect_for_test = false;
            return error.SystemResources;
        }

        if (stderr) |_| {
            self.stderr_thread = try std.Thread.spawn(.{}, stderrLoop, .{self});
        }
    }

    /// Send an LSP request and block until the response arrives.
    /// Returns allocator-owned response JSON body; caller frees.
    /// Errors: NotConnected, RequestTimeout, NoResponse, or write failure.
    pub fn sendRequest(self: *LspClient, allocator: std.mem.Allocator, method: []const u8, params: anytype) ![]const u8 {
        const id = self.next_id.fetchAdd(1, .monotonic);
        const msg = try json_rpc.writeRequest(allocator, .{ .integer = id }, method, params);
        defer allocator.free(msg);
        return self.sendRawRequest(allocator, id, msg);
    }

    /// Send an LSP request, emitting `$/cancelRequest` and returning error.Cancelled if the token fires.
    /// The cancel notification is best-effort; ZLS may still deliver the response.
    /// The write and the wait run between `token.beginBlocking()` and
    /// `token.endBlocking()` (see sendRawRequestWithCancellation).
    pub fn sendRequestCancellable(self: *LspClient, allocator: std.mem.Allocator, method: []const u8, params: anytype, token: cancellation.Token) ![]const u8 {
        if (token.isCancelled()) return error.Cancelled;
        const id = self.next_id.fetchAdd(1, .monotonic);
        const msg = try json_rpc.writeRequest(allocator, .{ .integer = id }, method, params);
        defer allocator.free(msg);
        return self.sendRawRequestWithCancellation(allocator, id, msg, self.request_timeout_ms, "RequestTimeout", token);
    }

    /// Reports whether the client has live pipes and has not observed reader failure.
    pub fn isRunning(self: *LspClient) bool {
        return self.running.load(.acquire) and self.zls_stdin != null and self.zls_stdout != null;
    }

    /// Send an LSP notification (no response expected). The write waits for
    /// room in ZLS's input at most the request timeout and stops early when
    /// `notification_token` fires; error.RequestTimeout when ZLS did not read
    /// in time (the client is then unusable, see `unusable`).
    pub fn sendNotification(self: *LspClient, allocator: std.mem.Allocator, method: []const u8, params: anytype) !void {
        const stdin = self.zls_stdin orelse return error.NotConnected;
        const msg = try json_rpc.writeNotification(allocator, method, params);
        defer allocator.free(msg);
        try self.writeNotificationFrame(stdin, msg, self.request_timeout_ms);
    }

    /// Send a notification with an empty params object `{}`.
    /// Use instead of sendNotification(.{}) when the spec requires an object,
    /// not an empty array, to avoid LSP server parse errors.
    pub fn sendRawNotification(self: *LspClient, allocator: std.mem.Allocator, method: []const u8) !void {
        return self.sendRawNotificationWithin(allocator, method, self.request_timeout_ms);
    }

    /// `sendRawNotification` with its own write timeout.
    fn sendRawNotificationWithin(self: *LspClient, allocator: std.mem.Allocator, method: []const u8, timeout_ms: i64) !void {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const stdin = self.zls_stdin orelse return error.NotConnected;
        var aw: std.Io.Writer.Allocating = .init(allocator);
        defer aw.deinit();
        try aw.writer.print(
            \\{{"jsonrpc":"2.0","method":"{s}","params":{{}}}}
        , .{method});
        const msg = try aw.toOwnedSlice();
        defer allocator.free(msg);
        try self.writeNotificationFrame(stdin, msg, timeout_ms);
    }

    /// Writes a notification frame within `timeout_ms`, stopping early when
    /// `notification_token` fires, and records a failure that leaves ZLS
    /// unusable.
    fn writeNotificationFrame(self: *LspClient, stdin: std.Io.File, msg: []const u8, timeout_ms: i64) (FrameError || error{RequestTimeout})!void {
        var sent: usize = 0;
        self.writeFrame(stdin, msg, self.deadlineAfter(timeout_ms), self.notification_token, &sent) catch |err| return self.noteWriteFailure(err, sent);
    }

    /// Perform the LSP handshake: send `initialize` then `initialized`.
    /// `workspace_uri` is JSON-escaped inline; the response body is allocator-owned.
    /// Must be called once after connect and before any other requests.
    pub fn initialize(self: *LspClient, allocator: std.mem.Allocator, workspace_uri: []const u8) ![]const u8 {
        return self.initializeWithOptions(allocator, workspace_uri, .{});
    }

    /// `initialize` with ZLS configuration sent as `initializationOptions`.
    pub fn initializeWithOptions(self: *LspClient, allocator: std.mem.Allocator, workspace_uri: []const u8, options: InitializeOptions) ![]const u8 {
        const id = self.next_id.fetchAdd(1, .monotonic);
        const msg = try buildInitializeMessage(allocator, id, workspace_uri, options);
        defer allocator.free(msg);

        const response = try self.sendRawRequest(allocator, id, msg);
        errdefer allocator.free(response);

        // Send initialized notification (must send empty object {}, not [])
        try self.sendRawNotification(allocator, "initialized");

        return response;
    }

    /// Send a pre-serialized LSP message and wait for the response using the configured timeout.
    fn sendRawRequest(self: *LspClient, allocator: std.mem.Allocator, id: i64, msg: []const u8) ![]const u8 {
        return self.sendRawRequestWithTimeout(allocator, id, msg, self.request_timeout_ms, "RequestTimeout");
    }

    /// Send a pre-serialized LSP message and wait up to `timeout_ms` milliseconds.
    /// `timeout_label` is stored as the last error when the deadline expires.
    fn sendRawRequestWithTimeout(self: *LspClient, allocator: std.mem.Allocator, id: i64, msg: []const u8, timeout_ms: i64, timeout_label: []const u8) ![]const u8 {
        return self.sendRawRequestWithCancellation(allocator, id, msg, timeout_ms, timeout_label, null);
    }

    /// Core send-and-wait: registers a pending slot, writes the message, then polls
    /// the event with 50 ms slices until the response arrives, the deadline passes,
    /// or the optional cancellation token fires. `timeout_ms` bounds the whole
    /// request, the write included: a ZLS that stops reading its input cannot
    /// hold the caller in the write. A request that times out (in the write
    /// or the wait) leaves the client unusable, so the session replaces a hung
    /// ZLS on its next call instead of queueing more work behind it.
    ///
    /// With a token, the write and the wait run between `token.beginBlocking()`
    /// and `token.endBlocking()`, so the token's owner (the stdio dispatcher)
    /// can release its runtime lock and serve `resources/read`, `tasks/*`, and
    /// read-only tool calls while ZLS works. That section touches only this
    /// call's locals, the pending slot's event, the clock, the token, and the
    /// client's own write path (`write_mutex`); everything that records state
    /// (`$/cancelRequest`, `last_error`, the pending map) runs after
    /// `endBlocking`. Nothing else restarts or tears down this client
    /// meanwhile: a restart runs only inside a ZLS tool call, and ZLS tool calls
    /// are cancellable, so they never overlap one another (see
    /// docs/architecture.md, "Request Concurrency").
    fn sendRawRequestWithCancellation(self: *LspClient, allocator: std.mem.Allocator, id: i64, msg: []const u8, timeout_ms: i64, timeout_label: []const u8, token: ?cancellation.Token) ![]const u8 {
        const stdin = self.zls_stdin orelse return error.NotConnected;

        const pending = try self.allocator.create(PendingRequest);
        pending.* = .{ .allocator = self.allocator };
        // Register the pending request before writing so the reader thread can
        // attach a fast response without racing the sender.
        {
            self.pending_mutex.lock();
            defer self.pending_mutex.unlock();
            self.pending.put(self.allocator, id, pending) catch |err| {
                self.allocator.destroy(pending);
                return err;
            };
        }

        errdefer self.removePending(id);

        const deadline_ns = self.deadlineAfter(timeout_ms);
        var sent: usize = 0;
        const waited = waited: {
            if (token) |value| value.beginBlocking();
            defer if (token) |value| value.endBlocking();
            break :waited self.writeAndWait(stdin, msg, pending, deadline_ns, token, &sent);
        };
        // A write failure is recorded only here, after the blocking section.
        const outcome = waited catch |err| return self.noteWriteFailure(err, sent);
        switch (outcome) {
            .responded => {},
            .cancelled => {
                self.sendCancelRequestNotification(id);
                self.removePending(id);
                return error.Cancelled;
            },
            .timed_out => {
                self.rememberLastError(timeout_label);
                self.markUnusable();
                self.removePending(id);
                return error.RequestTimeout;
            },
        }

        const removed = self.takePending(id) orelse return error.NoResponse;
        defer self.allocator.destroy(removed);
        const response = removed.response orelse {
            if (removed.response_oom) return error.OutOfMemory;
            return error.NoResponse;
        };

        defer self.allocator.free(response);
        return try allocator.dupe(u8, response);
    }

    /// How the blocking part of a request ended.
    const WaitOutcome = enum { responded, cancelled, timed_out };

    /// Writes `msg` and waits in 50 ms slices until `pending` is signalled, the
    /// token fires, or `deadline_ns` passes; the write itself waits for room
    /// in ZLS's input only until the same deadline (see `writeFrame`). Runs
    /// inside the caller's blocking section, so it reads only its arguments,
    /// the clock, and the token, and writes only through `writeFrame`
    /// (guarded by `write_mutex`), which records nothing.
    fn writeAndWait(self: *LspClient, stdin: std.Io.File, msg: []const u8, pending: *PendingRequest, deadline_ns: i96, token: ?cancellation.Token, sent: *usize) FrameError!WaitOutcome {
        try self.writeFrame(stdin, msg, deadline_ns, token, sent);
        while (true) {
            if (token) |value| {
                if (value.isCancelled()) return .cancelled;
            }
            const remaining_ms = self.remainingMs(deadline_ns);
            if (remaining_ms <= 0) return .timed_out;
            const wait_ms = @max(1, @min(remaining_ms, 50));
            pending.event.waitTimeout(self.io, .{ .duration = .{ .raw = std.Io.Duration.fromMilliseconds(wait_ms), .clock = .awake } }) catch |err| switch (err) {
                error.Timeout => continue,
                else => return .timed_out,
            };
            return .responded;
        }
    }

    /// Emit `$/cancelRequest` for an in-flight request.
    /// Best effort: it waits at most `best_effort_write_ms` for room in ZLS's
    /// input, and failures are logged at debug level and do not propagate
    /// (one that cut the frame short leaves the client unusable);
    /// the caller is responsible for removing the pending slot on cancellation.
    fn sendCancelRequestNotification(self: *LspClient, id: i64) void {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const stdin = self.zls_stdin orelse return;
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        aw.writer.print(
            \\{{"jsonrpc":"2.0","method":"$/cancelRequest","params":{{"id":{d}}}}}
        , .{id}) catch |err| {
            self.logger.debug("lsp", "cancel notification render failed: {}", .{err});
            return;
        };
        const msg = aw.toOwnedSlice() catch |err| {
            self.logger.debug("lsp", "cancel notification allocation failed: {}", .{err});
            return;
        };
        defer self.allocator.free(msg);
        var sent: usize = 0;
        self.writeFrame(stdin, msg, self.deadlineAfter(best_effort_write_ms), null, &sent) catch |err| {
            if (sent > 0) self.markUnusable();
            self.logger.debug("lsp", "cancel notification failed: {}", .{err});
        };
    }

    /// Background thread entry point: reads framed LSP messages from ZLS stdout.
    /// Dispatches responses to waiting sendRequest callers and stores diagnostics
    /// notifications in the cache. Sets running=false and signals all pending slots
    /// on any unrecoverable read error or EOF so blocked callers unblock promptly.
    fn readerLoop(self: *LspClient) void {
        const stdout = self.zls_stdout orelse return;
        var reader = LspTransport.Reader.init(stdout, self.io);

        while (self.running.load(.acquire)) {
            const msg = reader.readMessage(self.allocator) catch |err| {
                if (!self.running.load(.acquire) or self.closing.load(.acquire)) return;
                self.logger.warn("lsp", "reader error: {}", .{err});
                self.rememberLastError(@errorName(err));
                self.running.store(false, .release);
                self.signalAllPending();
                return;
            };
            if (msg == null) {
                if (self.closing.load(.acquire)) return;
                self.rememberLastError("EndOfStream");
                self.running.store(false, .release);
                self.signalAllPending();
                return;
            }
            const data = msg.?;
            defer self.allocator.free(data);

            // Parse to check if it's a response (has "id") or notification (has "method")
            const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, data, .{}) catch {
                self.logger.warn("lsp", "failed to parse LSP message", .{});
                continue;
            };
            defer parsed.deinit();

            const obj = switch (parsed.value) {
                .object => |o| o,
                else => continue,
            };

            // JSON-RPC: a message with `method` is a request (with `id`) or a
            // notification (without); only a message without `method` is a
            // response. Server and client number their requests independently,
            // so a server request's id must never be matched against ours.
            if (obj.get("method")) |method_val| {
                const method = switch (method_val) {
                    .string => |s| s,
                    else => continue,
                };
                if (obj.get("id")) |id_val| {
                    self.replyMethodNotFound(id_val, method);
                } else if (std.mem.eql(u8, method, "textDocument/publishDiagnostics")) {
                    self.diagnostics.storeNotification(obj, data) catch |err| {
                        self.logger.warn("lsp", "failed to store diagnostics: {}", .{err});
                    };
                }
            } else if (obj.get("id")) |id_val| {
                // Response — find pending request
                const id: i64 = switch (id_val) {
                    .integer => |i| i,
                    else => continue,
                };

                self.pending_mutex.lock();
                defer self.pending_mutex.unlock();
                self.storePendingResponseLocked(id, data);
            }
        }
    }

    /// Answers a server-to-client request with JSON-RPC MethodNotFound: this
    /// client implements none (it advertises no such capability), and a
    /// server that asks anyway would otherwise wait for a reply. Runs on the
    /// reader thread, which must keep draining ZLS output (a writer blocked
    /// on a full pipe waits for exactly that), so it never blocks for long:
    /// the reply is skipped while the client is closing, when another
    /// thread's write to ZLS does not finish within `server_reply_wait_ms`,
    /// or when the pipe has no room for it right now.
    fn replyMethodNotFound(self: *LspClient, id_value: std.json.Value, method: []const u8) void {
        const id: json_rpc.RequestId = switch (id_value) {
            .integer => |value| .{ .integer = value },
            .string => |value| .{ .string = value },
            else => return,
        };
        const msg = json_rpc.writeError(self.allocator, id, json_rpc.ErrorCode.method_not_found, "Method not found") catch |err| {
            self.logger.debug("lsp", "reply to server request `{s}` not built: {}", .{ method, err });
            return;
        };
        defer self.allocator.free(msg);

        if (!self.lockWriteForServerReply()) {
            self.logger.debug("lsp", "server request `{s}` left unanswered: a write to ZLS is in progress", .{method});
            return;
        }
        defer self.write_mutex.unlock();
        if (self.closing.load(.acquire)) return;
        const stdin = self.zls_stdin orelse return;
        if (!writableNow(stdin)) {
            self.logger.debug("lsp", "server request `{s}` left unanswered: ZLS is not reading", .{method});
            return;
        }
        var sent: usize = 0;
        LspTransport.writeMessageWithin(stdin, self.io, msg, .{ .deadline_ns = self.deadlineAfter(best_effort_write_ms) }, &sent) catch |err| {
            // A reply cut short leaves ZLS's input mid-message.
            if (sent > 0) self.markUnusable();
            self.logger.debug("lsp", "reply to server request `{s}` failed: {}", .{ method, err });
            return;
        };
        self.logger.debug("lsp", "answered server request `{s}` with MethodNotFound", .{method});
    }

    /// Takes `write_mutex` when it becomes free within `server_reply_wait_ms`.
    /// A write that is merely finishing gets out of the way in that time; one
    /// stuck on a full pipe does not, and the reader goes back to draining.
    fn lockWriteForServerReply(self: *LspClient) bool {
        var waited_ms: i64 = 0;
        while (true) {
            if (self.write_mutex.tryLock()) return true;
            if (waited_ms >= server_reply_wait_ms or self.closing.load(.acquire)) return false;
            self.io.sleep(std.Io.Duration.fromMilliseconds(1), .awake) catch return false;
            waited_ms += 1;
        }
    }

    /// Returns an allocator-owned copy of the latest publishDiagnostics payload for `uri`, or null.
    pub fn getDiagnostics(self: *LspClient, allocator: std.mem.Allocator, uri: []const u8) !?[]const u8 {
        return self.diagnostics.get(allocator, uri);
    }

    /// Sequence of the newest cached publishDiagnostics notification; one
    /// that arrives later has a higher sequence (see `waitForDiagnostics`).
    pub fn diagnosticsSequence(self: *LspClient) u64 {
        return self.diagnostics.latestSequence();
    }

    /// Waits up to the request timeout for ZLS to publish diagnostics for
    /// `uri` after `after_sequence` (any cached notification when null) and
    /// returns an allocator-owned copy of that notification. With
    /// `min_version`, a notification for an older document version does not
    /// count (see `DiagnosticsCache.getAfter`). Like a request, the wait runs
    /// in the token's blocking section and ends on cancellation or when the
    /// reader stops. error.RequestTimeout when nothing arrives.
    pub fn waitForDiagnostics(self: *LspClient, allocator: std.mem.Allocator, uri: []const u8, after_sequence: ?u64, min_version: ?i64, token: ?cancellation.Token) ![]const u8 {
        if (token) |value| value.beginBlocking();
        defer if (token) |value| value.endBlocking();
        const started_ns = std.Io.Clock.now(.awake, self.io).nanoseconds;
        while (true) {
            if (try self.diagnostics.getAfter(allocator, uri, after_sequence, min_version)) |payload| return payload;
            if (!self.running.load(.acquire)) return error.NotConnected;
            if (token) |value| {
                if (value.isCancelled()) return error.Cancelled;
            }
            const now_ns = std.Io.Clock.now(.awake, self.io).nanoseconds;
            const elapsed_ms: i64 = @intCast(@divTrunc(@max(0, now_ns - started_ns), std.time.ns_per_ms));
            if (elapsed_ms >= self.request_timeout_ms) {
                self.rememberLastError("DiagnosticsTimeout");
                return error.RequestTimeout;
            }
            try self.io.sleep(std.Io.Duration.fromMilliseconds(@min(self.request_timeout_ms - elapsed_ms, 20)), .awake);
        }
    }

    /// Returns all retained diagnostics payloads sorted by insertion sequence.
    /// The slice and each element are allocator-owned; the caller frees both.
    pub fn diagnosticsSnapshot(self: *LspClient, allocator: std.mem.Allocator) ![]const []const u8 {
        return self.diagnostics.snapshot(allocator);
    }

    /// Returns diagnostics cache memory and eviction counters.
    pub fn diagnosticsStatus(self: *LspClient) DiagnosticsStatus {
        return self.diagnostics.status();
    }

    /// Returns an allocator-owned copy of the most recent error label, or null if none.
    /// The label names the failed operation (e.g. "RequestTimeout", "EndOfStream").
    pub fn lastError(self: *LspClient, allocator: std.mem.Allocator) !?[]const u8 {
        self.last_error_mutex.lock();
        defer self.last_error_mutex.unlock();
        const value = self.last_error orelse return null;
        return try allocator.dupe(u8, value);
    }

    /// Background thread entry point: drains ZLS stderr and forwards each chunk to the logger.
    /// Exits when the pipe is closed or an unrecoverable read error occurs.
    fn stderrLoop(self: *LspClient) void {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const stderr = self.zls_stderr orelse return;
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = stderr.readStreaming(self.io, &.{&buf}) catch |err| {
                self.logger.debug("lsp", "ZLS stderr reader stopped: {}", .{err});
                return;
            };
            if (n == 0) return;
            self.logger.debug("lsp", "ZLS stderr: {s}", .{buf[0..n]});
        }
    }

    /// Wake every waiting sendRequest caller so they can observe running=false.
    /// Called when ZLS crashes or the reader hits an unrecoverable error.
    fn signalAllPending(self: *LspClient) void {
        self.pending_mutex.lock();
        defer self.pending_mutex.unlock();
        var it = self.pending.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.*.event.set(self.io);
        }
    }

    /// Removes and returns the pending slot for `id`, or null if not found.
    /// The caller takes ownership and must destroy the returned pointer.
    fn takePending(self: *LspClient, id: i64) ?*PendingRequest {
        self.pending_mutex.lock();
        defer self.pending_mutex.unlock();
        const removed = self.pending.fetchRemove(id) orelse return null;
        return removed.value;
    }

    /// Removes a pending request without taking its response.
    fn removePending(self: *LspClient, id: i64) void {
        const pending = self.takePending(id) orelse return;
        if (pending.response) |response| self.allocator.free(response);
        self.allocator.destroy(pending);
    }

    /// Dupes `data` into the pending slot's response buffer and signals the waiter.
    /// If the dupe allocation fails the error is recorded and the event is still set
    /// so the waiter unblocks and can check for a null response.
    /// Caller must hold pending_mutex.
    fn storePendingResponseLocked(self: *LspClient, id: i64, data: []const u8) void {
        // Keep this logic centralized so callers observe one consistent behavior path.
        if (self.pending.get(id)) |p| {
            if (p.response) |old| {
                self.allocator.free(old);
                p.response = null;
            }
            p.response = self.allocator.dupe(u8, data) catch blk: {
                // Mark the slot so the waiter surfaces error.OutOfMemory rather
                // than the misleading error.NoResponse on a null response.
                p.response_oom = true;
                self.rememberLastError("OutOfMemory");
                break :blk null;
            };
            if (p.response != null) p.response_oom = false;
            p.event.set(self.io);
        }
    }

    /// Writes one Content-Length-framed JSON-RPC message under write_mutex,
    /// waiting for room in ZLS's input until `deadline_ns` and stopping early
    /// when `token` fires (see `LspTransport.writeMessageWithin`); `sent`
    /// counts the frame bytes written. Records nothing, so it may run inside a
    /// blocking section: callers hand a failure to `noteWriteFailure` (or
    /// handle a best-effort one themselves) once they may record state again.
    /// write_mutex is independent of pending_mutex; never hold both simultaneously.
    fn writeFrame(self: *LspClient, stdin: std.Io.File, msg: []const u8, deadline_ns: i96, token: ?cancellation.Token, sent: *usize) FrameError!void {
        if (self.unusable.load(.acquire)) return error.NotConnected;
        self.write_mutex.lock();
        defer self.write_mutex.unlock();
        try LspTransport.writeMessageWithin(stdin, self.io, msg, .{ .deadline_ns = deadline_ns, .cancellation = token }, sent);
    }

    /// Records a failed `writeFrame` and returns the error to report. Only a
    /// write stopped by its token before any byte went out leaves ZLS's input
    /// intact. A write that waited the whole timeout for ZLS to read
    /// (reported as RequestTimeout, recorded as `WriteTimeout`), stopped
    /// partway through a frame, or failed in the pipe leaves the client
    /// unusable, so the session replaces ZLS on its next call.
    fn noteWriteFailure(self: *LspClient, err: FrameError, sent: usize) (FrameError || error{RequestTimeout}) {
        if (err == error.NotConnected) return err;
        if (err == error.Cancelled and sent == 0) return err;
        self.markUnusable();
        if (err == error.WriteTimeout) {
            self.rememberLastError("WriteTimeout");
            return error.RequestTimeout;
        }
        return err;
    }

    /// Marks ZLS's input unusable (see `unusable`). Only stores flags, so it
    /// is safe on any thread and inside a blocking section.
    fn markUnusable(self: *LspClient) void {
        self.unusable.store(true, .release);
        self.running.store(false, .release);
    }

    /// Awake-clock time `timeout_ms` milliseconds from now.
    fn deadlineAfter(self: *LspClient, timeout_ms: i64) i96 {
        return std.Io.Clock.now(.awake, self.io).nanoseconds + @as(i96, timeout_ms) * std.time.ns_per_ms;
    }

    /// Milliseconds left until `deadline_ns`, rounded up; 0 once it passed.
    fn remainingMs(self: *LspClient, deadline_ns: i96) i64 {
        const left_ns = deadline_ns - std.Io.Clock.now(.awake, self.io).nanoseconds;
        if (left_ns <= 0) return 0;
        return @intCast(@min(@divTrunc(left_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms), std.math.maxInt(i64)));
    }

    /// Teardown in bounded time: sends LSP shutdown using shutdown_timeout_ms,
    /// closes stdin, has the terminator (when set) end the peer process, joins
    /// the reader and stderr threads, and closes the remaining pipes. The
    /// threads return when the peer's pipes reach EOF, which the terminator
    /// guarantees even for a peer that ignores `shutdown` and a closed stdin;
    /// without a terminator the peer must exit on its own. Safe to call more
    /// than once.
    pub fn disconnect(self: *LspClient) void {
        // Keep this logic centralized so callers observe one consistent behavior path.
        self.closing.store(true, .release);
        const was_running = self.zls_stdin != null and self.running.load(.acquire);
        var exit_requested = was_running;
        self.shutdownWithTimeout(self.shutdown_timeout_ms) catch |err| {
            exit_requested = false;
            self.rememberLastError(if (err == error.RequestTimeout) "ShutdownTimeout" else @errorName(err));
        };
        self.running.store(false, .release);
        self.signalAllPending();
        {
            // Under write_mutex so the reader thread never replies to a server
            // request on a descriptor that is being closed.
            self.write_mutex.lock();
            defer self.write_mutex.unlock();
            if (self.zls_stdin) |stdin| {
                stdin.close(self.io);
                self.zls_stdin = null;
            }
        }
        if (self.terminator) |terminator| terminator.stop(terminator.ptr, exit_requested);
        if (self.reader_thread) |t| {
            t.join();
            self.reader_thread = null;
        }
        if (self.stderr_thread) |t| {
            t.join();
            self.stderr_thread = null;
        }
        // Closed only after the threads that read them have returned, so a
        // descriptor number reused by another open is never read by mistake.
        if (self.zls_stdout) |stdout| {
            stdout.close(self.io);
            self.zls_stdout = null;
        }
        if (self.zls_stderr) |se| {
            se.close(self.io);
            self.zls_stderr = null;
        }
        self.closing.store(false, .release);
    }

    /// Send LSP `shutdown` then `exit` using the full request timeout.
    /// For teardown prefer disconnect, which uses the shorter shutdown_timeout_ms.
    pub fn shutdown(self: *LspClient) !void {
        return self.shutdownWithTimeout(self.request_timeout_ms);
    }

    /// Send `shutdown` and `exit` within `timeout_ms` milliseconds.
    /// A broken pipe or EOF during `exit` is treated as benign because ZLS may
    /// have closed its end immediately after the shutdown response.
    fn shutdownWithTimeout(self: *LspClient, timeout_ms: i64) !void {
        // Keep this logic centralized so callers observe one consistent behavior path.
        if (self.zls_stdin == null or !self.running.load(.acquire)) return;
        const id = self.next_id.fetchAdd(1, .monotonic);
        const msg = try json_rpc.writeRequest(self.allocator, .{ .integer = id }, "shutdown", .{});
        defer self.allocator.free(msg);
        const response = try self.sendRawRequestWithTimeout(self.allocator, id, msg, timeout_ms, "ShutdownTimeout");
        self.allocator.free(response);
        self.sendRawNotificationWithin(self.allocator, "exit", timeout_ms) catch |err| {
            self.handleExitNotificationError(err);
            return;
        };
        self.running.store(false, .release);
    }

    /// Classifies exit-notification errors and records unexpected failures.
    fn handleExitNotificationError(self: *LspClient, err: anyerror) void {
        // Translate internal outcomes into protocol-facing responses without leaking internal details.
        if (isBenignExitNotificationError(err)) {
            self.logger.debug("lsp", "exit notification skipped after shutdown response: {}", .{err});
            self.running.store(false, .release);
            return;
        }
        self.rememberLastError(@errorName(err));
        self.logger.warn("lsp", "failed to send exit notification: {}", .{err});
    }

    /// Disconnect, then free all pending response buffers, the diagnostics cache,
    /// and the last-error string. Must be called exactly once; do not use after.
    pub fn deinit(self: *LspClient) void {
        // Only release owned state here to avoid invalidating borrowed data.
        self.disconnect();
        var it = self.pending.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.*.response) |r| {
                self.allocator.free(r);
            }
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.pending.deinit(self.allocator);

        self.diagnostics.deinit();

        if (self.last_error) |err| {
            self.allocator.free(err);
            self.last_error = null;
        }
    }

    /// Atomically replace the stored error label with an allocator-owned copy of `value`.
    fn setLastError(self: *LspClient, value: []const u8) !void {
        self.last_error_mutex.lock();
        defer self.last_error_mutex.unlock();
        if (self.last_error) |old| self.allocator.free(old);
        self.last_error = try self.allocator.dupe(u8, value);
    }

    /// Store an error label, logging a warning if the allocation itself fails.
    /// Used in contexts where propagating the error is not possible (void returns).
    fn rememberLastError(self: *LspClient, value: []const u8) void {
        self.setLastError(value) catch |err| {
            self.logger.warn("lsp", "failed to record last error `{s}`: {}", .{ value, err });
        };
    }
};

/// Test-only fault injection: the next `connect` fails after the reader
/// thread started, as when the stderr thread cannot be spawned. Read only in
/// test builds.
pub var fail_next_connect_for_test: bool = false;

/// White-box accessors for internal-test files; not part of the public API.
pub const TestAccess = struct {
    pub const Pending = PendingRequest;

    pub fn setLastError(client: *LspClient, value: []const u8) !void {
        return client.setLastError(value);
    }

    pub fn storePendingResponseLocked(client: *LspClient, id: i64, data: []const u8) void {
        client.storePendingResponseLocked(id, data);
    }

    pub fn takePending(client: *LspClient, id: i64) ?*Pending {
        return client.takePending(id);
    }

    pub fn signalAllPending(client: *LspClient) void {
        client.signalAllPending();
    }

    pub fn handleExitNotificationError(client: *LspClient, err: anyerror) void {
        client.handleExitNotificationError(err);
    }

    pub fn shutdownWithTimeout(client: *LspClient, timeout_ms: i64) !void {
        return client.shutdownWithTimeout(timeout_ms);
    }

    pub fn benignExitNotificationError(err: anyerror) bool {
        return isBenignExitNotificationError(err);
    }
};

fn isBenignExitNotificationError(err: anyerror) bool {
    return err == error.BrokenPipe or err == error.EndOfStream or err == error.NotConnected;
}

/// True when a small message can be written to `file` without blocking. A
/// pipe reports writable while it has room for at least PIPE_BUF bytes, more
/// than a MethodNotFound reply needs. Targets without `poll` report true.
fn writableNow(file: std.Io.File) bool {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return true;
    var fds = [_]std.posix.pollfd{.{ .fd = file.handle, .events = std.posix.POLL.OUT, .revents = 0 }};
    const ready = std.posix.poll(&fds, 0) catch return false;
    return ready > 0 and (fds[0].revents & std.posix.POLL.OUT) != 0;
}
