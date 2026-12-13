//! Tests for messages ZLS sends that are not responses: a server-to-client
//! request is answered with JSON-RPC MethodNotFound and is never matched
//! against a pending client request, whatever its id.
const std = @import("std");
const LspClient = @import("client.zig").LspClient;
const LspTransport = @import("transport.zig").LspTransport;
const testPipe = @import("client_test_support.zig").testPipe;

/// Scripted peer that sends requests of its own to the client:
/// 1. answers the client's first request (id 1);
/// 2. once the test says the client is idle, sends two server requests, one
///    with the integer id the client's next request will use and one with a
///    string id, and keeps the client's two replies;
/// 3. on the client's second request (id 2), first sends another server
///    request with that same id, then the real response;
/// 4. answers `shutdown` and leaves on `exit` or end of input.
const ServerRequestPeer = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    read_end: std.Io.File,
    write_end: std.Io.File,
    /// Set by the test after its first request returned.
    client_idle: std.Io.Event = .unset,
    /// Set once both replies of step 2 were read.
    replied: std.Io.Event = .unset,
    replies: [2]?[]const u8 = .{ null, null },

    fn deinit(self: *ServerRequestPeer) void {
        for (self.replies) |reply| {
            if (reply) |bytes| self.allocator.free(bytes);
        }
    }

    /// Thread entry point; closes both pipe ends when the script ends.
    fn run(self: *ServerRequestPeer) void {
        defer self.read_end.close(self.io);
        defer self.write_end.close(self.io);
        self.script() catch {};
    }

    fn script(self: *ServerRequestPeer) !void {
        var reader = LspTransport.Reader.init(self.read_end, self.io);

        self.allocator.free((try reader.readMessage(self.allocator)) orelse return);
        try self.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"first\"}");

        try self.client_idle.wait(self.io);
        try self.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"workspace/configuration\",\"params\":{\"items\":[]}}");
        try self.send("{\"jsonrpc\":\"2.0\",\"id\":\"cfg-1\",\"method\":\"client/registerCapability\",\"params\":{}}");
        for (&self.replies) |*slot| {
            slot.* = (try reader.readMessage(self.allocator)) orelse return;
        }
        self.replied.set(self.io);

        self.allocator.free((try reader.readMessage(self.allocator)) orelse return);
        try self.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"window/workDoneProgress/create\",\"params\":{\"token\":\"t\"}}");
        try self.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":\"second\"}");

        while (try reader.readMessage(self.allocator)) |msg| {
            defer self.allocator.free(msg);
            if (std.mem.indexOf(u8, msg, "\"method\":\"exit\"") != null) return;
            if (std.mem.indexOf(u8, msg, "\"method\":\"shutdown\"") != null) {
                try self.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":null}");
            }
        }
    }

    fn send(self: *ServerRequestPeer, body: []const u8) !void {
        try LspTransport.writeMessage(self.write_end, self.io, body);
    }
};

test "server requests are answered with MethodNotFound and never taken for responses" {
    const alloc = std.testing.allocator;
    var client_threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer client_threaded.deinit();
    var peer_threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer peer_threaded.deinit();
    const io = client_threaded.io();
    const to_server = try testPipe();
    const from_server = try testPipe();

    var peer = ServerRequestPeer{
        .allocator = std.heap.smp_allocator,
        .io = peer_threaded.io(),
        .read_end = to_server.read_end,
        .write_end = from_server.write_end,
    };
    defer peer.deinit();
    const peer_thread = try std.Thread.spawn(.{}, ServerRequestPeer.run, .{&peer});

    var client = LspClient.initWithTimeout(alloc, io, 5_000);
    client.setLogger(.disabled());
    // Closing the client's pipes ends the peer's script, whatever step it is in.
    defer {
        client.deinit();
        peer_thread.join();
    }
    try client.connect(to_server.write_end, from_server.read_end, null);

    const first = try client.sendRequest(alloc, "test/first", .{});
    defer alloc.free(first);
    try std.testing.expect(std.mem.indexOf(u8, first, "\"result\":\"first\"") != null);

    // No request of ours is in flight: both server requests must be answered.
    peer.client_idle.set(io);
    try peer.replied.waitTimeout(io, .{ .duration = .{ .raw = std.Io.Duration.fromMilliseconds(5_000), .clock = .awake } });
    const integer_reply = peer.replies[0].?;
    try std.testing.expect(std.mem.indexOf(u8, integer_reply, "\"id\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, integer_reply, "-32601") != null);
    try std.testing.expect(std.mem.indexOf(u8, integer_reply, "\"method\"") == null);
    const string_reply = peer.replies[1].?;
    try std.testing.expect(std.mem.indexOf(u8, string_reply, "\"id\":\"cfg-1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, string_reply, "-32601") != null);

    // A server request that reuses the id of our in-flight request is not
    // its response; the real response still arrives.
    const second = try client.sendRequest(alloc, "test/second", .{});
    defer alloc.free(second);
    try std.testing.expect(std.mem.indexOf(u8, second, "\"result\":\"second\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, second, "workDoneProgress") == null);
    try std.testing.expect(client.isRunning());
}
