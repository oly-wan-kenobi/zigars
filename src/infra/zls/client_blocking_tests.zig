//! LspClient tests for the blocking section around a cancellable request:
//! the token's owner may release shared runtime state only while the request
//! is written and awaited, so the section must hold the write and the wait and
//! close before a timeout, a `$/cancelRequest`, or a write failure is recorded.
const std = @import("std");
const client_mod = @import("client.zig");
const support = @import("client_test_support.zig");
const cancellation = @import("cancellation");

const FakeZls = support.FakeZls;
const LspClient = client_mod.LspClient;
const LspTransport = @import("transport.zig").LspTransport;
const testPipe = support.testPipe;

/// Blocking hook that records how `sendRequestCancellable` brackets its wait:
/// the client state each hook observes shows what ran inside the section.
const BlockingRecorder = struct {
    client: *LspClient,
    begins: usize = 0,
    ends: usize = 0,
    /// Pending requests registered when the section opened.
    pending_at_begin: usize = 0,
    /// A response was stored for a pending request when the section closed.
    responded_at_end: bool = false,
    /// `last_error` was already set when the section closed.
    last_error_at_end: bool = false,
    /// Flips this cancellation state when the section opens.
    cancel_on_begin: ?*cancellation.State = null,

    fn hook(self: *BlockingRecorder) cancellation.BlockingHook {
        return .{ .context = self, .begin = begin, .end = end };
    }

    fn begin(ctx: *anyopaque) void {
        const self: *BlockingRecorder = @ptrCast(@alignCast(ctx));
        self.begins += 1;
        self.client.pending_mutex.lock();
        self.pending_at_begin = self.client.pending.count();
        self.client.pending_mutex.unlock();
        if (self.cancel_on_begin) |state| state.request("test cancellation");
    }

    fn end(ctx: *anyopaque) void {
        const self: *BlockingRecorder = @ptrCast(@alignCast(ctx));
        self.ends += 1;
        self.client.pending_mutex.lock();
        var it = self.client.pending.valueIterator();
        while (it.next()) |pending| {
            if (pending.*.response != null) self.responded_at_end = true;
        }
        self.client.pending_mutex.unlock();
        self.client.last_error_mutex.lock();
        self.last_error_at_end = self.client.last_error != null;
        self.client.last_error_mutex.unlock();
    }
};

test "sendRequestCancellable writes and waits inside one blocking section" {
    const alloc = std.testing.allocator;
    var client_threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer client_threaded.deinit();
    var fake_threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer fake_threaded.deinit();
    const client_io = client_threaded.io();
    const to_server = try testPipe();
    const from_server = try testPipe();

    var fake = FakeZls{
        .allocator = std.heap.smp_allocator,
        .io = fake_threaded.io(),
        .read_end = to_server.read_end,
        .write_end = from_server.write_end,
    };
    const fake_thread = try std.Thread.spawn(.{}, FakeZls.run, .{&fake});

    var client = LspClient.init(alloc, client_io);
    defer client.deinit();
    try client.connect(to_server.write_end, from_server.read_end, null);
    defer {
        client.shutdown() catch {};
        fake_thread.join();
    }

    var recorder: BlockingRecorder = .{ .client = &client };
    var state: cancellation.State = .{ .blocking_hook = recorder.hook() };

    // The handshake runs without a token, so it never opens a blocking section.
    const init_response = try client.initialize(alloc, "file:///tmp/root");
    defer alloc.free(init_response);
    try std.testing.expectEqual(@as(usize, 0), recorder.begins);

    const response = try client.sendRequestCancellable(alloc, "textDocument/hover", .{
        .textDocument = .{ .uri = "file:///tmp/fake.zig" },
        .position = .{ .line = 0, .character = 6 },
    }, state.token());
    defer alloc.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "fake hover") != null);
    try std.testing.expectEqual(@as(usize, 1), recorder.begins);
    try std.testing.expectEqual(@as(usize, 1), recorder.ends);
    // The pending slot was registered before the section opened, and the
    // response arrived before it closed: the wait ran inside the section.
    try std.testing.expectEqual(@as(usize, 1), recorder.pending_at_begin);
    try std.testing.expect(recorder.responded_at_end);
    try std.testing.expectEqual(@as(u32, 0), client.pending.count());
}

test "sendRequestCancellable closes its blocking section before recording a timeout" {
    const alloc = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const to_server = try testPipe();
    defer to_server.read_end.close(io);

    var client = LspClient.initWithTimeout(alloc, io, 20);
    client.zls_stdin = to_server.write_end;
    client.running.store(true, .release);
    defer {
        if (client.zls_stdin) |stdin| {
            stdin.close(io);
            client.zls_stdin = null;
        }
        client.running.store(false, .release);
        client.deinit();
    }

    var recorder: BlockingRecorder = .{ .client = &client };
    var state: cancellation.State = .{ .blocking_hook = recorder.hook() };
    try std.testing.expectError(error.RequestTimeout, client.sendRequestCancellable(alloc, "textDocument/hover", .{}, state.token()));
    try std.testing.expectEqual(@as(usize, 1), recorder.begins);
    try std.testing.expectEqual(@as(usize, 1), recorder.ends);
    try std.testing.expect(!recorder.last_error_at_end);
    const last = (try client.lastError(alloc)).?;
    defer alloc.free(last);
    try std.testing.expectEqualStrings("RequestTimeout", last);
    try std.testing.expectEqual(@as(u32, 0), client.pending.count());
}

test "sendRequestCancellable closes its blocking section before sending $/cancelRequest" {
    const alloc = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const to_server = try testPipe();
    defer to_server.read_end.close(io);

    var client = LspClient.initWithTimeout(alloc, io, 10_000);
    client.zls_stdin = to_server.write_end;
    client.running.store(true, .release);
    defer {
        if (client.zls_stdin) |stdin| {
            stdin.close(io);
            client.zls_stdin = null;
        }
        client.running.store(false, .release);
        client.deinit();
    }

    var state: cancellation.State = .{};
    var recorder: BlockingRecorder = .{ .client = &client, .cancel_on_begin = &state };
    state.blocking_hook = recorder.hook();
    try std.testing.expectError(error.Cancelled, client.sendRequestCancellable(alloc, "textDocument/hover", .{}, state.token()));
    try std.testing.expectEqual(@as(usize, 1), recorder.begins);
    try std.testing.expectEqual(@as(usize, 1), recorder.ends);
    try std.testing.expectEqual(@as(u32, 0), client.pending.count());

    // The request went out inside the section; the cancel notice after it.
    var reader = LspTransport.Reader.init(to_server.read_end, io);
    const request = (try reader.readMessage(alloc)).?;
    defer alloc.free(request);
    try std.testing.expect(std.mem.indexOf(u8, request, "textDocument/hover") != null);
    const cancel = (try reader.readMessage(alloc)).?;
    defer alloc.free(cancel);
    try std.testing.expect(std.mem.indexOf(u8, cancel, "$/cancelRequest") != null);

    // A token cancelled before the call never opens a section.
    var cancelled: cancellation.State = .{ .blocking_hook = recorder.hook() };
    cancelled.request("already cancelled");
    try std.testing.expectError(error.Cancelled, client.sendRequestCancellable(alloc, "textDocument/hover", .{}, cancelled.token()));
    try std.testing.expectEqual(@as(usize, 1), recorder.begins);
}

test "sendRequestCancellable closes its blocking section when the request write fails" {
    const alloc = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const to_server = try testPipe();
    // Nobody can read the request: the write fails with BrokenPipe.
    to_server.read_end.close(io);

    var client = LspClient.initWithTimeout(alloc, io, 10_000);
    client.zls_stdin = to_server.write_end;
    client.running.store(true, .release);
    defer {
        if (client.zls_stdin) |stdin| {
            stdin.close(io);
            client.zls_stdin = null;
        }
        client.running.store(false, .release);
        client.deinit();
    }

    var recorder: BlockingRecorder = .{ .client = &client };
    var state: cancellation.State = .{ .blocking_hook = recorder.hook() };
    if (client.sendRequestCancellable(alloc, "textDocument/hover", .{}, state.token())) |response| {
        alloc.free(response);
        return error.TestUnexpectedResult;
    } else |_| {}
    try std.testing.expectEqual(@as(usize, 1), recorder.begins);
    try std.testing.expectEqual(@as(usize, 1), recorder.ends);
    try std.testing.expectEqual(@as(u32, 0), client.pending.count());
}
