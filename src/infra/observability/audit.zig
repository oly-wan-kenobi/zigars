//! Append-only JSONL audit writer for opt-in forensic operation.
//! Output goes to the configured audit file, never to stdout.
//! Three retention modes control payload inclusion: metadata (hash+size only),
//! redacted (secret-like JSON fields masked), and full (raw payloads verbatim).
const std = @import("std");
const builtin = @import("builtin");
const Mutex = @import("../process/sync.zig").Mutex;
const ports = @import("../../app/ports.zig");

/// Audit payload retention mode.  Controls how much of the raw MCP payload
/// appears in each JSONL record.  Callers choose a mode at bootstrap; the
/// Writer enforces it on every append without further input from handlers.
pub const Mode = enum {
    metadata,
    redacted,
    full,

    /// Stable CLI/config text for this mode.
    pub fn text(self: Mode) []const u8 {
        return @tagName(self);
    }
};

/// Errors raised by audit configuration and writing.
pub const AuditError = error{
    InvalidAuditMode,
    InvalidAuditPath,
    AuditDisabled,
} || std.mem.Allocator.Error || std.Io.File.OpenError || std.Io.Dir.OpenError || std.Io.Dir.CreateDirPathError || std.Io.File.StatError || std.Io.File.WritePositionalError || std.Io.File.LengthError;

/// Correlation snapshot supplied by the MCP adapter through the audit sink port.
pub const Correlation = ports.AuditCorrelation;

/// One audit event rendered as a single JSONL record; defined by the app audit
/// sink port so the MCP adapter constructs events without importing infra.
pub const Event = ports.AuditEvent;

/// Append-only audit log writer. The file path is resolved by bootstrap policy.
/// Thread-safe: append serializes concurrent writers through the internal mutex.
/// The writer does not allocate after init; each append allocates a temporary
/// line buffer and frees it before returning.
pub const Writer = struct {
    io: std.Io,
    file: ?std.Io.File = null,
    mode: Mode = .metadata,
    path: []const u8 = "",
    mutex: Mutex = .{},
    records_written: u64 = 0,

    /// Opens or creates the audit log `name` in `parent` without truncating
    /// existing JSONL. `parent` is a directory handle the caller opened
    /// through the workspace sandbox (bootstrap uses
    /// `Workspace.openResolvedParent`), so no path string is walked here and
    /// a directory swapped for a symlink after resolution is never followed;
    /// the caller keeps and closes it. `path` is the canonical path shown in
    /// diagnostics: the writer owns a copy, so call `deinit` with the same
    /// allocator. Returns `error.InvalidAuditPath` if `name` is empty or the
    /// entry at it is a symlink or anything else that is not a regular file:
    /// the log is never written through a link to wherever it points.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, parent: std.Io.Dir, name: []const u8, path: []const u8, mode: Mode) AuditError!Writer {
        // Capture all required dependencies up front so later calls can stay predictable.
        if (name.len == 0 or std.mem.indexOfScalar(u8, name, '/') != null) return error.InvalidAuditPath;
        const file = try openLogFile(io, parent, name);
        errdefer file.close(io);
        const owned_path = try allocator.dupe(u8, path);
        return .{
            .io = io,
            .file = file,
            .mode = mode,
            .path = owned_path,
            .mutex = Mutex.init(io),
        };
    }

    /// Closes the audit file and releases the owned path.
    pub fn deinit(self: *Writer, allocator: std.mem.Allocator) void {
        // Only release owned state here to avoid invalidating borrowed data.
        if (self.file) |file| {
            file.close(self.io);
            self.file = null;
        }
        if (self.path.len > 0) {
            allocator.free(self.path);
            self.path = "";
        }
    }

    /// Serializes `event` as one JSONL line and appends it to the file.  The
    /// file is open in append mode, so the kernel places every line at the
    /// end of the file as it is at that moment, also when another process
    /// writes to the same log.  The allocator is used only for the temporary
    /// line buffer; ownership does not transfer.  Returns `error.AuditDisabled`
    /// when the file handle has not been opened.
    pub fn append(self: *Writer, allocator: std.mem.Allocator, event: Event) !void {
        const file = self.file orelse return error.AuditDisabled;
        var aw: std.Io.Writer.Allocating = .init(allocator);
        errdefer aw.deinit();
        try writeEvent(&aw.writer, allocator, self.io, self.mode, event);
        try aw.writer.writeByte('\n');
        const line = try aw.toOwnedSlice();
        defer allocator.free(line);

        self.mutex.lock();
        defer self.mutex.unlock();
        // One line at a time, so concurrent callers never interleave partial
        // lines.
        if (append_mode_open) {
            try file.writeStreamingAll(self.io, line);
        } else {
            // No append-mode open here: write at the length read under the lock.
            const offset = try file.length(self.io);
            try file.writePositionalAll(self.io, line, offset);
        }
        self.records_written +|= 1;
    }

    /// Projects this writer as the app-side audit sink port. The adapter holds
    /// only the port and never imports this infra module.
    pub fn sink(self: *Writer) ports.AuditSink {
        return .{ .ptr = self, .vtable = &sink_vtable };
    }

    const sink_vtable: ports.AuditSink.VTable = .{ .append = sinkAppend };

    fn sinkAppend(ptr: *anyopaque, allocator: std.mem.Allocator, event: ports.AuditEvent) ports.AuditSink.AuditError!void {
        const self: *Writer = @ptrCast(@alignCast(ptr));
        // Collapse I/O-specific errors into WriteFailed so callers only need to
        // handle the narrow port error set without importing infra types.
        self.append(allocator, event) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.AuditDisabled => error.AuditDisabled,
            else => error.WriteFailed,
        };
    }
};

/// Whether `openLogFile` opens the log in the operating system's append mode.
/// Windows keeps the std open, which has no such mode.
const append_mode_open = builtin.os.tag != .windows;

/// Opens the audit log `name` in `parent` for appending, creating it when it
/// is missing and never truncating it.
///
/// The final component is not followed when it is a symlink, dangling or not,
/// and what was opened must be a regular file; otherwise the result is
/// `error.InvalidAuditPath`. The open does not block, so a FIFO placed at the
/// path cannot hang startup. std.Io has neither an append nor a non-blocking
/// open, hence the direct `openat`.
fn openLogFile(io: std.Io, parent: std.Io.Dir, name: []const u8) AuditError!std.Io.File {
    if (!append_mode_open) {
        return parent.createFile(io, name, .{ .read = true, .truncate = false });
    }
    // std.posix asserts on a NUL in the path instead of returning an error.
    if (std.mem.indexOfScalar(u8, name, 0) != null) return error.InvalidAuditPath;
    var flags: std.posix.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true };
    if (@hasField(std.posix.O, "NOCTTY")) flags.NOCTTY = true;
    if (@hasField(std.posix.O, "LARGEFILE")) flags.LARGEFILE = true;
    const fd = std.posix.openat(parent.handle, name, flags, 0o666) catch |err| switch (err) {
        // A symlink (O_NOFOLLOW), a directory, or a FIFO or device that
        // nothing is serving.
        error.SymLinkLoop, error.IsDir, error.NoDevice, error.WouldBlock => return error.InvalidAuditPath,
        else => |e| return e,
    };
    // O_NONBLOCK stays set; it has no effect on writes to a regular file.
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    errdefer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file) return error.InvalidAuditPath;
    return file;
}

/// Parses the CLI text for an audit log mode.
/// Returns null for any value that does not match a known mode label exactly.
pub fn parseMode(value: []const u8) ?Mode {
    if (std.mem.eql(u8, value, "metadata")) return .metadata;
    if (std.mem.eql(u8, value, "redacted")) return .redacted;
    if (std.mem.eql(u8, value, "full")) return .full;
    return null;
}

fn writeEvent(writer: *std.Io.Writer, allocator: std.mem.Allocator, io: std.Io, mode: Mode, event: Event) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    try writer.writeByte('{');
    var first = true;
    try fieldName(writer, &first, "schema_version");
    try writer.print("{d}", .{1});
    try fieldName(writer, &first, "ts_unix_ms");
    try writer.print("{d}", .{@divTrunc(std.Io.Clock.now(.real, io).nanoseconds, std.time.ns_per_ms)});
    try fieldName(writer, &first, "event");
    try jsonString(writer, event.event);
    try fieldName(writer, &first, "direction");
    try jsonString(writer, event.direction);
    try fieldName(writer, &first, "transport");
    try jsonString(writer, event.transport);
    try fieldName(writer, &first, "mcp_method");
    try optionalJsonString(writer, event.mcp_method);
    try fieldName(writer, &first, "mcp_request_id");
    try requestIdObject(writer, event.mcp_request_id_type, event.mcp_request_id_value);
    try fieldName(writer, &first, "correlation");
    if (event.correlation) |corr| try correlationObject(writer, corr) else try writer.writeAll("null");
    try fieldName(writer, &first, "tool_name");
    try optionalJsonString(writer, event.tool_name);
    try fieldName(writer, &first, "duration_ms");
    if (event.duration_ms) |duration| try writer.print("{d}", .{duration}) else try writer.writeAll("null");
    try fieldName(writer, &first, "ok");
    if (event.ok) |ok| try writer.writeAll(if (ok) "true" else "false") else try writer.writeAll("null");
    try fieldName(writer, &first, "is_error");
    try writer.writeAll(if (event.is_error) "true" else "false");
    var redaction_count: usize = 0;
    try fieldName(writer, &first, "payload");
    try payloadObject(writer, allocator, mode, event.payload orelse "", &redaction_count);
    try fieldName(writer, &first, "redactions");
    try redactionsArray(writer, mode, redaction_count);
    try writer.writeByte('}');
}

fn payloadObject(writer: *std.Io.Writer, allocator: std.mem.Allocator, mode: Mode, payload: []const u8, redaction_count: *usize) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(payload, &digest, .{});
    const digest_hex = std.fmt.bytesToHex(digest, .lower);

    try writer.writeByte('{');
    var first = true;
    try fieldName(writer, &first, "mode");
    try jsonString(writer, mode.text());
    try fieldName(writer, &first, "sha256");
    try jsonString(writer, &digest_hex);
    try fieldName(writer, &first, "size");
    try writer.print("{d}", .{payload.len});
    switch (mode) {
        .metadata => {},
        .full => {
            try fieldName(writer, &first, "raw_json");
            try jsonString(writer, payload);
        },
        .redacted => {
            try fieldName(writer, &first, "redacted_json");
            // The payload is whatever a peer or a backend sent. Measure its
            // nesting on the token stream first: a payload nested past the
            // limit is never built into a tree, let alone walked.
            const not_recorded: ?[]const u8 = switch (try payloadNesting(allocator, payload)) {
                .within_limit => null,
                .too_deep => "payload_nested_too_deeply_not_recorded",
                .invalid_json => "invalid_json_payload_not_recorded",
            };
            const parsed: ?std.json.Parsed(std.json.Value) = if (not_recorded == null)
                std.json.parseFromSlice(std.json.Value, allocator, payload, .{}) catch null
            else
                null;
            defer if (parsed) |value| value.deinit();
            if (parsed) |value| {
                try writeRedactedValue(writer, allocator, value.value, redaction_count, 1);
            } else {
                try writer.writeAll("null");
                redaction_count.* += 1;
                try fieldName(writer, &first, "redacted_error");
                try jsonString(writer, not_recorded orelse "invalid_json_payload_not_recorded");
            }
        },
    }
    try writer.writeByte('}');
}

/// Deepest array/object nesting a redacted payload may have (the payload's
/// own top-level value is level 1). Deeper payloads are recorded by hash and
/// size only.
pub const max_redacted_depth: usize = 256;

const Nesting = enum { within_limit, too_deep, invalid_json };

/// Scans `payload` with std's JSON tokenizer, which keeps one bit per open
/// container and builds no values, and stops at the first container nested
/// deeper than `max_redacted_depth`.
fn payloadNesting(allocator: std.mem.Allocator, payload: []const u8) error{OutOfMemory}!Nesting {
    return nestingWithin(allocator, payload, max_redacted_depth);
}

/// `payloadNesting` with the deepest allowed level given by the caller.
fn nestingWithin(allocator: std.mem.Allocator, payload: []const u8, max_depth: usize) error{OutOfMemory}!Nesting {
    var scanner = std.json.Scanner.initCompleteInput(allocator, payload);
    defer scanner.deinit();
    while (true) {
        const token = scanner.next() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SyntaxError, error.UnexpectedEndOfInput, error.BufferUnderrun => return .invalid_json,
        };
        switch (token) {
            .object_begin, .array_begin => if (scanner.stackHeight() > max_depth) return .too_deep,
            .end_of_document => return .within_limit,
            else => {},
        }
    }
}

fn correlationObject(writer: *std.Io.Writer, corr: Correlation) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    try writer.writeByte('{');
    var first = true;
    try fieldName(writer, &first, "schema_version");
    try writer.print("{d}", .{corr.schema_version});
    try fieldName(writer, &first, "mcp_request_id");
    try requestIdObject(writer, corr.mcp_request_id_type, corr.mcp_request_id_value);
    try fieldName(writer, &first, "mcp_method");
    try jsonString(writer, corr.mcp_method);
    try fieldName(writer, &first, "tool_name");
    try optionalJsonString(writer, corr.tool_name);
    try fieldName(writer, &first, "trace_id");
    try jsonString(writer, corr.trace_id);
    try fieldName(writer, &first, "span_id");
    try jsonString(writer, corr.span_id);
    try fieldName(writer, &first, "parent_span_id");
    try optionalJsonString(writer, corr.parent_span_id);
    try fieldName(writer, &first, "tool_call_id");
    try jsonString(writer, corr.tool_call_id);
    try writer.writeByte('}');
}

fn requestIdObject(writer: *std.Io.Writer, kind: []const u8, value: ?[]const u8) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    try writer.writeByte('{');
    var first = true;
    try fieldName(writer, &first, "type");
    try jsonString(writer, kind);
    try fieldName(writer, &first, "value");
    try optionalJsonString(writer, value);
    try writer.writeByte('}');
}

fn redactionsArray(writer: *std.Io.Writer, mode: Mode, redaction_count: usize) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    try writer.writeByte('[');
    if (mode == .metadata) {
        try jsonString(writer, "payload_omitted_metadata_only");
    } else if (mode == .redacted and redaction_count > 0) {
        try jsonString(writer, "secret_like_json_fields");
    }
    try writer.writeByte(']');
}

/// Errors of the mutually recursive redaction writers, named so the
/// recursion through `writeRedactedString` has a fixed error set.
const RedactError = std.Io.Writer.Error || error{OutOfMemory};

/// Writes `value` with secret-like fields masked. `depth` is the nesting level
/// of `value` (1 for the payload itself). The recursion is bounded on its own,
/// whatever the caller checked: a container past `max_redacted_depth` is
/// written as a marker string instead of being entered. A string that holds a
/// JSON object or array is redacted too (`writeRedactedString`).
fn writeRedactedValue(writer: *std.Io.Writer, allocator: std.mem.Allocator, value: std.json.Value, redaction_count: *usize, depth: usize) RedactError!void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    switch (value) {
        .object, .array => if (depth > max_redacted_depth) {
            redaction_count.* += 1;
            return jsonString(writer, "[NESTED TOO DEEPLY]");
        },
        else => {},
    }
    switch (value) {
        .object => |object| {
            try writer.writeByte('{');
            var first = true;
            var it = object.iterator();
            while (it.next()) |entry| {
                try fieldName(writer, &first, entry.key_ptr.*);
                if (isSensitiveKey(entry.key_ptr.*)) {
                    redaction_count.* += 1;
                    try jsonString(writer, "[REDACTED]");
                } else {
                    try writeRedactedValue(writer, allocator, entry.value_ptr.*, redaction_count, depth + 1);
                }
            }
            try writer.writeByte('}');
        },
        .array => |array| {
            try writer.writeByte('[');
            for (array.items, 0..) |item, index| {
                if (index > 0) try writer.writeByte(',');
                try writeRedactedValue(writer, allocator, item, redaction_count, depth + 1);
            }
            try writer.writeByte(']');
        },
        .string => |text| try writeRedactedString(writer, allocator, text, redaction_count, depth),
        else => try std.json.Stringify.value(value, .{ .whitespace = .minified }, writer),
    }
}

/// Writes the string `text`, found at nesting level `depth`. JSON often
/// travels inside a string: every structured tool result repeats its
/// `structuredContent` as the serialized `content[0].text`, and arguments can
/// carry inline JSON. Masking only the parsed object would leave the same
/// values in clear in that text, so a string holding a JSON object or array is
/// parsed and redacted like the payload, with its levels counted on from
/// `depth`. When something in it is masked, the string is recorded as the
/// redacted JSON (minified); otherwise it is recorded unchanged. A string
/// that is not JSON is recorded as it is, and one nested past the limit is
/// replaced by a marker.
fn writeRedactedString(writer: *std.Io.Writer, allocator: std.mem.Allocator, text: []const u8, redaction_count: *usize, depth: usize) RedactError!void {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const embedded = trimmed.len > 0 and (trimmed[0] == '{' or trimmed[0] == '[');
    if (!embedded) return jsonString(writer, text);
    // The embedded top-level value takes the string's own level.
    switch (try nestingWithin(allocator, trimmed, (max_redacted_depth + 1) -| depth)) {
        .invalid_json => return jsonString(writer, text),
        .too_deep => {
            redaction_count.* += 1;
            return jsonString(writer, "[NESTED TOO DEEPLY]");
        },
        .within_limit => {},
    }
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Valid JSON that std refuses as a value tree (a repeated member
        // name) cannot be walked: keep its members out of the record.
        else => {
            redaction_count.* += 1;
            return jsonString(writer, "[EMBEDDED JSON NOT RECORDED]");
        },
    };
    defer parsed.deinit();
    var inner: std.Io.Writer.Allocating = .init(allocator);
    defer inner.deinit();
    var inner_count: usize = 0;
    try writeRedactedValue(&inner.writer, allocator, parsed.value, &inner_count, depth);
    if (inner_count == 0) return jsonString(writer, text);
    redaction_count.* += inner_count;
    try jsonString(writer, inner.written());
}

fn fieldName(writer: *std.Io.Writer, first: *bool, name: []const u8) !void {
    if (!first.*) try writer.writeByte(',');
    first.* = false;
    try jsonString(writer, name);
    try writer.writeByte(':');
}

fn optionalJsonString(writer: *std.Io.Writer, value: ?[]const u8) !void {
    if (value) |text| try jsonString(writer, text) else try writer.writeAll("null");
}

fn jsonString(writer: *std.Io.Writer, value: []const u8) !void {
    try std.json.Stringify.value(value, .{ .whitespace = .minified }, writer);
}

// Heuristic key classifier for redacted mode.  A key is sensitive when it
// contains any of these terms, case-insensitively, so variant spellings
// (api_token, API-Key, sessionCookie, db_passwd, proxy-authorization,
// client_credentials, ssh_private_key, …) are caught without an exhaustive
// list.  `auth` covers `authorization` and `authentication`; it also masks
// innocent keys such as `author`, which is the safe side to err on for a log
// that promises not to hold secrets.
fn isSensitiveKey(key: []const u8) bool {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const sensitive_terms = [_][]const u8{
        "auth",
        "cookie",
        "password",
        "passwd",
        "secret",
        "token",
        "credential",
        "api_key",
        "apikey",
        "api-key",
        "private_key",
        "privatekey",
        "private-key",
    };
    for (sensitive_terms) |term| {
        if (containsIgnoreCase(key, term)) return true;
    }
    return false;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var index: usize = 0;
    while (index + needle.len <= haystack.len) : (index += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[index .. index + needle.len], needle)) return true;
    }
    return false;
}

test "audit mode parser accepts only supported values" {
    try std.testing.expectEqual(Mode.metadata, parseMode("metadata").?);
    try std.testing.expectEqual(Mode.redacted, parseMode("redacted").?);
    try std.testing.expectEqual(Mode.full, parseMode("full").?);
    try std.testing.expect(parseMode("raw") == null);
}

fn redactedLine(allocator: std.mem.Allocator, payload: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    try writeEvent(&aw.writer, allocator, std.testing.io, .redacted, .{
        .event = "request",
        .direction = "inbound",
        .transport = "stdio",
        .payload = payload,
    });
    return aw.toOwnedSlice();
}

test "redacted mode survives payloads nested to any depth (B11)" {
    const allocator = std.testing.allocator;

    // The reproduction: far deeper than any stack could recurse. The payload
    // is recorded by hash and size, and the line is still one JSON object.
    for ([_]usize{ max_redacted_depth + 1, 5_000, 300_000 }) |depth| {
        const payload = try allocator.alloc(u8, depth * 2);
        defer allocator.free(payload);
        @memset(payload[0..depth], '[');
        @memset(payload[depth..], ']');
        const line = try redactedLine(allocator, payload);
        defer allocator.free(line);
        try std.testing.expect(std.mem.indexOf(u8, line, "\"redacted_json\":null") != null);
        try std.testing.expect(std.mem.indexOf(u8, line, "payload_nested_too_deeply_not_recorded") != null);
        try std.testing.expect(std.mem.indexOf(u8, line, "[[[") == null);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(i64, @intCast(payload.len)), parsed.value.object.get("payload").?.object.get("size").?.integer);
    }

    // Nesting at the limit is still recorded and redacted.
    {
        const depth = max_redacted_depth - 1;
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(allocator);
        @memset(try payload.addManyAsSlice(allocator, depth), '[');
        try payload.appendSlice(allocator, "{\"password\":\"hunter2\",\"safe\":1}");
        @memset(try payload.addManyAsSlice(allocator, depth), ']');
        const line = try redactedLine(allocator, payload.items);
        defer allocator.free(line);
        try std.testing.expect(std.mem.indexOf(u8, line, "hunter2") == null);
        try std.testing.expect(std.mem.indexOf(u8, line, "{\"password\":\"[REDACTED]\",\"safe\":1}") != null);
        try std.testing.expect(std.mem.indexOf(u8, line, "not_recorded") == null);
    }

    // The walk is bounded on its own, whatever its caller checked.
    {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var value: std.json.Value = .{ .string = "leaf" };
        for (0..max_redacted_depth + 50) |_| {
            var array = std.json.Array.init(arena.allocator());
            try array.append(value);
            value = .{ .array = array };
        }
        var aw: std.Io.Writer.Allocating = .init(arena.allocator());
        var redactions: usize = 0;
        try writeRedactedValue(&aw.writer, arena.allocator(), value, &redactions, 1);
        const text = aw.written();
        try std.testing.expect(std.mem.indexOf(u8, text, "[NESTED TOO DEEPLY]") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "leaf") == null);
        try std.testing.expectEqual(@as(usize, 1), redactions);
    }
}

test "redacted mode masks every key that contains a secret-like term (G2)" {
    // Each of these used to be matched only as a whole key, or not at all.
    const masked = [_][]const u8{
        "cookie",             "sessionCookie",       "Set-Cookie",
        "passwd",             "db_passwd",           "password",
        "userPassword",       "api-key",             "X-Api-Key",
        "my-api-key-2",       "api_key",             "apikey",
        "authorization",      "Proxy-Authorization", "http_authorization_header",
        "auth",               "basicAuth",           "credential",
        "client_credentials", "private_key",         "ssh_private_key_pem",
        "privateKey",         "secret",              "client_secret",
        "token",              "access_token",        "refreshToken",
    };
    for (masked) |key| {
        if (!isSensitiveKey(key)) {
            std.debug.print("expected \"{s}\" to be treated as sensitive\n", .{key});
            return error.TestUnexpectedResult;
        }
    }
    for ([_][]const u8{ "path", "name", "method", "id", "content", "key", "public_key", "cook", "pass" }) |key| {
        try std.testing.expect(!isSensitiveKey(key));
    }

    const line = try redactedLine(std.testing.allocator,
        \\{"params":{"sessionCookie":"c00kie","db_passwd":"pw","headers":{"X-Api-Key":"k3y","Proxy-Authorization":"Basic abc"},"ssh_private_key":"-----BEGIN","client_credentials":{"id":"i","value":"v"},"safe":"visible"}}
    );
    defer std.testing.allocator.free(line);
    for ([_][]const u8{ "c00kie", "\"pw\"", "k3y", "Basic abc", "-----BEGIN", "\"v\"" }) |secret| {
        try std.testing.expect(std.mem.indexOf(u8, line, secret) == null);
    }
    try std.testing.expect(std.mem.indexOf(u8, line, "\"safe\":\"visible\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "secret_like_json_fields") != null);
}

test "redacted mode masks secret-like fields in JSON carried inside strings, so no masked value is recorded in clear" {
    const allocator = std.testing.allocator;
    const Case = struct { payload: []const u8, secrets: []const []const u8, kept: []const []const u8 = &.{} };
    const cases = [_]Case{
        // A structured tool result: structuredContent and the text fallback
        // that repeats it. Masking only the object left the text in clear.
        .{
            .payload =
            \\{"jsonrpc":"2.0","id":3,"result":{"content":[{"type":"text","text":"{\"requested_token_budget\":12345678,\"http\":{\"bearer_token\":\"s3cr3t\"},\"safe\":\"visible\"}"}],"isError":false,"structuredContent":{"requested_token_budget":12345678,"http":{"bearer_token":"s3cr3t"},"safe":"visible"}}}
            ,
            .secrets = &.{ "12345678", "s3cr3t" },
            .kept = &.{"visible"},
        },
        // An inbound call: a masked argument, and inline JSON in another one.
        .{
            .payload =
            \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"zigars_output_budget_plan","arguments":{"token_budget":12345678,"content":" {\"password\":\"hunter2\",\"name\":\"kept-name\"} "}}}
            ,
            .secrets = &.{ "12345678", "hunter2" },
            .kept = &.{"kept-name"},
        },
        // JSON in a string in a string.
        .{
            .payload =
            \\{"text":"[{\"inner\":\"{\\\"api_key\\\":\\\"deep-secret\\\"}\"}]"}
            ,
            .secrets = &.{"deep-secret"},
        },
        // A repeated member cannot be walked; its value stays out.
        .{
            .payload =
            \\{"text":"{\"token\":\"first-secret\",\"token\":\"dup-secret\"}"}
            ,
            .secrets = &.{ "first-secret", "dup-secret" },
        },
    };
    for (cases) |case| {
        errdefer std.debug.print("payload: {s}\n", .{case.payload});
        const line = try redactedLine(allocator, case.payload);
        defer allocator.free(line);
        for (case.secrets) |secret| try std.testing.expect(std.mem.indexOf(u8, line, secret) == null);
        for (case.kept) |kept| try std.testing.expect(std.mem.indexOf(u8, line, kept) != null);
        try std.testing.expect(std.mem.indexOf(u8, line, "secret_like_json_fields") != null);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
        parsed.deinit();
    }

    // The redacted text fallback is still the result's JSON, masked.
    {
        const line = try redactedLine(allocator, cases[0].payload);
        defer allocator.free(line);
        const record = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
        defer record.deinit();
        const text = record.value.object.get("payload").?.object.get("redacted_json").?.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string;
        const fallback = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
        defer fallback.deinit();
        try std.testing.expectEqualStrings("[REDACTED]", fallback.value.object.get("requested_token_budget").?.string);
        try std.testing.expectEqualStrings("[REDACTED]", fallback.value.object.get("http").?.object.get("bearer_token").?.string);
        try std.testing.expectEqualStrings("visible", fallback.value.object.get("safe").?.string);
    }

    // Text with nothing to mask, and text that only looks like JSON, are
    // recorded exactly as sent.
    {
        const line = try redactedLine(allocator,
            \\{"a":"{\"path\": \"src/main.zig\",  \"line\": 1}","b":"[1/3] steps","c":"{not json"}
        );
        defer allocator.free(line);
        try std.testing.expect(std.mem.indexOf(u8, line,
            \\"a":"{\"path\": \"src/main.zig\",  \"line\": 1}","b":"[1/3] steps","c":"{not json"
        ) != null);
        try std.testing.expect(std.mem.indexOf(u8, line, "secret_like_json_fields") == null);
    }

    // Embedded JSON counts its levels on from the string's own level.
    {
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(allocator);
        try payload.appendSlice(allocator, "{\"text\":\"");
        @memset(try payload.addManyAsSlice(allocator, max_redacted_depth), '[');
        try payload.appendSlice(allocator, "\\\"nested-secret\\\"");
        @memset(try payload.addManyAsSlice(allocator, max_redacted_depth), ']');
        try payload.appendSlice(allocator, "\"}");
        const line = try redactedLine(allocator, payload.items);
        defer allocator.free(line);
        try std.testing.expect(std.mem.indexOf(u8, line, "nested-secret") == null);
        try std.testing.expect(std.mem.indexOf(u8, line, "[NESTED TOO DEEPLY]") != null);
    }
}

test "audit JSONL modes omit redact or retain payloads intentionally" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const payload =
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"Authorization":"Bearer token","safe":"ok"}}
    ;

    inline for (.{ Mode.metadata, Mode.redacted, Mode.full }) |mode| {
        var aw: std.Io.Writer.Allocating = .init(allocator);
        try writeEvent(&aw.writer, allocator, std.testing.io, mode, .{
            .event = "request",
            .direction = "inbound",
            .transport = "stdio",
            .mcp_method = "tools/call",
            .mcp_request_id_type = "integer",
            .mcp_request_id_value = "1",
            .payload = payload,
        });
        const line = try aw.toOwnedSlice();
        try std.testing.expect(std.mem.indexOf(u8, line, "\"sha256\"") != null);
        if (mode == .metadata) {
            try std.testing.expect(std.mem.indexOf(u8, line, "Bearer token") == null);
            try std.testing.expect(std.mem.indexOf(u8, line, "payload_omitted_metadata_only") != null);
        } else if (mode == .redacted) {
            try std.testing.expect(std.mem.indexOf(u8, line, "Bearer token") == null);
            try std.testing.expect(std.mem.indexOf(u8, line, "[REDACTED]") != null);
        } else {
            try std.testing.expect(std.mem.indexOf(u8, line, "Bearer token") != null);
        }
    }
}

test "audit writer appends after existing content and after other writers" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "audit.jsonl", .data = "{\"earlier\":true}\n" });
    const path = try tmp.dir.realPathFileAlloc(io, "audit.jsonl", allocator);
    defer allocator.free(path);

    var writer = try Writer.init(allocator, io, tmp.dir, "audit.jsonl", path, .metadata);
    defer writer.deinit(allocator);
    const event: Event = .{ .event = "request", .direction = "inbound", .transport = "stdio", .mcp_request_id_type = "null" };
    try writer.append(allocator, event);

    // The descriptor itself is in append mode, so the kernel picks the end of
    // the file for every write; reading the length and writing at that offset
    // leaves a gap in which another process can add a line that is then
    // overwritten.
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        const status = linux.fcntl(writer.file.?.handle, linux.F.GETFL, 0);
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(status));
        const open_flags: linux.O = @bitCast(@as(u32, @truncate(status)));
        try std.testing.expect(open_flags.APPEND);
    }

    // Another process adds a line through its own descriptor. A writer that
    // remembered an offset would put its next record on top of that line.
    {
        var other = try tmp.dir.openFile(io, "audit.jsonl", .{ .mode = .write_only });
        defer other.close(io);
        try other.writePositionalAll(io, "{\"other\":true}\n", try other.length(io));
    }
    try writer.append(allocator, event);
    try std.testing.expectEqual(@as(u64, 2), writer.records_written);

    const bytes = try tmp.dir.readFileAlloc(io, "audit.jsonl", allocator, .limited(64 * 1024));
    defer allocator.free(bytes);
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    try std.testing.expectEqualStrings("{\"earlier\":true}", lines.next().?);
    try std.testing.expect(std.mem.startsWith(u8, lines.next().?, "{\"schema_version\":1,"));
    try std.testing.expectEqualStrings("{\"other\":true}", lines.next().?);
    try std.testing.expect(std.mem.startsWith(u8, lines.next().?, "{\"schema_version\":1,"));
    try std.testing.expect(lines.next() == null);
}

test "audit writer refuses a symlink as the log file and writes nothing through it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "ws");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/existing.txt", .data = "keep\n" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(base);
    var ws = try tmp.dir.openDir(io, "ws", .{});
    defer ws.close(io);

    // A dangling link: the open would create its target outside the workspace.
    const dangling_target = try std.fs.path.join(allocator, &.{ base, "outside", "created.jsonl" });
    defer allocator.free(dangling_target);
    const dangling = try std.fs.path.join(allocator, &.{ base, "ws", "dangling.jsonl" });
    defer allocator.free(dangling);
    try std.Io.Dir.symLinkAbsolute(io, dangling_target, dangling, .{});
    try std.testing.expectError(error.InvalidAuditPath, Writer.init(allocator, io, ws, "dangling.jsonl", dangling, .metadata));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "outside/created.jsonl", .{}));

    // A link to a file that exists: the open would append to that file.
    const existing_target = try std.fs.path.join(allocator, &.{ base, "outside", "existing.txt" });
    defer allocator.free(existing_target);
    const live = try std.fs.path.join(allocator, &.{ base, "ws", "live.jsonl" });
    defer allocator.free(live);
    try std.Io.Dir.symLinkAbsolute(io, existing_target, live, .{});
    try std.testing.expectError(error.InvalidAuditPath, Writer.init(allocator, io, ws, "live.jsonl", live, .metadata));
    const kept = try tmp.dir.readFileAlloc(io, "outside/existing.txt", allocator, .limited(1024));
    defer allocator.free(kept);
    try std.testing.expectEqualStrings("keep\n", kept);

    // A directory is not a log file either.
    try std.testing.expectError(error.InvalidAuditPath, Writer.init(allocator, io, tmp.dir, "outside", base, .metadata));

    // Nor is a name with a NUL byte, which the open would cut short, or a
    // name that is a path rather than one component.
    try std.testing.expectError(error.InvalidAuditPath, Writer.init(allocator, io, ws, "audit.jsonl\x00.zig", base, .metadata));
    try std.testing.expectError(error.InvalidAuditPath, Writer.init(allocator, io, tmp.dir, "ws/audit.jsonl", base, .metadata));
    try std.testing.expectError(error.InvalidAuditPath, Writer.init(allocator, io, ws, "", base, .metadata));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "ws/audit.jsonl", .{}));
}
