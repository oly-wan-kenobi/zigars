//! One-shot transport adapter that captures a single JSON-RPC response for HTTP POST handling.
const std = @import("std");
const mcp = @import("mcp");

const transport_mod = mcp.transport;

/// Transport implementation that stores the last sent response for HTTP reply.
pub const HttpRequestTransport = struct {
    /// Owned serialized JSON of the most recent response; the HTTP layer reads
    /// it as the reply body. Null until the first send.
    response_message: ?[]const u8 = null,
    is_closed: bool = false,

    const Self = @This();

    /// Frees any captured response message.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        if (self.response_message) |msg| {
            allocator.free(msg);
            self.response_message = null;
        }
    }

    /// Captures an owned copy of the serialized JSON-RPC response. Last write
    /// wins: a prior captured message is freed so only the final send becomes the
    /// HTTP reply body. Server→client *request* frames (e.g. an advisory
    /// `roots/list` triggered by `notifications/initialized`) are dropped: the
    /// one-shot HTTP transport cannot service a round trip, and capturing such a
    /// frame as the HTTP body would corrupt the reply with a request payload.
    pub fn send(self: *Self, _: std.Io, allocator: std.mem.Allocator, message: []const u8) transport_mod.Transport.SendError!void {
        // Keep this logic centralized so callers observe one consistent behavior path.
        if (self.is_closed) return transport_mod.Transport.SendError.ConnectionClosed;

        // Drop server→client *request* frames (e.g. an advisory `roots/list`
        // triggered by `notifications/initialized`): the one-shot HTTP transport
        // cannot service a round trip, and capturing such a frame as the HTTP
        // body would corrupt the reply with a request payload. Responses,
        // errors, and notifications are still captured.
        if (mcp.jsonrpc.parseMessage(allocator, message)) |parsed| {
            defer parsed.deinit();
            if (parsed.message == .request) return;
        } else |_| {}

        const owned = allocator.dupe(u8, message) catch return transport_mod.Transport.SendError.OutOfMemory;
        if (self.response_message) |old| {
            allocator.free(old);
        }
        self.response_message = owned;
    }

    /// Receive is unused for one-shot HTTP requests and returns no message.
    pub fn receive(self: *Self, _: std.Io, _: std.mem.Allocator) transport_mod.Transport.ReceiveError!?[]const u8 {
        if (self.is_closed) return transport_mod.Transport.ReceiveError.ConnectionClosed;
        return null;
    }

    /// Marks the request transport closed.
    pub fn close(self: *Self) void {
        self.is_closed = true;
    }

    /// Exposes this object through the generic MCP transport vtable.
    pub fn transport(self: *Self) transport_mod.Transport {
        // Keep this logic centralized so callers observe one consistent behavior path.
        return .{
            .ptr = self,
            .vtable = &.{
                .send = sendVtable,
                .receive = receiveVtable,
                .close = closeVtable,
            },
        };
    }

    /// Adapts HttpRequestTransport.send to the transport vtable and copies the outgoing message.
    fn sendVtable(ptr: *anyopaque, io: std.Io, allocator: std.mem.Allocator, message: []const u8) transport_mod.Transport.SendError!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.send(io, allocator, message);
    }

    /// Adapts HttpRequestTransport.receive to the transport vtable; HTTP requests are send-only here.
    fn receiveVtable(ptr: *anyopaque, io: std.Io, allocator: std.mem.Allocator) transport_mod.Transport.ReceiveError!?[]const u8 {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.receive(io, allocator);
    }

    /// Adapts HttpRequestTransport.close to the transport vtable without owning extra resources.
    fn closeVtable(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.close();
    }
};
