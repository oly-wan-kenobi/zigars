//! Lightweight stderr logger and correlation-prefix helpers.
//! All log output goes to stderr; stdout is reserved for MCP JSON-RPC.

const std = @import("std");

/// Borrowed request correlation fields used in compact diagnostic prefixes.
pub const CorrelationFields = struct {
    trace_id: []const u8,
    request_id: []const u8,
    method: []const u8,
    tool_name: ?[]const u8 = null,
};

/// Longest rendering of one correlation field in a log prefix.
pub const max_prefix_field_len: usize = 64;

/// Formats a compact request correlation prefix for stderr diagnostics.
/// Writes into `buffer` and returns a slice of it; the slice is valid only
/// while `buffer` is in scope.  Falls back to a static unavailable string on
/// format overflow.
///
/// The request id, method, and tool name come from the client, so each is
/// rendered by `prefixField`: control bytes and non-ASCII are escaped as
/// `\xNN` and the field is cut to `max_prefix_field_len`. A request can
/// therefore neither forge a log line nor send terminal escape sequences
/// through this prefix.
pub fn formatCorrelationPrefix(buffer: []u8, fields: CorrelationFields) []const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var trace_buffer: [max_prefix_field_len]u8 = undefined;
    var request_buffer: [max_prefix_field_len]u8 = undefined;
    var method_buffer: [max_prefix_field_len]u8 = undefined;
    var tool_buffer: [max_prefix_field_len]u8 = undefined;
    const trace_id = prefixField(&trace_buffer, fields.trace_id);
    const request_id = prefixField(&request_buffer, fields.request_id);
    const method = prefixField(&method_buffer, fields.method);
    if (fields.tool_name) |tool_name| {
        return std.fmt.bufPrint(buffer, "trace={s} req={s} method={s} tool={s}", .{
            trace_id,
            request_id,
            method,
            prefixField(&tool_buffer, tool_name),
        }) catch "trace=unavailable req=unavailable method=unavailable";
    }
    return std.fmt.bufPrint(buffer, "trace={s} req={s} method={s}", .{
        trace_id,
        request_id,
        method,
    }) catch "trace=unavailable req=unavailable method=unavailable";
}

/// Renders caller-controlled `text` as one field of a log line: printable
/// ASCII is kept, every other byte becomes `\xNN`, and a rendering longer
/// than `buffer` is cut on an escape boundary and ends in "...".
fn prefixField(buffer: *[max_prefix_field_len]u8, text: []const u8) []const u8 {
    const ellipsis = "...";
    var rendered_len: usize = 0;
    for (text) |c| {
        rendered_len += prefixByteLen(c);
        if (rendered_len > buffer.len) break;
    }
    const truncated = rendered_len > buffer.len;
    const limit = if (truncated) buffer.len - ellipsis.len else buffer.len;
    var len: usize = 0;
    for (text) |c| {
        const need = prefixByteLen(c);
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

fn prefixByteLen(c: u8) usize {
    return if (c >= 0x20 and c < 0x7f) 1 else 4;
}

/// Log severity threshold used by the lightweight process logger.
/// Numeric values allow monotonic comparison: a message is emitted when its
/// level integer is >= the configured minimum.  `off` disables all output.
pub const Level = enum(u8) {
    debug = 0,
    info = 1,
    warn = 2,
    err = 3,
    off = 4,

    /// Returns the static label for this log level.
    fn label(self: Level) []const u8 {
        // Keep this logic centralized so callers observe one consistent behavior path.
        return switch (self) {
            .debug => "debug",
            .info => "info",
            .warn => "warn",
            .err => "error",
            .off => "off",
        };
    }
};

/// Late-bound second destination for log lines, shared by every copy of a
/// Logger. Bootstrap creates it before the logger is copied into long-lived
/// state and attaches the MCP server once the server exists, so lines logged
/// by any thread (ZLS reader, tool worker) can reach the client.
pub const Forwarder = struct {
    lock: std.atomic.Mutex = .unlocked,
    target: ?Target = null,

    /// Receiver of forwarded lines. `wants` and `emit` run on the logging
    /// thread and must be thread-safe; `message` is borrowed for the call.
    pub const Target = struct {
        context: *anyopaque,
        wants: *const fn (context: *anyopaque, level: Level) bool,
        emit: *const fn (context: *anyopaque, level: Level, component: []const u8, message: []const u8) void,
    };

    /// Starts forwarding to `target`.
    pub fn attach(self: *Forwarder, target: Target) void {
        self.acquire();
        defer self.lock.unlock();
        self.target = target;
    }

    /// Stops forwarding. A call already in progress on another thread still
    /// completes against the old target, which must tolerate that.
    pub fn detach(self: *Forwarder) void {
        self.acquire();
        defer self.lock.unlock();
        self.target = null;
    }

    /// The attached target, if any.
    pub fn current(self: *Forwarder) ?Target {
        self.acquire();
        defer self.lock.unlock();
        return self.target;
    }

    fn acquire(self: *Forwarder) void {
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
    }
};

/// Small stderr/discard logger used where observability state is unavailable.
/// This type owns no memory and is safe to copy.  All output goes to stderr;
/// use `Sink.discard` when no I/O handle is available (e.g. in tests).
pub const Logger = struct {
    /// Output target for formatted log lines.
    pub const Sink = enum {
        stderr,
        discard,
    };

    io: ?std.Io = null,
    min_level: Level = .info,
    sink: Sink = .discard,
    /// Optional second destination (the MCP client); borrowed, must outlive
    /// every copy of this logger. `min_level` filters stderr only: the
    /// forwarder's target applies the client's own level.
    forwarder: ?*Forwarder = null,

    /// Creates a logger that writes to stderr using the supplied I/O handle.
    pub fn stderr(io: std.Io) Logger {
        return .{ .io = io, .sink = .stderr };
    }

    /// Creates a logger that drops every message.
    pub fn disabled() Logger {
        return .{};
    }

    /// Returns a copy with a different minimum level.
    pub fn withLevel(self: Logger, min_level: Level) Logger {
        var copy = self;
        copy.min_level = min_level;
        return copy;
    }

    /// Returns a copy that also hands each message to `forwarder`.
    pub fn withForwarder(self: Logger, forwarder: *Forwarder) Logger {
        var copy = self;
        copy.forwarder = forwarder;
        return copy;
    }

    /// Logs a debug message if enabled.
    pub fn debug(self: Logger, component: []const u8, comptime fmt: []const u8, args: anytype) void {
        self.log(.debug, component, fmt, args);
    }

    /// Logs an info message if enabled.
    pub fn info(self: Logger, component: []const u8, comptime fmt: []const u8, args: anytype) void {
        self.log(.info, component, fmt, args);
    }

    /// Logs a warning message if enabled.
    pub fn warn(self: Logger, component: []const u8, comptime fmt: []const u8, args: anytype) void {
        self.log(.warn, component, fmt, args);
    }

    /// Logs an error message if enabled.
    pub fn err(self: Logger, component: []const u8, comptime fmt: []const u8, args: anytype) void {
        self.log(.err, component, fmt, args);
    }

    /// Formats one log line and writes it to stderr and, when attached and
    /// wanted, to the forwarder's target, swallowing I/O failures. Logging
    /// must never interrupt the MCP JSON-RPC stream on stdout.
    pub fn log(self: Logger, level: Level, component: []const u8, comptime fmt: []const u8, args: anytype) void {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const stderr_io: ?std.Io = if (self.enabled(level) and self.sink == .stderr) self.io else null;
        const target: ?Forwarder.Target = if (self.forwarder) |forwarder| forwarder.current() else null;
        const forward = if (target) |value| value.wants(value.context, level) else false;
        if (stderr_io == null and !forward) return;

        // Messages longer than the buffer are cut at the buffer's end.
        var message_buffer: [2048]u8 = undefined;
        var message_writer = std.Io.Writer.fixed(&message_buffer);
        message_writer.print(fmt, args) catch {};
        const message = message_writer.buffered();

        if (stderr_io) |io| writeLine(io, std.Io.File.stderr(), component, level, message);
        if (forward) target.?.emit(target.?.context, level, component, message);
    }

    /// Reports whether messages at this level should be emitted.
    fn enabled(self: Logger, level: Level) bool {
        if (self.min_level == .off) return false;
        return @backingInt(level) >= @backingInt(self.min_level);
    }
};

/// Writes one formatted log line to `file`, swallowing I/O failures. The
/// writer streams (appends at the file offset), so lines from separate calls
/// follow each other even when stderr is redirected to a regular file; a
/// positional writer would start every call at offset 0 and overwrite the
/// lines before it.
fn writeLine(io: std.Io, file: std.Io.File, component: []const u8, level: Level, message: []const u8) void {
    var buffer: [4096]u8 = undefined;
    var writer = file.writerStreaming(io, &buffer);
    writer.interface.print("[zigars/{s}] {s}: {s}\n", .{ component, level.label(), message }) catch {};
    writer.interface.flush() catch {};
}

test "log lines written to a regular file follow each other" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const file = try tmp.dir.createFile(io, "stderr.log", .{});
    defer file.close(io);
    writeLine(io, file, "main", .warn, "first line");
    writeLine(io, file, "zls", .info, "second");
    const text = try tmp.dir.readFileAlloc(io, "stderr.log", std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("[zigars/main] warn: first line\n[zigars/zls] info: second\n", text);
}

test "logger level filtering is monotonic" {
    const logger = Logger.disabled().withLevel(.warn);
    try std.testing.expect(!logger.enabled(.debug));
    try std.testing.expect(!logger.enabled(.info));
    try std.testing.expect(logger.enabled(.warn));
    try std.testing.expect(logger.enabled(.err));
}

test "forwarder hands wanted lines to the attached target, independent of the stderr level" {
    const Capture = struct {
        min: Level = .warn,
        count: usize = 0,
        last_level: Level = .debug,
        last_component: [32]u8 = undefined,
        last_component_len: usize = 0,
        last_message: [64]u8 = undefined,
        last_message_len: usize = 0,

        fn wants(context: *anyopaque, level: Level) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            return @backingInt(level) >= @backingInt(self.min);
        }

        fn emit(context: *anyopaque, level: Level, component: []const u8, message: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.count += 1;
            self.last_level = level;
            @memcpy(self.last_component[0..component.len], component);
            self.last_component_len = component.len;
            @memcpy(self.last_message[0..message.len], message);
            self.last_message_len = message.len;
        }
    };

    var capture: Capture = .{};
    var forwarder: Forwarder = .{};
    // The stderr sink is discarded and its level is `off`; forwarding still applies.
    const logger = Logger.disabled().withLevel(.off).withForwarder(&forwarder);
    logger.warn("lsp", "dropped before attach {d}", .{1});
    try std.testing.expectEqual(@as(usize, 0), capture.count);

    forwarder.attach(.{ .context = &capture, .wants = Capture.wants, .emit = Capture.emit });
    logger.info("lsp", "below the target level", .{});
    try std.testing.expectEqual(@as(usize, 0), capture.count);
    logger.err("docs", "reopen failed: {s}", .{"src/main.zig"});
    try std.testing.expectEqual(@as(usize, 1), capture.count);
    try std.testing.expectEqual(Level.err, capture.last_level);
    try std.testing.expectEqualStrings("docs", capture.last_component[0..capture.last_component_len]);
    try std.testing.expectEqualStrings("reopen failed: src/main.zig", capture.last_message[0..capture.last_message_len]);

    forwarder.detach();
    logger.err("docs", "after detach", .{});
    try std.testing.expectEqual(@as(usize, 1), capture.count);
}
