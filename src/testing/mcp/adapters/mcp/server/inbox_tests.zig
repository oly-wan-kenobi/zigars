//! Unit tests for the reader-to-dispatcher frame inbox: FIFO order, close and
//! drain semantics, bounded waits, explicit wakes, and ownership of unpopped
//! frames.

const std = @import("std");
const inbox_mod = @import("../../../../../adapters/mcp/server/inbox.zig");

const Inbox = inbox_mod.Inbox;

test "inbox pops frames in arrival order and frees unpopped frames on deinit" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var inbox = Inbox.init(allocator);
    defer inbox.deinit();

    try inbox.push(io, try allocator.dupe(u8, "first"));
    try inbox.push(io, try allocator.dupe(u8, "second"));
    try inbox.push(io, try allocator.dupe(u8, "third"));

    const first = inbox.tryPop(io).?;
    defer allocator.free(first);
    try std.testing.expectEqualStrings("first", first);
    const second = inbox.tryPop(io).?;
    defer allocator.free(second);
    try std.testing.expectEqualStrings("second", second);
    // "third" stays queued; deinit must release it (the leak checker enforces it).
    try std.testing.expect(!inbox.drained(io));
}

test "inbox close keeps queued frames poppable then reports drained" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var inbox = Inbox.init(allocator);
    defer inbox.deinit();

    try inbox.push(io, try allocator.dupe(u8, "last"));
    inbox.close(io);

    // A push after close is rejected and the caller keeps ownership.
    const late = try allocator.dupe(u8, "late");
    defer allocator.free(late);
    try std.testing.expectError(error.Closed, inbox.push(io, late));

    try std.testing.expect(!inbox.drained(io));
    switch (inbox.popWait(io, 10)) {
        .frame => |frame| {
            defer allocator.free(frame);
            try std.testing.expectEqualStrings("last", frame);
        },
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expect(inbox.drained(io));
    try std.testing.expect(inbox.popWait(io, 10) == .closed);
    try std.testing.expect(inbox.tryPop(io) == null);
}

test "inbox bounded wait returns idle and wakes advance the epoch" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var inbox = Inbox.init(allocator);
    defer inbox.deinit();

    // Nothing queued and not closed: a bounded wait times out as idle.
    try std.testing.expect(inbox.popWait(io, 5) == .idle);

    // A wake that lands after the epoch was sampled ends the wait immediately.
    const observed = inbox.epoch();
    inbox.wake(io);
    try std.testing.expect(inbox.epoch() != observed);
    inbox.wait(io, observed, .none);

    // Converting budgets: null waits forever, zero is clamped to one millisecond.
    try std.testing.expect(inbox_mod.timeoutFromMs(null) == .none);
    try std.testing.expect(inbox_mod.timeoutFromMs(0) == .duration);
}

test "inbox hands frames from a producer thread to a waiting consumer" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var inbox = Inbox.init(allocator);
    defer inbox.deinit();

    const Producer = struct {
        fn run(target: *Inbox, producer_io: std.Io, producer_allocator: std.mem.Allocator) void {
            for (0..32) |index| {
                const frame = std.fmt.allocPrint(producer_allocator, "frame-{d}", .{index}) catch return;
                target.push(producer_io, frame) catch producer_allocator.free(frame);
            }
            target.close(producer_io);
        }
    };
    const producer = try std.Thread.spawn(.{}, Producer.run, .{ &inbox, io, allocator });
    defer producer.join();

    var received: usize = 0;
    while (true) {
        switch (inbox.popWait(io, 1000)) {
            .frame => |frame| {
                defer allocator.free(frame);
                var expected_buf: [32]u8 = undefined;
                const expected = try std.fmt.bufPrint(&expected_buf, "frame-{d}", .{received});
                try std.testing.expectEqualStrings(expected, frame);
                received += 1;
            },
            .closed => break,
            .idle => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 32), received);
}

test "inbox counts dropped lines, wakes for them, and is not drained until they are taken (E3)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var inbox = Inbox.init(allocator);
    defer inbox.deinit();

    try std.testing.expect(!inbox.takeDroppedLine(io));
    const observed = inbox.epoch();
    inbox.noteDroppedLine(io);
    inbox.noteDroppedLine(io);
    try std.testing.expect(inbox.epoch() != observed);

    // The reader may reach end of input before the dispatcher has answered.
    inbox.close(io);
    try std.testing.expect(!inbox.drained(io));
    try std.testing.expect(inbox.takeDroppedLine(io));
    try std.testing.expect(!inbox.drained(io));
    try std.testing.expect(inbox.takeDroppedLine(io));
    try std.testing.expect(!inbox.takeDroppedLine(io));
    try std.testing.expect(inbox.drained(io));
}
