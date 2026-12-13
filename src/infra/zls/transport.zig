//! LSP transport framing: reads and writes Content-Length-delimited JSON-RPC
//! messages over a pair of Io.File handles (ZLS stdin/stdout).
//!
//! The Reader buffers reads to avoid per-byte syscalls while parsing headers,
//! then reads large bodies directly into the caller-provided allocation.
//!
//! `writeMessageWithin` never waits for the peer past a deadline: a peer that
//! stops reading its input cannot hold the writer once the pipe is full.
const std = @import("std");
const builtin = @import("builtin");
const cancellation = @import("cancellation");

/// True where `writeMessageWithin` can wait for room in the pipe with
/// `poll`; elsewhere (Windows, WASI) it writes with a blocking write.
pub const bounded_writes = builtin.os.tag != .windows and builtin.os.tag != .wasi;

/// Longest single wait for room in the pipe, so the token is checked often.
const write_poll_slice_ms: i64 = 50;

/// When `writeMessageWithin` gives up waiting for the peer to read.
pub const WriteBounds = struct {
    /// Awake-clock time (`std.Io.Clock.now(.awake, io).nanoseconds`) after
    /// which a write still waiting for room fails with `error.WriteTimeout`.
    deadline_ns: i96,
    /// Fails a write still waiting for room with `error.Cancelled` once it fires.
    cancellation: ?cancellation.Token = null,
};

/// Ways `writeMessageWithin` fails.
pub const WriteWithinError = error{
    /// The deadline passed while the pipe was full.
    WriteTimeout,
    /// The token fired while the pipe was full.
    Cancelled,
    /// The peer closed its end of the pipe.
    BrokenPipe,
    /// The handle is not an open, writable descriptor.
    NotOpenForWriting,
    /// Any other write or poll failure.
    InputOutput,
};

/// LSP transport: Content-Length framed JSON-RPC.
/// Format: `Content-Length: N\r\n\r\n<N bytes of JSON>`
pub const LspTransport = struct {
    /// Buffered reader for LSP stdout. Persists between readMessage calls
    /// so that bytes read-ahead during header parsing aren't lost.
    pub const Reader = struct {
        file: std.Io.File,
        io: std.Io,
        buf: [8192]u8 = undefined,
        buf_start: usize = 0,
        buf_end: usize = 0,

        /// Creates a reader that borrows the file handle and preserves buffered bytes between messages.
        pub fn init(file: std.Io.File, io: std.Io) Reader {
            return .{ .file = file, .io = io };
        }

        /// Read one byte from the internal buffer, refilling from the file when empty.
        /// Returns null on EOF or connection reset (not an error).
        fn readByte(self: *Reader) !?u8 {
            // Keep this logic centralized so callers observe one consistent behavior path.
            if (self.buf_start >= self.buf_end) {
                const n = self.file.readStreaming(self.io, &.{&self.buf}) catch |err| switch (err) {
                    error.EndOfStream, error.ConnectionResetByPeer => return null,
                    else => return err,
                };
                if (n == 0) return null;
                self.buf_start = 0;
                self.buf_end = n;
            }
            const byte = self.buf[self.buf_start];
            self.buf_start += 1;
            return byte;
        }

        /// Fill `dest` exactly, draining the internal buffer first, then reading
        /// directly from the file. Returns false on EOF before `dest` is full.
        fn readExact(self: *Reader, dest: []u8) !bool {
            var pos: usize = 0;
            while (pos < dest.len) {
                // Drain buffered bytes first
                const buffered = self.buf_end - self.buf_start;
                if (buffered > 0) {
                    const to_copy = @min(buffered, dest.len - pos);
                    @memcpy(dest[pos..][0..to_copy], self.buf[self.buf_start..][0..to_copy]);
                    self.buf_start += to_copy;
                    pos += to_copy;
                } else {
                    // Buffer empty — read directly into destination for large bodies
                    const n = self.file.readStreaming(self.io, &.{dest[pos..]}) catch |err| switch (err) {
                        error.EndOfStream, error.ConnectionResetByPeer => return false,
                        else => return err,
                    };
                    if (n == 0) return false; // EOF
                    pos += n;
                }
            }
            return true;
        }

        /// Parse one LSP message from the stream.
        /// Returns an allocator-owned body slice, or null on clean EOF.
        /// Errors: HeaderTooLarge, MissingContentLength, MessageTooLarge, or IO error.
        /// 10 MiB body limit guards against malformed or hostile ZLS output.
        pub fn readMessage(self: *Reader, allocator: std.mem.Allocator) !?[]const u8 {
            var content_length: ?usize = null;
            var header_buf: [4096]u8 = undefined;
            var header_pos: usize = 0;

            // Read headers byte by byte (from internal buffer — not 1 syscall/byte)
            while (true) {
                const byte = (try self.readByte()) orelse return null;

                if (header_pos >= header_buf.len) return error.HeaderTooLarge;
                header_buf[header_pos] = byte;
                header_pos += 1;

                // Check for \r\n\r\n end of headers
                if (header_pos >= 4 and
                    header_buf[header_pos - 4] == '\r' and
                    header_buf[header_pos - 3] == '\n' and
                    header_buf[header_pos - 2] == '\r' and
                    header_buf[header_pos - 1] == '\n')
                {
                    break;
                }
            }

            // Parse Content-Length from headers
            const headers = header_buf[0..header_pos];
            var line_iter = std.mem.splitSequence(u8, headers, "\r\n");
            while (line_iter.next()) |line| {
                if (line.len == 0) continue;
                const prefix = "Content-Length: ";
                if (std.mem.startsWith(u8, line, prefix)) {
                    content_length = try std.fmt.parseInt(usize, line[prefix.len..], 10);
                }
            }

            const len = content_length orelse return error.MissingContentLength;
            if (len == 0) return error.MissingContentLength;
            if (len > 10 * 1024 * 1024) return error.MessageTooLarge;

            // Read exact body (drains internal buffer first, then reads directly)
            const body = try allocator.alloc(u8, len);
            var body_owned = true;
            defer if (body_owned) allocator.free(body);

            if (!try self.readExact(body)) return null;

            body_owned = false;
            return body;
        }
    };

    /// Frame `data` with a Content-Length header and write both to `file`.
    /// The header is rendered into a stack buffer; no heap allocation required.
    pub fn writeMessage(file: std.Io.File, io: std.Io, data: []const u8) !void {
        // Keep this logic centralized so callers observe one consistent behavior path.
        var header_buf: [64]u8 = undefined;
        var header_w: std.Io.Writer = .fixed(&header_buf);
        try header_w.print("Content-Length: {d}\r\n\r\n", .{data.len});
        const header = header_w.buffered();

        try file.writeStreamingAll(io, header);
        try file.writeStreamingAll(io, data);
    }

    /// Frames `data` like `writeMessage`, but waits for the peer to make room
    /// in the pipe only until `bounds.deadline_ns`, and stops waiting once
    /// `bounds.cancellation` fires. Bytes go out whenever the pipe has room;
    /// the deadline and the token only end a wait for room. `sent` counts the
    /// frame bytes written, so a caller can tell an untouched stream (0) from
    /// a frame cut short, which leaves the peer's input mid-message.
    ///
    /// The write end is switched to non-blocking mode. It is the caller's own
    /// end of the pipe: the peer reads through a separate open file
    /// description, which keeps its mode. Where `bounded_writes` is false the
    /// frame goes out with a blocking write; the token is checked once before
    /// it and the deadline does not apply.
    pub fn writeMessageWithin(file: std.Io.File, io: std.Io, data: []const u8, bounds: WriteBounds, sent: *usize) WriteWithinError!void {
        var header_buf: [64]u8 = undefined;
        // 64 bytes always hold the header of any usize length.
        const header = std.fmt.bufPrint(&header_buf, "Content-Length: {d}\r\n\r\n", .{data.len}) catch unreachable;
        if (comptime !bounded_writes) {
            if (bounds.cancellation) |token| {
                if (token.isCancelled()) return error.Cancelled;
            }
            for ([_][]const u8{ header, data }) |part| {
                file.writeStreamingAll(io, part) catch |err| return if (err == error.BrokenPipe) error.BrokenPipe else error.InputOutput;
                sent.* += part.len;
            }
            return;
        }
        try setNonBlocking(file.handle);
        try writeAllWithin(file.handle, io, header, bounds, sent);
        try writeAllWithin(file.handle, io, data, bounds, sent);
    }

    /// One-shot readMessage for callers that do not retain a Reader between calls.
    /// Allocates a temporary Reader on the stack; buffered read-ahead is discarded after return.
    pub fn readMessage(file: std.Io.File, io: std.Io, allocator: std.mem.Allocator) !?[]const u8 {
        var reader = Reader.init(file, io);
        return reader.readMessage(allocator);
    }
};

/// Writes all of `bytes` to the non-blocking `fd`. While the pipe is full it
/// polls for room in short slices until `bounds` ends the wait.
fn writeAllWithin(fd: std.posix.fd_t, io: std.Io, bytes: []const u8, bounds: WriteBounds, sent: *usize) WriteWithinError!void {
    const posix = std.posix;
    var rest = bytes;
    while (rest.len > 0) {
        const rc = posix.system.write(fd, rest.ptr, rest.len);
        switch (posix.errno(rc)) {
            .SUCCESS => {
                const written: usize = @intCast(rc);
                // A pipe never accepts zero bytes of a non-empty write.
                if (written == 0) return error.InputOutput;
                rest = rest[written..];
                sent.* += written;
                continue;
            },
            .INTR => continue,
            .AGAIN => {},
            .PIPE => return error.BrokenPipe,
            .BADF => return error.NotOpenForWriting,
            else => return error.InputOutput,
        }
        // The pipe is full: wait for the peer to read, within the bounds.
        if (bounds.cancellation) |token| {
            if (token.isCancelled()) return error.Cancelled;
        }
        const remaining_ns = bounds.deadline_ns - std.Io.Clock.now(.awake, io).nanoseconds;
        if (remaining_ns <= 0) return error.WriteTimeout;
        const remaining_ms = @divTrunc(remaining_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms);
        const wait_ms: i32 = @intCast(@max(1, @min(write_poll_slice_ms, remaining_ms)));
        var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
        if (posix.poll(&fds, wait_ms)) |_| {} else |_| return error.InputOutput;
    }
}

/// Sets O_NONBLOCK on `fd` unless it is already set.
fn setNonBlocking(fd: std.posix.fd_t) WriteWithinError!void {
    const posix = std.posix;
    const current = posix.system.fcntl(fd, posix.F.GETFL, @as(usize, 0));
    if (posix.errno(current) != .SUCCESS) return error.NotOpenForWriting;
    const flags: usize = @intCast(current);
    const Bits = @typeInfo(posix.O).@"struct".backing_integer.?;
    const nonblock: usize = @as(Bits, @bitCast(posix.O{ .NONBLOCK = true }));
    if (flags & nonblock != 0) return;
    if (posix.errno(posix.system.fcntl(fd, posix.F.SETFL, flags | nonblock)) != .SUCCESS) return error.NotOpenForWriting;
}
