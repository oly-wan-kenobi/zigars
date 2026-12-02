//! Per-thread request bookkeeping for the first-party MCP server: the request
//! and correlation context the calling thread is handling, the owner guard
//! that keeps another thread's stack frame out of reach, W3C trace adoption,
//! request-scoped stderr diagnostics, and the clocks request timing uses.
//!
//! Functions take the server as `anytype` (always `*Server`) so this module
//! never imports server.zig.
const std = @import("std");

const correlation = @import("../correlation.zig");
const dispatch = @import("dispatch.zig");

/// Currently executing inbound JSON-RPC request.
pub const ActiveRequest = dispatch.ActiveRequest;

/// The server whose server-wide correlation slot (`Server.active_correlation`)
/// the calling thread installed and has not yet restored. That slot points at
/// a correlation context in the installing thread's stack frame, so only that
/// thread may read it. A thread outside request dispatch (a ZLS reader or
/// stderr pump calling `forwardLog`) sees no correlation instead of reading
/// another thread's frame without synchronization.
threadlocal var tls_correlation_owner: ?*const anyopaque = null;

/// Correlation of the request executing on the calling thread, if any.
/// A tool worker reads its own slot. Any other thread reads the
/// server-wide slot only when it installed it itself: the pointee lives
/// in that thread's stack frame, so a thread outside request dispatch (a
/// ZLS reader forwarding a log line) gets null rather than racing the
/// dispatcher for a frame that may already be gone.
pub fn currentCorrelation(server: anytype) ?*const correlation.Context {
    if (dispatch.currentWorker(server)) |worker| return worker.active_correlation;
    if (tls_correlation_owner != @as(*const anyopaque, server)) return null;
    return server.active_correlation;
}

/// Restores the correlation a matching `installCorrelation` replaced.
pub const CorrelationRestore = struct {
    slot: *?*const correlation.Context,
    previous: ?*const correlation.Context,
    previous_owner: ?*const anyopaque,

    /// Puts the previous correlation and thread ownership back.
    pub fn restore(self: CorrelationRestore) void {
        self.slot.* = self.previous;
        tls_correlation_owner = self.previous_owner;
    }
};

/// Installs `context` as the calling thread's request correlation until
/// the returned value's `restore`. Off a tool worker it also marks this
/// thread as the owner of the server-wide slot, so `currentCorrelation`
/// on this thread (and only this thread) can read it.
pub fn installCorrelation(server: anytype, context: *const correlation.Context) CorrelationRestore {
    const slot = correlationSlot(server);
    const saved: CorrelationRestore = .{ .slot = slot, .previous = slot.*, .previous_owner = tls_correlation_owner };
    slot.* = context;
    if (dispatch.currentWorker(server) == null) tls_correlation_owner = server;
    return saved;
}

/// Request slot of the calling thread: the tool worker's own, else the server's.
pub fn activeRequestSlot(server: anytype) *?ActiveRequest {
    if (dispatch.currentWorker(server)) |worker| return &worker.active_request;
    return &server.active_request;
}

/// Correlation slot of the calling thread: the tool worker's own, else the server's.
fn correlationSlot(server: anytype) *?*const correlation.Context {
    if (dispatch.currentWorker(server)) |worker| return &worker.active_correlation;
    return &server.active_correlation;
}

/// The request the calling thread is handling, or null. A tool worker
/// reads its own slot; any other thread reads the server-wide slot only
/// when it installed the request itself (see `currentCorrelation`), so a
/// ZLS reader thread never reads the dispatcher's request.
pub fn ownActiveRequest(server: anytype) ?ActiveRequest {
    if (dispatch.currentWorker(server)) |worker| return worker.active_request;
    if (tls_correlation_owner != @as(*const anyopaque, server)) return null;
    return server.active_request;
}

/// Joins the W3C trace a request declared in `params._meta` (`traceparent`,
/// `tracestate`, `baggage`; either era). The request's own span id is
/// random so spans of separate zigars processes in one trace stay
/// distinct. Malformed values are ignored, with a stderr note.
pub fn adoptRequestTrace(server: anytype, io: std.Io, context: *correlation.Context, params: ?std.json.Value) void {
    const trace = correlation.traceFromParams(params);
    if (trace.ignored_malformed) logWithCorrelation(server, io, context, "Ignored malformed W3C trace context in request _meta");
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

/// Writes request-scoped diagnostics with compact correlation fields.
pub fn logWithCorrelation(server: anytype, io: std.Io, context: *const correlation.Context, message: []const u8) void {
    var request_id_buffer: [64]u8 = undefined;
    var prefix_buffer: [256]u8 = undefined;
    const prefix = context.formatLogPrefix(&prefix_buffer, &request_id_buffer);
    var line_buffer: [768]u8 = undefined;
    const line = std.fmt.bufPrint(&line_buffer, "[{s}] {s}", .{ prefix, message }) catch message;
    server.log(io, line);
}

/// Wall-clock milliseconds since the Unix epoch (`requestState` expiry).
pub fn wallClockMs(io: std.Io) i64 {
    const ms = @divTrunc(std.Io.Clock.now(.real, io).nanoseconds, std.time.ns_per_ms);
    return std.math.cast(i64, ms) orelse 0;
}

/// Monotonic nanoseconds for latency and startup phase measurements.
pub fn monotonicNowNs(io: std.Io) i128 {
    return std.Io.Clock.now(.awake, io).nanoseconds;
}

/// Converts a monotonic range to milliseconds, saturating pathological overflow.
pub fn elapsedMs(start_ns: i128, end_ns: i128) u64 {
    if (end_ns <= start_ns) return 0;
    const milliseconds = @divTrunc(end_ns - start_ns, std.time.ns_per_ms);
    return std.math.cast(u64, milliseconds) orelse std.math.maxInt(u64);
}
