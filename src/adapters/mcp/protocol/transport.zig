//! MCP Transport Layer
//!
//! The transport interface the zigars server loop drives, and the
//! newline-delimited stdio transport. zigars' loopback HTTP transport lives in
//! `src/adapters/mcp/server/http_transport.zig` and implements this interface.
//!
//! Vendored from mcp.zig 0.0.5 `src/transport/transport.zig`
//! (https://github.com/muhammad-fiaz/mcp.zig), trimmed to what zigars uses.
//! Copyright (c) 2025 Muhammad Fiaz. MIT License; see `LICENSE` in this
//! directory and `NOTICE.md` at the repository root.

const std = @import("std");

/// Generic transport interface for MCP communication.
/// Implementations must provide send, receive, and close operations.
pub const Transport = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    /// Function table an implementation supplies.
    pub const VTable = struct {
        send: *const fn (ptr: *anyopaque, io: std.Io, allocator: std.mem.Allocator, message: []const u8) SendError!void,
        receive: *const fn (ptr: *anyopaque, io: std.Io, allocator: std.mem.Allocator) ReceiveError!?[]const u8,
        close: *const fn (ptr: *anyopaque) void,
    };

    /// Errors a transport may report while sending one message.
    pub const SendError = error{
        ConnectionClosed,
        WriteError,
        OutOfMemory,
    };

    /// Errors a transport may report while receiving one message.
    pub const ReceiveError = error{
        ConnectionClosed,
        ReadError,
        MessageTooLarge,
        OutOfMemory,
        EndOfStream,
    };

    /// Sends a message through the transport.
    pub fn send(self: Transport, io: std.Io, allocator: std.mem.Allocator, message: []const u8) SendError!void {
        return self.vtable.send(self.ptr, io, allocator, message);
    }

    /// Receives a message from the transport (blocking).
    pub fn receive(self: Transport, io: std.Io, allocator: std.mem.Allocator) ReceiveError!?[]const u8 {
        return self.vtable.receive(self.ptr, io, allocator);
    }

    /// Closes the transport connection.
    pub fn close(self: Transport) void {
        self.vtable.close(self.ptr);
    }
};

/// Longest stdio message line the server keeps, in bytes (the newline not
/// counted). A longer line is dropped whole; see `StdioTransport.receiveFrom`.
pub const max_stdio_line_len: usize = 4 * 1024 * 1024;

/// STDIO transport for local process communication.
/// Messages are delimited by newlines and sent via stdin/stdout.
pub const StdioTransport = struct {
    read_buffer: std.ArrayList(u8) = .empty,
    is_closed: bool = false,
    max_message_size: usize = max_stdio_line_len,

    const Self = @This();

    /// Releases resources held by the transport.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        self.read_buffer.deinit(allocator);
    }

    /// Sends a JSON-RPC message to stdout with newline delimiter.
    pub fn send(self: *Self, io: std.Io, _: std.mem.Allocator, message: []const u8) Transport.SendError!void {
        if (self.is_closed) return Transport.SendError.ConnectionClosed;

        const stdout = std.Io.File.stdout();
        stdout.writeStreamingAll(io, message) catch return Transport.SendError.WriteError;
        stdout.writeStreamingAll(io, "\n") catch return Transport.SendError.WriteError;
    }

    /// Receives a JSON-RPC message from stdin (reads until newline).
    pub fn receive(self: *Self, io: std.Io, allocator: std.mem.Allocator) Transport.ReceiveError!?[]const u8 {
        if (self.is_closed) return Transport.ReceiveError.ConnectionClosed;
        return self.receiveFrom(allocator, StdinBytes{ .io = io });
    }

    /// Reads one line from `source`, which yields bytes through
    /// `pub fn next(self) Transport.ReceiveError!?u8` (null at end of input), and
    /// returns it without its newline, owned by the caller. A blank line is
    /// null.
    ///
    /// A line longer than `max_message_size` is `MessageTooLarge`, and so is
    /// one that could not be buffered (`OutOfMemory`): either way the rest of
    /// that line, through its newline, is read and discarded first, so the
    /// next call starts at the next line and never at the tail of this one.
    pub fn receiveFrom(self: *Self, allocator: std.mem.Allocator, source: anytype) Transport.ReceiveError!?[]const u8 {
        self.read_buffer.clearRetainingCapacity();

        while (true) {
            const byte = (try source.next()) orelse {
                if (self.read_buffer.items.len == 0) return Transport.ReceiveError.EndOfStream;
                break;
            };
            if (byte == '\n') break;

            if (self.read_buffer.items.len >= self.max_message_size) {
                try discardLine(source);
                return Transport.ReceiveError.MessageTooLarge;
            }
            self.read_buffer.append(allocator, byte) catch {
                try discardLine(source);
                return Transport.ReceiveError.OutOfMemory;
            };
        }

        if (self.read_buffer.items.len == 0) {
            return null;
        }

        const result = allocator.dupe(u8, self.read_buffer.items) catch {
            return Transport.ReceiveError.OutOfMemory;
        };
        return result;
    }

    /// Reads and drops bytes through the next newline or the end of input.
    fn discardLine(source: anytype) Transport.ReceiveError!void {
        while (try source.next()) |byte| {
            if (byte == '\n') return;
        }
    }

    /// Standard input, one byte per read.
    const StdinBytes = struct {
        io: std.Io,

        fn next(self: StdinBytes) Transport.ReceiveError!?u8 {
            var buf: [1]u8 = undefined;
            const bytes_read = std.Io.File.stdin().readStreaming(self.io, &.{&buf}) catch return Transport.ReceiveError.ReadError;
            return if (bytes_read == 0) null else buf[0];
        }
    };

    /// Closes the transport.
    pub fn close(self: *Self) void {
        self.is_closed = true;
    }

    /// Writes a message to stderr for logging.
    pub fn writeStderr(_: *Self, io: std.Io, message: []const u8) void {
        const stderr = std.Io.File.stderr();
        stderr.writeStreamingAll(io, message) catch {};
        stderr.writeStreamingAll(io, "\n") catch {};
    }

    /// Returns a Transport interface for this STDIO transport.
    pub fn transport(self: *Self) Transport {
        return .{
            .ptr = self,
            .vtable = &.{
                .send = sendVtable,
                .receive = receiveVtable,
                .close = closeVtable,
            },
        };
    }

    fn sendVtable(ptr: *anyopaque, io: std.Io, allocator: std.mem.Allocator, message: []const u8) Transport.SendError!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.send(io, allocator, message);
    }

    fn receiveVtable(ptr: *anyopaque, io: std.Io, allocator: std.mem.Allocator) Transport.ReceiveError!?[]const u8 {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.receive(io, allocator);
    }

    fn closeVtable(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.close();
    }
};
