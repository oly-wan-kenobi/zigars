//! Process-local MCP request correlation helpers.
//!
//! Every request gets a correlation context: a trace id, a span id, and a
//! tool-call id minted from a process-local sequence. A request whose `_meta`
//! carries a valid W3C `traceparent` (MCP 2026-07-28 reserves `traceparent`,
//! `tracestate`, and `baggage` for OpenTelemetry trace context) joins the
//! caller's trace instead: its trace id is the caller's, its parent span is
//! the caller's span, and its own span id is random, so spans from several
//! zigars processes never collide. Malformed values are ignored, as W3C
//! Trace Context asks of a receiver.
const std = @import("std");
const mcp = @import("mcp");

const app_ports = @import("../../app/ports.zig");
const trace_context = @import("../../domain/trace_context.zig");

const types = mcp.types;

/// Result `_meta` key carrying zigars request correlation metadata.
pub const meta_key = "dev.zigars/correlation";
pub const trace_id_len = 32;
pub const span_id_len = 16;
pub const tool_call_id_len = "zigars-tc-000000000000".len;

/// Normalized JSON-RPC request id. String and integer forms remain distinct.
pub const RequestId = struct {
    kind: Kind = .absent,
    integer: i64 = 0,
    string: []const u8 = "",
    integer_text: [32]u8 = undefined,
    integer_text_len: usize = 0,

    pub const Kind = enum {
        integer,
        string,
        absent,
    };

    /// Builds an absent id for notifications and parse failures.
    pub fn absent() RequestId {
        return .{};
    }

    /// Normalizes an optional MCP request id while preserving its type.
    pub fn fromOptional(id: ?types.RequestId) RequestId {
        const value = id orelse return absent();
        return from(value);
    }

    /// Normalizes a required MCP request id while preserving its type.
    pub fn from(id: types.RequestId) RequestId {
        return switch (id) {
            .integer => |value| blk: {
                var out: RequestId = .{
                    .kind = .integer,
                    .integer = value,
                };
                // The 32-byte buffer always holds a base-10 i64, so the format
                // never overflows; precompute the text once for valueString.
                const text = std.fmt.bufPrint(&out.integer_text, "{d}", .{value}) catch unreachable;
                out.integer_text_len = text.len;
                break :blk out;
            },
            .string => |value| .{
                .kind = .string,
                .string = value,
            },
        };
    }

    /// Compares ids without conflating integer and string forms; two absent ids match.
    pub fn eql(self: RequestId, other: RequestId) bool {
        if (self.kind != other.kind) return false;
        return switch (self.kind) {
            .integer => self.integer == other.integer,
            .string => std.mem.eql(u8, self.string, other.string),
            .absent => true,
        };
    }

    /// Stable type label used in JSON metadata.
    pub fn typeName(self: RequestId) []const u8 {
        return switch (self.kind) {
            .integer => "integer",
            .string => "string",
            .absent => "null",
        };
    }

    /// String rendering used in metadata. Integer ids render as decimal text.
    pub fn valueString(self: *const RequestId) ?[]const u8 {
        return switch (self.kind) {
            .integer => self.integer_text[0..self.integer_text_len],
            .string => self.string,
            .absent => null,
        };
    }

    /// Compact request id for stderr diagnostics, rendered by `logField`: a
    /// string id is the client's to choose, so control bytes are escaped (it
    /// cannot start a line of its own or drive a terminal) and anything past
    /// the 64-byte `buffer` is cut with a trailing "...".
    pub fn compactValue(self: *const RequestId, buffer: *[64]u8) []const u8 {
        const value = self.valueString() orelse return "null";
        return logField(buffer, value);
    }
};

/// Longest rendering of a method or tool name in a log prefix.
pub const max_log_field_len: usize = 64;

/// Renders peer-chosen `text` as one field of a stderr log line. Printable
/// ASCII is kept; every other byte (CR, LF, ESC and the other controls, DEL,
/// and non-ASCII) is written as `\xNN`, so the field can neither end the line
/// it is on nor send an escape sequence to whatever displays stderr. A
/// rendering longer than `buffer` is cut, on an escape boundary, and ends in
/// "...". Returns a slice of `buffer`, which must hold at least 4 bytes.
pub fn logField(buffer: []u8, text: []const u8) []const u8 {
    const ellipsis = "...";
    std.debug.assert(buffer.len > ellipsis.len);
    var rendered_len: usize = 0;
    for (text) |c| {
        rendered_len += logFieldByteLen(c);
        if (rendered_len > buffer.len) break;
    }
    const truncated = rendered_len > buffer.len;
    const limit = if (truncated) buffer.len - ellipsis.len else buffer.len;
    var len: usize = 0;
    for (text) |c| {
        const need = logFieldByteLen(c);
        if (len + need > limit) break;
        if (need == 1) {
            buffer[len] = c;
        } else {
            const hex = "0123456789abcdef";
            buffer[len..][0..4].* = .{ '\\', 'x', hex[c >> 4], hex[c & 0x0f] };
        }
        len += need;
    }
    if (truncated) {
        @memcpy(buffer[len..][0..ellipsis.len], ellipsis);
        len += ellipsis.len;
    }
    return buffer[0..len];
}

fn logFieldByteLen(c: u8) usize {
    return if (c >= 0x20 and c < 0x7f) 1 else 4;
}

/// Full request-scoped correlation state.
pub const Context = struct {
    request_id: RequestId,
    mcp_method: []const u8,
    tool_name: ?[]const u8 = null,
    trace_id: [trace_id_len]u8,
    span_id: [span_id_len]u8,
    /// The caller's span when the trace came from `_meta.traceparent`;
    /// borrowed from the request params.
    parent_span_id: ?[]const u8 = null,
    tool_call_id: [tool_call_id_len]u8,
    /// W3C `trace-flags` of an adopted trace (`00` otherwise).
    trace_flags: [2]u8 = "00".*,
    /// The trace id and parent span came from the request's `_meta.traceparent`.
    trace_adopted: bool = false,
    /// A valid `_meta.tracestate` next to the adopted traceparent; borrowed
    /// from the request params.
    tracestate: ?[]const u8 = null,
    /// A valid `_meta.baggage`; borrowed from the request params. zigars
    /// validates and keeps it for the request but passes it to no process.
    baggage: ?[]const u8 = null,

    /// Creates correlation ids from a process-local sequence.
    pub fn init(sequence: u64, request_id: RequestId, mcp_method: []const u8, tool_name: ?[]const u8) Context {
        // Capture all required dependencies up front so later calls can stay predictable.
        var out: Context = .{
            .request_id = request_id,
            .mcp_method = mcp_method,
            .tool_name = tool_name,
            .trace_id = undefined,
            .span_id = undefined,
            .tool_call_id = undefined,
        };
        writeLowerHexFixed(out.trace_id[0..], sequence);
        writeLowerHexFixed(out.span_id[0..], sequence);
        writeToolCallId(out.tool_call_id[0..], sequence);
        return out;
    }

    /// Records the tool name once tools/call parameters have been parsed.
    pub fn setToolName(self: *Context, tool_name: []const u8) void {
        self.tool_name = tool_name;
    }

    /// Joins the trace a request declared in `_meta` (see `traceFromParams`):
    /// the caller's trace id and flags, the caller's span as parent, and
    /// `span_id` (random, from the caller) as this request's span. Valid
    /// `baggage` is kept whether or not a traceparent was sent.
    pub fn adoptTrace(self: *Context, trace: RequestTrace, span_id: [span_id_len]u8) void {
        self.baggage = trace.baggage;
        const parent = trace.traceparent orelse return;
        self.trace_id = parent.parsed.trace_id;
        self.span_id = span_id;
        self.parent_span_id = parent.parent_span_text;
        self.trace_flags = parent.parsed.flags;
        self.trace_adopted = true;
        self.tracestate = trace.tracestate;
    }

    /// The `TRACEPARENT`/`TRACESTATE` a command spawned for this request
    /// receives: this request's span as the parent, in the caller's trace.
    /// Null unless the request joined a caller's trace, so a command then
    /// keeps whatever trace context zigars itself was started with.
    pub fn traceEnvironment(self: *const Context) ?app_ports.TraceEnvironment {
        if (!self.trace_adopted) return null;
        return app_ports.TraceEnvironment.init(trace_context.formatTraceparent(self.trace_id, self.span_id, self.trace_flags), self.tracestate);
    }

    /// `traceparent` when the trace came from the request, else `zigars`.
    pub fn traceSource(self: *const Context) []const u8 {
        return if (self.trace_adopted) "traceparent" else "zigars";
    }

    /// Returns the 32-character lowercase trace id.
    pub fn traceId(self: *const Context) []const u8 {
        return self.trace_id[0..];
    }

    /// Returns the 16-character lowercase span id.
    pub fn spanId(self: *const Context) []const u8 {
        return self.span_id[0..];
    }

    /// Returns the generated tool-call id.
    pub fn toolCallId(self: *const Context) []const u8 {
        return self.tool_call_id[0..];
    }

    /// Short trace suffix for compact stderr diagnostics.
    pub fn compactTrace(self: *const Context) []const u8 {
        return self.trace_id[trace_id_len - 8 .. trace_id_len];
    }

    /// Builds the `{ meta_key: {...} }` object stored under MCP result `_meta`.
    /// The returned JSON containers are owned by `allocator`; string values
    /// borrow from this Context, so free with `deinitMetaValue` before the
    /// Context goes out of scope. `schema_version` lets clients version the
    /// correlation shape independently of the result payload.
    pub fn metaValue(self: *const Context, allocator: std.mem.Allocator) !std.json.Value {
        // Keep this logic centralized so callers observe one consistent behavior path.
        var correlation_obj: std.json.ObjectMap = .empty;
        var correlation_owned = true;
        errdefer if (correlation_owned) deinitMetaValue(allocator, .{ .object = correlation_obj });

        try correlation_obj.put(allocator, "schema_version", .{ .integer = 1 });
        try correlation_obj.put(allocator, "mcp_request_id", try requestIdValue(allocator, &self.request_id));
        try correlation_obj.put(allocator, "mcp_method", .{ .string = self.mcp_method });
        try correlation_obj.put(allocator, "tool_name", if (self.tool_name) |name| .{ .string = name } else .null);
        try correlation_obj.put(allocator, "trace_id", .{ .string = self.traceId() });
        try correlation_obj.put(allocator, "span_id", .{ .string = self.spanId() });
        try correlation_obj.put(allocator, "parent_span_id", if (self.parent_span_id) |span| .{ .string = span } else .null);
        try correlation_obj.put(allocator, "trace_source", .{ .string = self.traceSource() });
        try correlation_obj.put(allocator, "tool_call_id", .{ .string = self.toolCallId() });

        var meta_obj: std.json.ObjectMap = .empty;
        var meta_owned = true;
        errdefer if (meta_owned) deinitMetaValue(allocator, .{ .object = meta_obj });

        try meta_obj.put(allocator, meta_key, .{ .object = correlation_obj });
        correlation_owned = false;
        meta_owned = false;
        return .{ .object = meta_obj };
    }

    /// Inserts `_meta` into a JSON-RPC result object.
    pub fn putMeta(self: *const Context, allocator: std.mem.Allocator, result: *std.json.ObjectMap) !void {
        const meta = try self.metaValue(allocator);
        errdefer deinitMetaValue(allocator, meta);
        try result.put(allocator, "_meta", meta);
    }

    /// Formats a compact request correlation prefix for stderr diagnostics into
    /// `prefix_buffer`. `request_id_buffer` backs the compact request-id slice.
    /// The request id, the method, and the tool name are the client's words:
    /// each goes through `logField`, escaped and cut to `max_log_field_len`,
    /// so the prefix is always one line of printable ASCII.
    /// Adapter-local so the MCP server logs correlation without importing infra.
    pub fn formatLogPrefix(self: *const Context, prefix_buffer: []u8, request_id_buffer: *[64]u8) []const u8 {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const request_id = self.request_id.compactValue(request_id_buffer);
        const trace = self.compactTrace();
        var method_buffer: [max_log_field_len]u8 = undefined;
        const method = logField(&method_buffer, self.mcp_method);
        if (self.tool_name) |tool_name| {
            var tool_buffer: [max_log_field_len]u8 = undefined;
            return std.fmt.bufPrint(prefix_buffer, "trace={s} req={s} method={s} tool={s}", .{
                trace,
                request_id,
                method,
                logField(&tool_buffer, tool_name),
            }) catch "trace=unavailable req=unavailable method=unavailable";
        }
        return std.fmt.bufPrint(prefix_buffer, "trace={s} req={s} method={s}", .{
            trace,
            request_id,
            method,
        }) catch "trace=unavailable req=unavailable method=unavailable";
    }
};

/// A request's `traceparent`, parsed, with its parent span id borrowed from
/// the request params.
pub const RequestParent = struct {
    parsed: trace_context.TraceParent,
    /// The 16 hex digits of the caller's span inside the request's string.
    parent_span_text: []const u8,
};

/// The W3C trace context a request carried in `params._meta`. Strings are
/// borrowed from the request params.
pub const RequestTrace = struct {
    traceparent: ?RequestParent = null,
    /// Only set next to a valid `traceparent`.
    tracestate: ?[]const u8 = null,
    baggage: ?[]const u8 = null,
    /// A reserved trace key was present but not a valid value, and was ignored.
    ignored_malformed: bool = false,
};

/// Reads `traceparent`, `tracestate`, and `baggage` from `params._meta`.
/// Following W3C Trace Context, a malformed `traceparent` voids the trace
/// and its `tracestate` (a new trace starts), and a malformed `tracestate`
/// is dropped while the `traceparent` stays; `baggage` is judged on its own.
/// Values that are not strings count as malformed.
pub fn traceFromParams(params: ?std.json.Value) RequestTrace {
    const value = params orelse return .{};
    if (value != .object) return .{};
    const meta_value = value.object.get("_meta") orelse return .{};
    if (meta_value != .object) return .{};
    const meta = meta_value.object;
    var out: RequestTrace = .{};
    if (meta.get("baggage")) |baggage| {
        if (baggage == .string and trace_context.isValidBaggage(baggage.string)) out.baggage = baggage.string else out.ignored_malformed = true;
    }
    const traceparent = meta.get("traceparent") orelse {
        if (meta.get("tracestate") != null) out.ignored_malformed = true;
        return out;
    };
    const text = if (traceparent == .string) std.mem.trim(u8, traceparent.string, " \t") else "";
    const parsed = trace_context.parseTraceparent(text) orelse {
        out.ignored_malformed = true;
        return out;
    };
    out.traceparent = .{ .parsed = parsed, .parent_span_text = text[36..52] };
    if (meta.get("tracestate")) |tracestate| {
        if (tracestate == .string and trace_context.isValidTracestate(tracestate.string)) out.tracestate = tracestate.string else out.ignored_malformed = true;
    }
    return out;
}

/// The span id for a request that joins a caller's trace, from 8 random
/// bytes; null for all-zero bytes, which W3C forbids (draw again).
pub fn spanIdFromBytes(bytes: [span_id_len / 2]u8) ?[span_id_len]u8 {
    return trace_context.spanIdFromBytes(bytes);
}

/// Monotonic process-local correlation generator.
pub const Generator = struct {
    /// Atomic because the stdio dispatcher and a tool worker thread both mint
    /// correlations; each caller gets a distinct sequence.
    next_sequence: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    /// Returns a new correlation context. Ids are process-local and not persisted,
    /// so they correlate logs within one server run only and are not stable across
    /// restarts.
    pub fn next(self: *Generator, request_id: RequestId, mcp_method: []const u8, tool_name: ?[]const u8) Context {
        // Wrapping add, then skip 0: sequence 0 would render as all-zero ids that
        // read like "uninitialized", so it stays reserved even after wraparound.
        var sequence = self.next_sequence.fetchAdd(1, .monotonic) +% 1;
        if (sequence == 0) sequence = self.next_sequence.fetchAdd(1, .monotonic) +% 1;
        return Context.init(sequence, request_id, mcp_method, tool_name);
    }
};

/// Frees JSON containers allocated by `metaValue`; string values are borrowed.
pub fn deinitMetaValue(allocator: std.mem.Allocator, value: std.json.Value) void {
    // Only release owned state here to avoid invalidating borrowed data.
    switch (value) {
        .array => |array| {
            var mutable = array;
            for (mutable.items) |item| deinitMetaValue(allocator, item);
            mutable.deinit();
        },
        .object => |object| {
            var mutable = object;
            var it = mutable.iterator();
            while (it.next()) |entry| deinitMetaValue(allocator, entry.value_ptr.*);
            mutable.deinit(allocator);
        },
        else => {},
    }
}

/// Builds the `{ type, value }` JSON sub-object describing the JSON-RPC request
/// id; container owned by `allocator`, string fields borrow from `request_id`.
fn requestIdValue(allocator: std.mem.Allocator, request_id: *const RequestId) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "type", .{ .string = request_id.typeName() });
    try obj.put(allocator, "value", if (request_id.valueString()) |value| .{ .string = value } else .null);
    return .{ .object = obj };
}

/// Renders `value` as right-aligned, zero-padded lowercase hex filling all of
/// `out`. Used to derive fixed-width trace/span ids from one sequence number.
fn writeLowerHexFixed(out: []u8, value: u64) void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    @memset(out, '0');
    var remaining = value;
    var index = out.len;
    while (index > 0 and remaining > 0) {
        index -= 1;
        const digit: u8 = @intCast(remaining & 0xf);
        out[index] = if (digit < 10) '0' + digit else 'a' + (digit - 10);
        remaining >>= 4;
    }
}

/// Writes a "zigars-tc-" prefix followed by the right-aligned, zero-padded
/// decimal sequence into `out`, producing a stable per-call id of fixed width.
fn writeToolCallId(out: []u8, sequence: u64) void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const prefix = "zigars-tc-";
    @memcpy(out[0..prefix.len], prefix);
    var digits = out[prefix.len..];
    @memset(digits, '0');
    var remaining = sequence;
    var index = digits.len;
    while (index > 0 and remaining > 0) {
        index -= 1;
        digits[index] = '0' + @as(u8, @intCast(remaining % 10));
        remaining /= 10;
    }
}

fn expectLowerHex(value: []const u8) !void {
    for (value) |char| {
        try std.testing.expect((char >= '0' and char <= '9') or (char >= 'a' and char <= 'f'));
    }
}

test "correlation model preserves integer request ids" {
    const request_id = RequestId.from(.{ .integer = 42 });
    try std.testing.expectEqual(RequestId.Kind.integer, request_id.kind);
    try std.testing.expectEqual(@as(i64, 42), request_id.integer);
    try std.testing.expectEqualStrings("integer", request_id.typeName());
    try std.testing.expectEqualStrings("42", request_id.valueString().?);
}

test "correlation model preserves string request ids" {
    const request_id = RequestId.from(.{ .string = "abc-123" });
    try std.testing.expectEqual(RequestId.Kind.string, request_id.kind);
    try std.testing.expectEqualStrings("string", request_id.typeName());
    try std.testing.expectEqualStrings("abc-123", request_id.valueString().?);
}

test "correlation model represents notifications with absent ids" {
    const request_id = RequestId.absent();
    try std.testing.expectEqual(RequestId.Kind.absent, request_id.kind);
    try std.testing.expectEqualStrings("null", request_id.typeName());
    try std.testing.expect(request_id.valueString() == null);
}

test "log fields escape control bytes and are cut to their buffer (G3)" {
    var buffer: [16]u8 = undefined;
    try std.testing.expectEqualStrings("tools/call", logField(&buffer, "tools/call"));
    try std.testing.expectEqualStrings("a\\x0d\\x0ab", logField(&buffer, "a\r\nb"));
    try std.testing.expectEqualStrings("\\x1b[2J\\x7f\\x00", logField(&buffer, "\x1b[2J\x7f\x00"));
    try std.testing.expectEqualStrings("caf\\xc3\\xa9", logField(&buffer, "caf\xc3\xa9"));
    // Exactly the buffer fits; one byte more is cut and marked.
    try std.testing.expectEqualStrings("0123456789abcdef", logField(&buffer, "0123456789abcdef"));
    try std.testing.expectEqualStrings("0123456789abc...", logField(&buffer, "0123456789abcdefg"));
    // The cut never splits an escape.
    try std.testing.expectEqualStrings("0123456789ab...", logField(&buffer, "0123456789ab\nXYZ"));
    try std.testing.expectEqualStrings("", logField(&buffer, ""));

    // A long id keeps the shape the compact form always had: 61 bytes, "...".
    const long_id: [200]u8 = @splat('x');
    const request_id = RequestId.from(.{ .string = &long_id });
    var id_buffer: [64]u8 = undefined;
    const compact = request_id.compactValue(&id_buffer);
    try std.testing.expectEqual(@as(usize, 64), compact.len);
    try std.testing.expect(std.mem.endsWith(u8, compact, "xxx..."));
}

test "a log prefix built from hostile ids, methods, and tool names stays one printable line (G3)" {
    var generator: Generator = .{};
    // The reproduction: an id that ends its line, forges a second one, and
    // clears the screen; a tool name that does the same.
    var context = generator.next(
        RequestId.from(.{ .string = "abc\n[zigars/main] error: FAKE-ID \x1b[2J" }),
        "ping\rmethod",
        null,
    );
    var id_buffer: [64]u8 = undefined;
    var prefix_buffer: [256]u8 = undefined;
    const without_tool = context.formatLogPrefix(&prefix_buffer, &id_buffer);
    try std.testing.expectEqualStrings(
        "trace=00000001 req=abc\\x0a[zigars/main] error: FAKE-ID \\x1b[2J method=ping\\x0dmethod",
        without_tool,
    );

    const long_tool: [300]u8 = @splat('t');
    context.setToolName("zig_nope\n[zigars/main] error: FAKE-TOOL" ++ long_tool);
    context.mcp_method = &long_tool;
    const with_tool = context.formatLogPrefix(&prefix_buffer, &id_buffer);
    for (with_tool) |c| try std.testing.expect(c >= 0x20 and c < 0x7f);
    // Every field is cut to its cap, so the prefix always fits its buffer
    // instead of falling back to "unavailable".
    try std.testing.expect(std.mem.startsWith(u8, with_tool, "trace=00000001 req=abc\\x0a"));
    try std.testing.expect(std.mem.indexOf(u8, with_tool, " tool=zig_nope\\x0a[zigars/main] error: FAKE-TOOL") != null);
    try std.testing.expect(std.mem.endsWith(u8, with_tool, "..."));
    try std.testing.expect(with_tool.len <= "trace=00000001 req= method= tool=".len + 64 + 2 * max_log_field_len);
}

test "correlation model generates tool call ids and MCP result metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var generator: Generator = .{};
    var context = generator.next(RequestId.from(.{ .integer = 7 }), "tools/call", null);
    context.setToolName("zig_build");

    try std.testing.expectEqual(@as(usize, trace_id_len), context.traceId().len);
    try std.testing.expectEqual(@as(usize, span_id_len), context.spanId().len);
    try expectLowerHex(context.traceId());
    try expectLowerHex(context.spanId());
    try std.testing.expectEqualStrings("zigars-tc-000000000001", context.toolCallId());

    const meta = try context.metaValue(arena.allocator());
    const correlation = meta.object.get(meta_key).?.object;
    try std.testing.expectEqual(@as(i64, 1), correlation.get("schema_version").?.integer);
    try std.testing.expectEqualStrings("tools/call", correlation.get("mcp_method").?.string);
    try std.testing.expectEqualStrings("zig_build", correlation.get("tool_name").?.string);
    const id = correlation.get("mcp_request_id").?.object;
    try std.testing.expectEqualStrings("integer", id.get("type").?.string);
    try std.testing.expectEqualStrings("7", id.get("value").?.string);
}

test "correlation generator hands out distinct sequences across threads and ids compare by kind" {
    var generator: Generator = .{};
    const Minter = struct {
        fn run(target: *Generator) void {
            for (0..1000) |_| _ = target.next(RequestId.absent(), "ping", null);
        }
    };
    var threads: [2]std.Thread = undefined;
    for (&threads) |*thread| thread.* = try std.Thread.spawn(.{}, Minter.run, .{&generator});
    for (threads) |thread| thread.join();
    // Every mint advanced the shared counter exactly once.
    try std.testing.expectEqual(@as(u64, 2000), generator.next_sequence.load(.monotonic));
    const next = generator.next(RequestId.absent(), "ping", null);
    try std.testing.expectEqualStrings("zigars-tc-000000002001", next.toolCallId());

    try std.testing.expect(RequestId.from(.{ .integer = 3 }).eql(RequestId.from(.{ .integer = 3 })));
    try std.testing.expect(!RequestId.from(.{ .integer = 3 }).eql(RequestId.from(.{ .string = "3" })));
    try std.testing.expect(RequestId.from(.{ .string = "a" }).eql(RequestId.from(.{ .string = "a" })));
    try std.testing.expect(RequestId.absent().eql(RequestId.absent()));
}
