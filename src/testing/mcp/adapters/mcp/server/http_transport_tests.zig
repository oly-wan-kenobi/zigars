//! Pins the HTTP request transport contract: each send overwrites the previous
//! response (request/response lifecycle) while server notifications and
//! requests never become the reply, receive returns null (HTTP is
//! request-driven), and post-close sends/receives return ConnectionClosed.

const std = @import("std");
const mcp = @import("mcp");

const HttpRequestTransport = @import("../../../../../adapters/mcp/server/http_transport.zig").HttpRequestTransport;
const transport_mod = mcp.transport;

test "http request transport captures the latest response and releases the old one" {
    var transport = HttpRequestTransport{};
    defer transport.deinit(std.testing.allocator);

    try transport.send(std.testing.io, std.testing.allocator, "first");
    try std.testing.expectEqualStrings("first", transport.response_message.?);
    try transport.send(std.testing.io, std.testing.allocator, "second");
    try std.testing.expectEqualStrings("second", transport.response_message.?);
}

test "http request transport vtable handles receive and close states" {
    var transport = HttpRequestTransport{};
    defer transport.deinit(std.testing.allocator);

    const tx = transport.transport();
    try tx.vtable.send(tx.ptr, std.testing.io, std.testing.allocator, "response");
    try std.testing.expect((try tx.vtable.receive(tx.ptr, std.testing.io, std.testing.allocator)) == null);
    tx.vtable.close(tx.ptr);
    try std.testing.expect(transport.is_closed);
    try std.testing.expectError(transport_mod.Transport.SendError.ConnectionClosed, tx.vtable.send(tx.ptr, std.testing.io, std.testing.allocator, "late"));
    try std.testing.expectError(transport_mod.Transport.ReceiveError.ConnectionClosed, tx.vtable.receive(tx.ptr, std.testing.io, std.testing.allocator));
}

test "http request transport keeps the response when notifications and requests follow" {
    var transport = HttpRequestTransport{};
    defer transport.deinit(std.testing.allocator);

    try transport.send(std.testing.io, std.testing.allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":1,\"progress\":1}}");
    try std.testing.expect(transport.response_message == null);
    try transport.send(std.testing.io, std.testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{}}");
    try transport.send(std.testing.io, std.testing.allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":\"info\",\"data\":\"late\"}}");
    try transport.send(std.testing.io, std.testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"roots/list\"}");
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{}}", transport.response_message.?);
}
