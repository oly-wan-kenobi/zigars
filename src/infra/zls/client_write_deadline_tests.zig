//! LspClient tests for writes to a ZLS that stops reading its stdin: a
//! request, a notification, and the teardown handshake each give up within
//! their timeout instead of blocking on the full pipe, a cancelled tool stops
//! waiting, and a client whose frame may be torn is marked unusable so the
//! session restarts ZLS. Also: a failed `initialized` write frees the
//! `initialize` response it was going to return.
const std = @import("std");
const client_mod = @import("client.zig");
const support = @import("client_test_support.zig");
const cancellation = @import("cancellation");
const transport = @import("transport.zig");

const LspClient = client_mod.LspClient;
const testPipe = support.testPipe;

/// Larger than any default pipe buffer, so a write of it cannot finish while
/// nobody reads.
const oversized_len = 4 * 1024 * 1024;

/// Milliseconds since `started_ns` on the awake clock.
fn elapsedMs(io: std.Io, started_ns: i96) i64 {
    return @intCast(@divTrunc(std.Io.Clock.now(.awake, io).nanoseconds - started_ns, std.time.ns_per_ms));
}

/// A client wired to the write end of a pipe nobody reads, as if ZLS hung.
const StalledZls = struct {
    io: std.Io,
    pipe: support.TestPipe,
    client: LspClient,

    fn init(self: *StalledZls, allocator: std.mem.Allocator, io: std.Io, timeout_ms: i64) !void {
        self.io = io;
        self.pipe = try testPipe();
        self.client = LspClient.initWithTimeout(allocator, io, timeout_ms);
        self.client.zls_stdin = self.pipe.write_end;
        self.client.running.store(true, .release);
    }

    fn deinit(self: *StalledZls) void {
        self.client.deinit();
        self.pipe.read_end.close(self.io);
    }
};

/// Writes `len` bytes to `file` with blocking writes; returns when they are
/// all written or the pipe breaks. Used to fill a pipe from another thread.
fn fillPipe(io: std.Io, file: std.Io.File, len: usize) void {
    var chunk: [4096]u8 = undefined;
    @memset(&chunk, 'x');
    var left = len;
    while (left > 0) {
        const n = @min(left, chunk.len);
        file.writeStreamingAll(io, chunk[0..n]) catch return;
        left -= n;
    }
}

test "a notification to a ZLS that stops reading times out and marks the client unusable" {
    if (!transport.bounded_writes) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var zls: StalledZls = undefined;
    try zls.init(alloc, io, 200);
    defer zls.deinit();

    const text = try alloc.alloc(u8, oversized_len);
    defer alloc.free(text);
    @memset(text, 'a');
    const started_ns = std.Io.Clock.now(.awake, io).nanoseconds;
    try std.testing.expectError(error.RequestTimeout, zls.client.sendNotification(alloc, "textDocument/didOpen", .{ .text = text }));
    try std.testing.expect(elapsedMs(io, started_ns) < 10_000);
    // Part of the frame is in the pipe: the stream cannot carry another one.
    try std.testing.expect(!zls.client.isRunning());
    const last = (try zls.client.lastError(alloc)).?;
    defer alloc.free(last);
    try std.testing.expectEqualStrings("WriteTimeout", last);
    try std.testing.expectError(error.NotConnected, zls.client.sendRawNotification(alloc, "initialized"));
}

test "a request to a ZLS that stops reading times out within the request timeout" {
    if (!transport.bounded_writes) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var zls: StalledZls = undefined;
    try zls.init(alloc, io, 200);
    defer zls.deinit();

    const text = try alloc.alloc(u8, oversized_len);
    defer alloc.free(text);
    @memset(text, 'b');
    var state: cancellation.State = .{};
    const started_ns = std.Io.Clock.now(.awake, io).nanoseconds;
    try std.testing.expectError(error.RequestTimeout, zls.client.sendRequestCancellable(alloc, "textDocument/formatting", .{ .text = text }, state.token()));
    try std.testing.expect(elapsedMs(io, started_ns) < 10_000);
    try std.testing.expect(!zls.client.isRunning());
    try std.testing.expectEqual(@as(u32, 0), zls.client.pending.count());
}

/// Cancels `state` after a short delay, from another thread.
fn cancelSoon(io: std.Io, state: *cancellation.State) void {
    io.sleep(std.Io.Duration.fromMilliseconds(100), .awake) catch {};
    state.request("client cancelled");
}

test "cancelling the tool stops a notification write that waits for ZLS" {
    if (!transport.bounded_writes) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var zls: StalledZls = undefined;
    // The request timeout alone would keep the write waiting for a minute.
    try zls.init(alloc, io, 60_000);
    defer zls.deinit();

    const text = try alloc.alloc(u8, oversized_len);
    defer alloc.free(text);
    @memset(text, 'c');
    var state: cancellation.State = .{};
    zls.client.setNotificationToken(state.token());
    defer zls.client.setNotificationToken(null);
    const canceller = try std.Thread.spawn(.{}, cancelSoon, .{ io, &state });
    defer canceller.join();

    const started_ns = std.Io.Clock.now(.awake, io).nanoseconds;
    try std.testing.expectError(error.Cancelled, zls.client.sendNotification(alloc, "textDocument/didChange", .{ .text = text }));
    try std.testing.expect(elapsedMs(io, started_ns) < 10_000);
    // The frame was cut short, so the stream is unusable all the same.
    try std.testing.expect(!zls.client.isRunning());
}

test "teardown gives up on a ZLS whose stdin is full instead of blocking" {
    if (!transport.bounded_writes) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const pipe = try testPipe();

    var client = LspClient.initWithTimeout(alloc, io, 60_000);
    client.zls_stdin = pipe.write_end;
    client.running.store(true, .release);
    client.shutdown_timeout_ms = 200;

    // Another writer fills the pipe and stays blocked until the read end closes.
    const filler = try std.Thread.spawn(.{}, fillPipe, .{ io, pipe.write_end, oversized_len });
    try io.sleep(std.Io.Duration.fromMilliseconds(100), .awake);

    const started_ns = std.Io.Clock.now(.awake, io).nanoseconds;
    client.deinit();
    try std.testing.expect(elapsedMs(io, started_ns) < 10_000);
    try std.testing.expect(client.zls_stdin == null);

    pipe.read_end.close(io);
    filler.join();
}

test "writeMessageWithin reports how much of a frame it wrote" {
    if (!transport.bounded_writes) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const pipe = try testPipe();
    defer pipe.read_end.close(io);
    defer pipe.write_end.close(io);
    const Transport = transport.LspTransport;

    // A frame that fits is written whole, whatever the token says.
    var state: cancellation.State = .{};
    state.request("late");
    var sent: usize = 0;
    const deadline = std.Io.Clock.now(.awake, io).nanoseconds + 50 * std.time.ns_per_ms;
    try Transport.writeMessageWithin(pipe.write_end, io, "{}", .{ .deadline_ns = deadline, .cancellation = state.token() }, &sent);
    try std.testing.expectEqual(@as(usize, "Content-Length: 2\r\n\r\n{}".len), sent);

    // An oversized frame stops at the deadline with part of it written.
    const body = try alloc.alloc(u8, oversized_len);
    defer alloc.free(body);
    @memset(body, 'd');
    sent = 0;
    const short_deadline = std.Io.Clock.now(.awake, io).nanoseconds + 50 * std.time.ns_per_ms;
    try std.testing.expectError(error.WriteTimeout, Transport.writeMessageWithin(pipe.write_end, io, body, .{ .deadline_ns = short_deadline }, &sent));
    try std.testing.expect(sent > 0 and sent < body.len);

    // With the pipe full, a cancelled token returns before writing anything.
    sent = 0;
    const far_deadline = std.Io.Clock.now(.awake, io).nanoseconds + 60 * std.time.ns_per_s;
    try std.testing.expectError(error.Cancelled, Transport.writeMessageWithin(pipe.write_end, io, "{}", .{ .deadline_ns = far_deadline, .cancellation = state.token() }, &sent));
    try std.testing.expectEqual(@as(usize, 0), sent);
}

/// Answers the first request (`initialize`) after closing its own input, so
/// the client's next write (`initialized`) fails with BrokenPipe.
const ClosingZls = struct {
    io: std.Io,
    to_server: support.TestPipe,
    from_server: support.TestPipe,

    fn run(self: *ClosingZls) void {
        var reader = transport.LspTransport.Reader.init(self.to_server.read_end, self.io);
        const request = reader.readMessage(std.heap.smp_allocator) catch null;
        if (request) |body| std.heap.smp_allocator.free(body);
        self.to_server.read_end.close(self.io);
        transport.LspTransport.writeMessage(self.from_server.write_end, self.io,
            \\{"jsonrpc":"2.0","id":1,"result":{"capabilities":{}}}
        ) catch |err| std.log.warn("fake ZLS reply failed: {}", .{err});
    }
};

test "initialize frees its response when the initialized notification cannot be sent" {
    if (!transport.bounded_writes) return error.SkipZigTest;
    // The testing allocator fails the test if the response leaks.
    const alloc = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var fake: ClosingZls = .{ .io = io, .to_server = try testPipe(), .from_server = try testPipe() };

    var client = LspClient.initWithTimeout(alloc, io, 5_000);
    defer client.deinit();
    try client.connect(fake.to_server.write_end, fake.from_server.read_end, null);
    const thread = try std.Thread.spawn(.{}, ClosingZls.run, .{&fake});
    const result = client.initialize(alloc, "file:///workspace");
    thread.join();
    // EOF for the client's reader thread, so deinit can join it.
    fake.from_server.write_end.close(io);
    if (result) |response| {
        alloc.free(response);
        return error.TestUnexpectedResult;
    } else |err| try std.testing.expectEqual(error.BrokenPipe, err);
}
