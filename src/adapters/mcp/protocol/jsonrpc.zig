//! JSON-RPC 2.0 Implementation
//!
//! Message model, parsing, serialization, and factory functions for the
//! requests, responses, notifications, and errors zigars exchanges over MCP.
//!
//! Vendored from mcp.zig 0.0.5 `src/protocol/jsonrpc.zig`
//! (https://github.com/muhammad-fiaz/mcp.zig), trimmed to what zigars uses.
//! Copyright (c) 2025 Muhammad Fiaz. MIT License; see `LICENSE` in this
//! directory and `NOTICE.md` at the repository root.

const std = @import("std");

const types = @import("types.zig");

/// JSON-RPC protocol version.
pub const VERSION = "2.0";

/// A JSON-RPC 2.0 request message.
pub const Request = struct {
    jsonrpc: []const u8 = VERSION,
    id: types.RequestId,
    method: []const u8,
    params: ?std.json.Value = null,
};

/// A JSON-RPC 2.0 notification (request without id).
pub const Notification = struct {
    jsonrpc: []const u8 = VERSION,
    method: []const u8,
    params: ?std.json.Value = null,
};

/// A JSON-RPC 2.0 success response.
pub const Response = struct {
    jsonrpc: []const u8 = VERSION,
    id: types.RequestId,
    result: ?std.json.Value = null,
};

/// A JSON-RPC 2.0 error response.
pub const ErrorResponse = struct {
    jsonrpc: []const u8 = VERSION,
    id: ?types.RequestId,
    @"error": Error,

    /// The `error` member of a JSON-RPC error response.
    pub const Error = struct {
        code: i32,
        message: []const u8,
        data: ?std.json.Value = null,
    };
};

/// Union of all JSON-RPC message types.
pub const Message = union(enum) {
    request: Request,
    notification: Notification,
    response: Response,
    error_response: ErrorResponse,
};

/// Standard JSON-RPC 2.0 error codes and the MCP extension zigars uses.
pub const ErrorCode = struct {
    pub const PARSE_ERROR: i32 = -32700;
    pub const INVALID_REQUEST: i32 = -32600;
    pub const METHOD_NOT_FOUND: i32 = -32601;
    pub const INVALID_PARAMS: i32 = -32602;
    pub const INTERNAL_ERROR: i32 = -32603;
    pub const SERVER_NOT_INITIALIZED: i32 = -32002;
};

/// Errors that can occur during message parsing.
pub const ParseError = error{
    /// The frame is not syntactically valid JSON.
    InvalidJson,
    /// The frame nests arrays and objects deeper than `max_inbound_depth`.
    TooDeep,
    MissingVersion,
    InvalidVersion,
    MissingMethod,
    InvalidMessage,
    OutOfMemory,
};

/// Deepest nesting of arrays and objects accepted in a message from a peer;
/// the message object itself is level 1. (zigars addition, not in mcp.zig.)
///
/// One limit at the parse boundary bounds every later walk over a peer's JSON:
/// std's `Stringify` asserts past 256 levels, and the recursive walks over
/// arguments, audit payloads, and results would otherwise recurse as deep as
/// the peer chose. No MCP message comes near this depth.
pub const max_inbound_depth: usize = 64;

/// Deepest nesting `serializeMessage` writes out. A value nested deeper is
/// replaced by `depth_placeholder`, so serializing never recurses without
/// bound whatever a tool or backend put into a result.
pub const max_outbound_depth: usize = 256;

/// The string written in place of a value nested past `max_outbound_depth`.
pub const depth_placeholder = "[zigars: value nested too deeply was omitted]";

/// Result of parsing a message, keeping the arena alive.
pub const ParsedMessage = struct {
    message: Message,
    parsed: std.json.Parsed(std.json.Value),

    /// Releases the parsed JSON tree that backs every slice in `message`.
    pub fn deinit(self: ParsedMessage) void {
        self.parsed.deinit();
    }
};

/// Parses a JSON-RPC message a peer sent. Fails with `TooDeep`, before any
/// value tree is built, when the frame nests deeper than `max_inbound_depth`.
pub fn parseMessage(allocator: std.mem.Allocator, json_str: []const u8) ParseError!ParsedMessage {
    try checkInboundDepth(allocator, json_str);
    return parseTrustedMessage(allocator, json_str);
}

/// Parses a frame this process serialized itself (a transport re-reading its
/// own outbound message to classify it). No nesting limit applies: a tool
/// result may legitimately nest deeper than a peer is allowed to.
pub fn parseTrustedMessage(allocator: std.mem.Allocator, json_str: []const u8) ParseError!ParsedMessage {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json_str, .{}) catch |err| switch (err) {
        error.OutOfMemory => return ParseError.OutOfMemory,
        // zigars addition: an object that repeats a member name is still
        // JSON; it is refused as a message, not as a syntax error.
        error.DuplicateField => return ParseError.InvalidMessage,
        else => return ParseError.InvalidJson,
    };
    errdefer parsed.deinit();

    const message = parseFromValue(parsed.value) catch |err| {
        return err;
    };

    return ParsedMessage{
        .message = message,
        .parsed = parsed,
    };
}

/// Walks the tokens of `json_str` (std's scanner keeps one bit per open
/// container and builds nothing) and fails as soon as the nesting passes
/// `max_inbound_depth`, or with `InvalidJson` when the frame is not JSON.
fn checkInboundDepth(allocator: std.mem.Allocator, json_str: []const u8) ParseError!void {
    var scanner = std.json.Scanner.initCompleteInput(allocator, json_str);
    defer scanner.deinit();
    while (true) {
        const token = scanner.next() catch |err| switch (err) {
            error.OutOfMemory => return ParseError.OutOfMemory,
            error.SyntaxError, error.UnexpectedEndOfInput, error.BufferUnderrun => return ParseError.InvalidJson,
        };
        switch (token) {
            .object_begin, .array_begin => if (scanner.stackHeight() > max_inbound_depth) return ParseError.TooDeep,
            .end_of_document => return,
            else => {},
        }
    }
}

/// What to answer a frame `parseMessage` refused. (zigars addition.)
pub const Rejection = struct {
    /// `PARSE_ERROR` only when the frame is not JSON at all; a frame that is
    /// JSON but not a JSON-RPC 2.0 message is an `INVALID_REQUEST`.
    code: i32,
    message: []const u8,
    /// The id to echo, when the frame is an object carrying a string or
    /// integer `id` and is not shaped like a response to one of our requests.
    id: ?types.RequestId = null,
    /// Owns the bytes of a string `id`.
    id_storage: ?[]u8 = null,

    pub fn deinit(self: Rejection, allocator: std.mem.Allocator) void {
        if (self.id_storage) |storage| allocator.free(storage);
    }

    /// The error response to send. Valid until `deinit`.
    pub fn response(self: Rejection) ErrorResponse {
        return createErrorResponse(self.id, self.code, self.message, null);
    }
};

/// Explains why `parseMessage` failed on `json_str` with `err`, and recovers
/// the request id when there is one to echo. The frame is scanned, never
/// built into a tree, so this is safe on a frame refused for its depth.
pub fn describeRejection(allocator: std.mem.Allocator, json_str: []const u8, err: ParseError) Rejection {
    switch (err) {
        error.InvalidJson => return .{ .code = ErrorCode.PARSE_ERROR, .message = "Parse error" },
        error.OutOfMemory => return .{ .code = ErrorCode.INTERNAL_ERROR, .message = "Internal error" },
        else => {},
    }
    const probe = probeTopLevel(allocator, json_str);
    const message: []const u8 = switch (err) {
        error.TooDeep => std.fmt.comptimePrint("Invalid Request: JSON nested deeper than {d} levels", .{max_inbound_depth}),
        error.MissingVersion => "Invalid Request: the jsonrpc member is missing; it must be \"2.0\"",
        error.InvalidVersion => "Invalid Request: the jsonrpc member must be \"2.0\"",
        else => switch (probe.shape) {
            .array => "Invalid Request: JSON-RPC batches are not supported; send one message per frame",
            .other => "Invalid Request: a JSON-RPC message must be a JSON object",
            .object => "Invalid Request: not a JSON-RPC 2.0 request, notification, or response",
        },
    };
    // A malformed response is not a request: its id names one of our own
    // requests and is not echoed.
    const echo = probe.id != null and (probe.has_method or !probe.has_reply_member);
    if (!echo) {
        if (probe.id_storage) |storage| allocator.free(storage);
        return .{ .code = ErrorCode.INVALID_REQUEST, .message = message };
    }
    return .{ .code = ErrorCode.INVALID_REQUEST, .message = message, .id = probe.id, .id_storage = probe.id_storage };
}

const TopLevelProbe = struct {
    shape: enum { object, array, other } = .other,
    has_method: bool = false,
    /// The object has a `result` or an `error` member.
    has_reply_member: bool = false,
    id: ?types.RequestId = null,
    id_storage: ?[]u8 = null,
};

/// Reads the members of the outermost object of `json_str` with std's
/// scanner, skipping every value except a string or integer `id`. Stops at the
/// first thing it cannot read and returns what it has.
fn probeTopLevel(allocator: std.mem.Allocator, json_str: []const u8) TopLevelProbe {
    var probe: TopLevelProbe = .{};
    var scanner = std.json.Scanner.initCompleteInput(allocator, json_str);
    defer scanner.deinit();
    switch (scanner.next() catch return probe) {
        .object_begin => probe.shape = .object,
        .array_begin => {
            probe.shape = .array;
            return probe;
        },
        else => return probe,
    }
    var id_seen = false;
    while (true) {
        const key_token = scanner.nextAlloc(allocator, .alloc_if_needed) catch return probe;
        const key: []const u8 = switch (key_token) {
            .string => |borrowed| borrowed,
            .allocated_string => |owned| owned,
            else => return probe,
        };
        defer if (key_token == .allocated_string) allocator.free(key);
        if (std.mem.eql(u8, key, "method")) probe.has_method = true;
        if (std.mem.eql(u8, key, "result") or std.mem.eql(u8, key, "error")) probe.has_reply_member = true;
        if (!std.mem.eql(u8, key, "id")) {
            scanner.skipValue() catch return probe;
            continue;
        }
        // A frame that states its id twice has no id to echo.
        if (id_seen) {
            if (probe.id_storage) |storage| allocator.free(storage);
            probe.id = null;
            probe.id_storage = null;
            scanner.skipValue() catch return probe;
            continue;
        }
        id_seen = true;
        switch (scanner.peekNextTokenType() catch return probe) {
            .string => {
                const owned = switch (scanner.nextAlloc(allocator, .alloc_always) catch return probe) {
                    .allocated_string => |owned| owned,
                    else => return probe,
                };
                probe.id_storage = owned;
                probe.id = .{ .string = owned };
            },
            .number => {
                const token = scanner.nextAlloc(allocator, .alloc_if_needed) catch return probe;
                const text: []const u8 = switch (token) {
                    .number => |borrowed| borrowed,
                    .allocated_number => |owned| owned,
                    else => return probe,
                };
                defer if (token == .allocated_number) allocator.free(text);
                // The same rule `parseMessage` applies through std.json: `-0`,
                // a fraction or an exponent makes a float id, which is refused,
                // so it is not echoed either.
                if (std.json.isNumberFormattedLikeAnInteger(text)) {
                    if (std.fmt.parseInt(i64, text, 10)) |integer| {
                        probe.id = .{ .integer = integer };
                    } else |_| {}
                }
            },
            else => scanner.skipValue() catch return probe,
        }
    }
}

/// Parses a JSON-RPC message from a parsed JSON value.
fn parseFromValue(value: std.json.Value) ParseError!Message {
    if (value != .object) {
        return ParseError.InvalidMessage;
    }

    const obj = value.object;

    if (obj.get("jsonrpc")) |version_val| {
        if (version_val != .string or !std.mem.eql(u8, version_val.string, VERSION)) {
            return ParseError.InvalidVersion;
        }
    } else {
        return ParseError.MissingVersion;
    }

    // zigars addition: a frame with a `method` and also a `result` or `error`
    // is neither a request nor a response. Reading it as a response (as the
    // upstream parser did for `error`) would swallow it without any reply.
    if (obj.get("method") != null and (obj.get("error") != null or obj.get("result") != null)) {
        return ParseError.InvalidMessage;
    }

    if (obj.get("error")) |_| {
        return Message{ .error_response = parseErrorResponse(obj) catch return ParseError.InvalidMessage };
    }

    if (obj.get("method")) |method_val| {
        if (method_val != .string) {
            return ParseError.InvalidMessage;
        }

        if (obj.get("id")) |id_val| {
            return Message{ .request = parseRequest(obj, id_val, method_val.string) catch return ParseError.InvalidMessage };
        } else {
            return Message{ .notification = parseNotification(obj, method_val.string) };
        }
    }

    if (obj.get("id")) |id_val| {
        if (obj.get("result") != null) {
            return Message{ .response = parseResponse(obj, id_val) catch return ParseError.InvalidMessage };
        }
    }

    return ParseError.InvalidMessage;
}

fn parseRequest(obj: std.json.ObjectMap, id_val: std.json.Value, method: []const u8) !Request {
    return Request{
        .id = try parseRequestId(id_val),
        .method = method,
        .params = obj.get("params"),
    };
}

fn parseNotification(obj: std.json.ObjectMap, method: []const u8) Notification {
    return Notification{
        .method = method,
        .params = obj.get("params"),
    };
}

fn parseResponse(obj: std.json.ObjectMap, id_val: std.json.Value) !Response {
    return Response{
        .id = try parseRequestId(id_val),
        .result = obj.get("result"),
    };
}

fn parseErrorResponse(obj: std.json.ObjectMap) !ErrorResponse {
    const error_obj = obj.get("error") orelse return error.InvalidMessage;
    if (error_obj != .object) return error.InvalidMessage;

    const err = error_obj.object;
    // zigars fix: the peer chooses this number; one that does not fit the
    // 32-bit code is a malformed message, not a cast to trust.
    const code = if (err.get("code")) |c| switch (c) {
        .integer => std.math.cast(i32, c.integer) orelse return error.InvalidMessage,
        else => return error.InvalidMessage,
    } else return error.InvalidMessage;

    const message = if (err.get("message")) |m| switch (m) {
        .string => m.string,
        else => return error.InvalidMessage,
    } else return error.InvalidMessage;

    // zigars addition: JSON-RPC writes the id of an error that belongs to no
    // request as `null`, and so does `serializeMessage`; it reads the same
    // as a missing id.
    const id = if (obj.get("id")) |id_val| switch (id_val) {
        .null => null,
        else => try parseRequestId(id_val),
    } else null;

    return ErrorResponse{
        .id = id,
        .@"error" = .{
            .code = code,
            .message = message,
            .data = err.get("data"),
        },
    };
}

fn parseRequestId(value: std.json.Value) !types.RequestId {
    return switch (value) {
        .string => |s| types.RequestId{ .string = s },
        .integer => |i| types.RequestId{ .integer = i },
        else => error.InvalidMessage,
    };
}

/// Serializes a message to a JSON string.
///
/// The output is always valid UTF-8 JSON (RFC 8259): every string, including
/// object keys, string request ids, method names, and error messages, goes
/// through `serializeString`, which escapes `"`, `\`, and all control bytes
/// 0x00-0x1F and replaces invalid UTF-8 with U+FFFD. Non-finite floats are
/// written as `null`. stdout carries these frames, so a raw control byte from
/// a compiler message or an echoed request id must never reach it unescaped.
pub fn serializeMessage(allocator: std.mem.Allocator, message: Message) ![]u8 {
    var buffer: std.ArrayList(u8) = .empty;
    errdefer buffer.deinit(allocator);

    switch (message) {
        .request => |req| try serializeRequest(allocator, &buffer, req),
        .notification => |notif| try serializeNotification(allocator, &buffer, notif),
        .response => |resp| try serializeResponse(allocator, &buffer, resp),
        .error_response => |err| try serializeErrorResponse(allocator, &buffer, err),
    }

    return buffer.toOwnedSlice(allocator);
}

fn serializeRequest(allocator: std.mem.Allocator, buffer: *std.ArrayList(u8), req: Request) !void {
    try buffer.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
    try serializeRequestId(allocator, buffer, req.id);
    try buffer.appendSlice(allocator, ",\"method\":");
    try serializeString(allocator, buffer, req.method);
    if (req.params) |params| {
        try buffer.appendSlice(allocator, ",\"params\":");
        try serializeValue(allocator, buffer, params);
    }
    try buffer.appendSlice(allocator, "}");
}

fn serializeNotification(allocator: std.mem.Allocator, buffer: *std.ArrayList(u8), notif: Notification) !void {
    try buffer.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"method\":");
    try serializeString(allocator, buffer, notif.method);
    if (notif.params) |params| {
        try buffer.appendSlice(allocator, ",\"params\":");
        try serializeValue(allocator, buffer, params);
    }
    try buffer.appendSlice(allocator, "}");
}

fn serializeResponse(allocator: std.mem.Allocator, buffer: *std.ArrayList(u8), resp: Response) !void {
    try buffer.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
    try serializeRequestId(allocator, buffer, resp.id);
    try buffer.appendSlice(allocator, ",\"result\":");
    if (resp.result) |result| {
        try serializeValue(allocator, buffer, result);
    } else {
        try buffer.appendSlice(allocator, "null");
    }
    try buffer.appendSlice(allocator, "}");
}

fn serializeErrorResponse(allocator: std.mem.Allocator, buffer: *std.ArrayList(u8), err: ErrorResponse) !void {
    try buffer.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
    if (err.id) |id| {
        try serializeRequestId(allocator, buffer, id);
    } else {
        try buffer.appendSlice(allocator, "null");
    }
    try buffer.appendSlice(allocator, ",\"error\":{\"code\":");
    var code_buf: [16]u8 = undefined;
    const code_str = std.fmt.bufPrint(&code_buf, "{d}", .{err.@"error".code}) catch "0";
    try buffer.appendSlice(allocator, code_str);
    try buffer.appendSlice(allocator, ",\"message\":");
    try serializeString(allocator, buffer, err.@"error".message);
    if (err.@"error".data) |data| {
        try buffer.appendSlice(allocator, ",\"data\":");
        try serializeValue(allocator, buffer, data);
    }
    try buffer.appendSlice(allocator, "}}");
}

fn serializeRequestId(allocator: std.mem.Allocator, buffer: *std.ArrayList(u8), id: types.RequestId) !void {
    switch (id) {
        .string => |s| try serializeString(allocator, buffer, s),
        .integer => |i| {
            var int_buf: [32]u8 = undefined;
            const int_str = std.fmt.bufPrint(&int_buf, "{d}", .{i}) catch "0";
            try buffer.appendSlice(allocator, int_str);
        },
    }
}

fn serializeValue(allocator: std.mem.Allocator, buffer: *std.ArrayList(u8), value: std.json.Value) !void {
    return serializeValueAt(allocator, buffer, value, 1);
}

/// `depth` is the nesting level of `value` inside the message's `params`,
/// `result`, or error `data`. zigars addition: containers past
/// `max_outbound_depth` are written as `depth_placeholder`, which bounds the
/// recursion.
fn serializeValueAt(allocator: std.mem.Allocator, buffer: *std.ArrayList(u8), value: std.json.Value, depth: usize) !void {
    if (depth > max_outbound_depth and (value == .array or value == .object)) {
        return serializeString(allocator, buffer, depth_placeholder);
    }
    switch (value) {
        .null => try buffer.appendSlice(allocator, "null"),
        .bool => |b| try buffer.appendSlice(allocator, if (b) "true" else "false"),
        .integer => |i| {
            var int_buf: [32]u8 = undefined;
            const int_str = std.fmt.bufPrint(&int_buf, "{d}", .{i}) catch "0";
            try buffer.appendSlice(allocator, int_str);
        },
        .float => |f| try serializeFloat(allocator, buffer, f),
        .string => |s| try serializeString(allocator, buffer, s),
        .array => |arr| {
            try buffer.appendSlice(allocator, "[");
            for (arr.items, 0..) |item, i| {
                if (i > 0) try buffer.appendSlice(allocator, ",");
                try serializeValueAt(allocator, buffer, item, depth + 1);
            }
            try buffer.appendSlice(allocator, "]");
        },
        .object => |obj| {
            try buffer.appendSlice(allocator, "{");
            var first = true;
            var iter = obj.iterator();
            while (iter.next()) |entry| {
                if (!first) try buffer.appendSlice(allocator, ",");
                first = false;
                try serializeString(allocator, buffer, entry.key_ptr.*);
                try buffer.append(allocator, ':');
                try serializeValueAt(allocator, buffer, entry.value_ptr.*, depth + 1);
            }
            try buffer.appendSlice(allocator, "}");
        },
        .number_string => |s| try buffer.appendSlice(allocator, s),
    }
}

/// JSON has no NaN or infinity, so those become `null`. Finite values use
/// decimal notation, or scientific notation when the decimal form is too long.
fn serializeFloat(allocator: std.mem.Allocator, buffer: *std.ArrayList(u8), f: f64) !void {
    if (!std.math.isFinite(f)) return buffer.appendSlice(allocator, "null");
    var float_buf: [64]u8 = undefined;
    const float_str = std.fmt.bufPrint(&float_buf, "{d}", .{f}) catch
        std.fmt.bufPrint(&float_buf, "{e}", .{f}) catch unreachable;
    try buffer.appendSlice(allocator, float_str);
}

/// Writes `s` as a quoted JSON string. Escapes `"` and `\`, writes control
/// bytes 0x00-0x1F as `\b`, `\f`, `\n`, `\r`, `\t`, or `\u00XX`, keeps valid
/// UTF-8 as is, and writes each byte that does not start a valid UTF-8
/// sequence as `\ufffd`, so the frame stays valid JSON for any input bytes.
pub fn serializeString(allocator: std.mem.Allocator, buffer: *std.ArrayList(u8), s: []const u8) !void {
    try buffer.append(allocator, '"');
    var start: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        switch (c) {
            0x20...0x21, 0x23...0x5B, 0x5D...0x7F => i += 1,
            0x00...0x1F, '"', '\\' => {
                try buffer.appendSlice(allocator, s[start..i]);
                try appendControlEscape(allocator, buffer, c);
                i += 1;
                start = i;
            },
            0x80...0xFF => {
                if (validUtf8SequenceLength(s[i..])) |len| {
                    i += len;
                } else {
                    try buffer.appendSlice(allocator, s[start..i]);
                    try buffer.appendSlice(allocator, "\\ufffd");
                    i += 1;
                    start = i;
                }
            },
        }
    }
    try buffer.appendSlice(allocator, s[start..]);
    try buffer.append(allocator, '"');
}

fn appendControlEscape(allocator: std.mem.Allocator, buffer: *std.ArrayList(u8), c: u8) !void {
    switch (c) {
        '"' => try buffer.appendSlice(allocator, "\\\""),
        '\\' => try buffer.appendSlice(allocator, "\\\\"),
        0x08 => try buffer.appendSlice(allocator, "\\b"),
        0x0C => try buffer.appendSlice(allocator, "\\f"),
        '\n' => try buffer.appendSlice(allocator, "\\n"),
        '\r' => try buffer.appendSlice(allocator, "\\r"),
        '\t' => try buffer.appendSlice(allocator, "\\t"),
        else => {
            const hex = "0123456789abcdef";
            const escape = [_]u8{ '\\', 'u', '0', '0', hex[c >> 4], hex[c & 0x0F] };
            try buffer.appendSlice(allocator, &escape);
        },
    }
}

/// Length of the well-formed UTF-8 sequence at the start of `bytes`, or null
/// when it is truncated, overlong, a surrogate half, or above U+10FFFF.
fn validUtf8SequenceLength(bytes: []const u8) ?usize {
    const len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return null;
    if (len > bytes.len) return null;
    _ = std.unicode.utf8Decode(bytes[0..len]) catch return null;
    return len;
}

/// Creates a request message.
pub fn createRequest(id: types.RequestId, method: []const u8, params: ?std.json.Value) Request {
    return Request{
        .id = id,
        .method = method,
        .params = params,
    };
}

/// Creates a notification message.
pub fn createNotification(method: []const u8, params: ?std.json.Value) Notification {
    return Notification{
        .method = method,
        .params = params,
    };
}

/// Creates a success response.
pub fn createResponse(id: types.RequestId, result: ?std.json.Value) Response {
    return Response{
        .id = id,
        .result = result,
    };
}

/// Creates an error response.
pub fn createErrorResponse(id: ?types.RequestId, code: i32, message: []const u8, data: ?std.json.Value) ErrorResponse {
    return ErrorResponse{
        .id = id,
        .@"error" = .{
            .code = code,
            .message = message,
            .data = data,
        },
    };
}

/// Creates a parse error response (-32700).
pub fn createParseError(data: ?std.json.Value) ErrorResponse {
    return createErrorResponse(null, ErrorCode.PARSE_ERROR, "Parse error", data);
}

/// Creates a method not found error response (-32601).
pub fn createMethodNotFound(id: types.RequestId, method: []const u8) ErrorResponse {
    _ = method;
    return createErrorResponse(id, ErrorCode.METHOD_NOT_FOUND, "Method not found", null);
}

/// Creates an invalid params error response (-32602).
pub fn createInvalidParams(id: types.RequestId, message: []const u8) ErrorResponse {
    return createErrorResponse(id, ErrorCode.INVALID_PARAMS, message, null);
}

/// Creates an internal error response (-32603).
pub fn createInternalError(id: types.RequestId, data: ?std.json.Value) ErrorResponse {
    return createErrorResponse(id, ErrorCode.INTERNAL_ERROR, "Internal error", data);
}
