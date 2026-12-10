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

    /// Opens or creates the resolved audit file without truncating existing JSONL.
    /// Allocates and owns a copy of `resolved_path`; caller must call `deinit`
    /// with the same allocator to free it.  Returns `error.InvalidAuditPath` if
    /// the path is empty or has no parent directory component, or if its final
    /// component is a symlink or anything else that is not a regular file: the
    /// log is never written through a link to wherever it points.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, resolved_path: []const u8, mode: Mode) AuditError!Writer {
        // Capture all required dependencies up front so later calls can stay predictable.
        if (resolved_path.len == 0) return error.InvalidAuditPath;
        const parent = std.fs.path.dirname(resolved_path) orelse return error.InvalidAuditPath;
        const name = std.fs.path.basename(resolved_path);
        if (name.len == 0) return error.InvalidAuditPath;
        try std.Io.Dir.cwd().createDirPath(io, parent);
        var parent_dir = try std.Io.Dir.cwd().openDir(io, parent, .{});
        defer parent_dir.close(io);
        const file = try openLogFile(io, parent_dir, name);
        errdefer file.close(io);
        const owned_path = try allocator.dupe(u8, resolved_path);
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
            var parsed = std.json.parseFromSlice(std.json.Value, allocator, payload, .{}) catch {
                try writer.writeAll("null");
                redaction_count.* += 1;
                try fieldName(writer, &first, "redacted_error");
                try jsonString(writer, "invalid_json_payload_not_recorded");
                try writer.writeByte('}');
                return;
            };
            defer parsed.deinit();
            try writeRedactedValue(writer, parsed.value, redaction_count);
        },
    }
    try writer.writeByte('}');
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

fn writeRedactedValue(writer: *std.Io.Writer, value: std.json.Value, redaction_count: *usize) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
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
                    try writeRedactedValue(writer, entry.value_ptr.*, redaction_count);
                }
            }
            try writer.writeByte('}');
        },
        .array => |array| {
            try writer.writeByte('[');
            for (array.items, 0..) |item, index| {
                if (index > 0) try writer.writeByte(',');
                try writeRedactedValue(writer, item, redaction_count);
            }
            try writer.writeByte(']');
        },
        else => try std.json.Stringify.value(value, .{ .whitespace = .minified }, writer),
    }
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

// Heuristic key classifier for redacted mode.  Both exact matches and
// substring presence are checked case-insensitively so variant spellings
// (token, api_token, API-Key, …) are caught without an exhaustive list.
fn isSensitiveKey(key: []const u8) bool {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const sensitive = [_][]const u8{
        "authorization",
        "proxy-authorization",
        "cookie",
        "set-cookie",
        "password",
        "passwd",
        "secret",
        "token",
        "access_token",
        "refresh_token",
        "api_key",
        "apikey",
        "api-key",
        "x-api-key",
    };
    for (sensitive) |needle| {
        if (std.ascii.eqlIgnoreCase(key, needle)) return true;
    }
    return containsIgnoreCase(key, "secret") or
        containsIgnoreCase(key, "token") or
        containsIgnoreCase(key, "password") or
        containsIgnoreCase(key, "api_key") or
        containsIgnoreCase(key, "apikey");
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

    var writer = try Writer.init(allocator, io, path, .metadata);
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

    // A dangling link: the open would create its target outside the workspace.
    const dangling_target = try std.fs.path.join(allocator, &.{ base, "outside", "created.jsonl" });
    defer allocator.free(dangling_target);
    const dangling = try std.fs.path.join(allocator, &.{ base, "ws", "dangling.jsonl" });
    defer allocator.free(dangling);
    try std.Io.Dir.symLinkAbsolute(io, dangling_target, dangling, .{});
    try std.testing.expectError(error.InvalidAuditPath, Writer.init(allocator, io, dangling, .metadata));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "outside/created.jsonl", .{}));

    // A link to a file that exists: the open would append to that file.
    const existing_target = try std.fs.path.join(allocator, &.{ base, "outside", "existing.txt" });
    defer allocator.free(existing_target);
    const live = try std.fs.path.join(allocator, &.{ base, "ws", "live.jsonl" });
    defer allocator.free(live);
    try std.Io.Dir.symLinkAbsolute(io, existing_target, live, .{});
    try std.testing.expectError(error.InvalidAuditPath, Writer.init(allocator, io, live, .metadata));
    const kept = try tmp.dir.readFileAlloc(io, "outside/existing.txt", allocator, .limited(1024));
    defer allocator.free(kept);
    try std.testing.expectEqualStrings("keep\n", kept);

    // A directory is not a log file either.
    const directory = try std.fs.path.join(allocator, &.{ base, "outside" });
    defer allocator.free(directory);
    try std.testing.expectError(error.InvalidAuditPath, Writer.init(allocator, io, directory, .metadata));

    // Nor is a name with a NUL byte, which the open would cut short.
    const cut_short = try std.fs.path.join(allocator, &.{ base, "ws", "audit.jsonl\x00.zig" });
    defer allocator.free(cut_short);
    try std.testing.expectError(error.InvalidAuditPath, Writer.init(allocator, io, cut_short, .metadata));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "ws/audit.jsonl", .{}));
}
