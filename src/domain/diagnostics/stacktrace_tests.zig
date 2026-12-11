//! Pins parseFrames frame-limit and count semantics, frame symbol extraction,
//! and the looksLikeFrame heuristic against representative debugger line shapes.

const std = @import("std");

const stacktrace = @import("stacktrace.zig");

test "frame parser extracts bounded frames and total count" {
    var frames = try stacktrace.parseFrames(std.testing.allocator,
        \\noise
        \\#0 0x1 in parse src/main.zig:10
        \\frame #1: app`main + 4
        \\#2 0x2 in done src/main.zig:20
    , 2);
    defer frames.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 3), frames.count);
    try std.testing.expectEqual(@as(usize, 2), frames.frames.len);
    try std.testing.expectEqual(@as(usize, 0), frames.frames[0].index);
    try std.testing.expectEqualStrings("parse", frames.frames[0].symbol);
    try std.testing.expectEqualStrings("#0 0x1 in parse src/main.zig", frames.frames[0].location);
    try std.testing.expectEqualStrings("main", frames.frames[1].symbol);
}

test "frame parser classifies common debugger line shapes" {
    try std.testing.expect(stacktrace.looksLikeFrame("#0 0x1 in main src/main.zig:1"));
    try std.testing.expect(stacktrace.looksLikeFrame("frame #0: 0x1 app`main"));
    try std.testing.expect(stacktrace.looksLikeFrame("main at src/main.zig:1"));
    try std.testing.expect(stacktrace.looksLikeFrame("pc:0x1234"));
    try std.testing.expect(!stacktrace.looksLikeFrame("ordinary log line"));
}

// Captured from programs built and run with Zig 0.17.1 (Debug); only the
// directories in front of the file names are shortened.
const zig_segfault =
    \\Segmentation fault at address 0x0
    \\/work/gt/p3.zig:3:5: 0x11e3db4 in main (p3.zig)
    \\    p.* = 1;
    \\    ^
    \\/opt/zig/lib/std/start.zig:788:64: 0x11e36eb in callMain (std.zig)
    \\    if (fn_info.param_types.len == 0) return wrapMain(root.main());
    \\                                                               ^
    \\/opt/zig/lib/std/start.zig:248:5: 0x11e3121 in _start (std.zig)
    \\    asm volatile (switch (native_arch) {
    \\    ^
    \\
;

const zig_test_failures =
    \\2/6 t1.test.fails: expectEqual...expected 1, found 2
    \\FAIL (TestExpectedEqual)
    \\/opt/zig/lib/std/testing.zig:57:5: 0x1252cd4 in expectEqual (t1.zig)
    \\    return expectEqualInner(T, expected, actual);
    \\    ^
    \\/work/gt/t1.zig:4:5: 0x1252d1b in test.fails: expectEqual (t1.zig)
    \\    try std.testing.expectEqual(@as(u32, 1), @as(u32, 2));
    \\    ^
    \\5/6 t1.test.error: fake: name with colon...FAIL (Boom)
    \\/work/gt/t1.zig:14:5: 0x1252b4c in test.error: fake: name with colon (t1.zig)
    \\    return error.Boom;
    \\    ^
    \\
;

test "Zig 0.17 frames parse as path:line:col: 0xADDR in SYMBOL (module)" {
    const allocator = std.testing.allocator;

    // The fault header names the signal; it is not frame 0.
    var segfault = try stacktrace.parseFrames(allocator, zig_segfault, 10);
    defer segfault.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), segfault.count);
    const segfault_symbols = [_][]const u8{ "main", "callMain", "_start" };
    const segfault_locations = [_][]const u8{ "/work/gt/p3.zig:3:5", "/opt/zig/lib/std/start.zig:788:64", "/opt/zig/lib/std/start.zig:248:5" };
    for (segfault.frames, segfault_symbols, segfault_locations) |frame, symbol, location| {
        try std.testing.expectEqualStrings(symbol, frame.symbol);
        try std.testing.expectEqualStrings(location, frame.location);
    }
    try std.testing.expect(!stacktrace.looksLikeFrame("Segmentation fault at address 0x0"));

    // Test names keep their spaces and colons; the location stops before the address.
    var tests = try stacktrace.parseFrames(allocator, zig_test_failures, 10);
    defer tests.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), tests.count);
    try std.testing.expectEqualStrings("expectEqual", tests.frames[0].symbol);
    try std.testing.expectEqualStrings("test.fails: expectEqual", tests.frames[1].symbol);
    try std.testing.expectEqualStrings("/work/gt/t1.zig:4:5", tests.frames[1].location);
    try std.testing.expectEqualStrings("test.error: fake: name with colon", tests.frames[2].symbol);
    try std.testing.expectEqualStrings("/work/gt/t1.zig:14:5", tests.frames[2].location);

    const frame = stacktrace.parseZigFrame("/work/gt/t1.zig:4:5: 0x1252d1b in test.fails: expectEqual (t1.zig)").?;
    try std.testing.expectEqualStrings("0x1252d1b", frame.address);
    try std.testing.expectEqualStrings("t1.zig", frame.module);
    // Missing debug info still has the fixed shape.
    const unknown = stacktrace.parseZigFrame("???:?:?: 0x7f0012345678 in ??? (libc.so.6)").?;
    try std.testing.expectEqualStrings("???", unknown.symbol);
    try std.testing.expectEqualStrings("???:?:?", unknown.location);
    try std.testing.expect(stacktrace.parseZigFrame("src/main.zig:3:5: error: expected type 'u8'") == null);
    try std.testing.expect(stacktrace.parseZigFrame("    return error.Boom;") == null);
}

/// One line of `count` frame-like `:1:1: 0x1 in x` fragments plus `tail`.
fn fragmentLine(allocator: std.mem.Allocator, count: usize, tail: []const u8) ![]u8 {
    var line: std.ArrayList(u8) = .empty;
    errdefer line.deinit(allocator);
    for (0..count) |_| try line.appendSlice(allocator, ":1:1: 0x1 in x");
    try line.appendSlice(allocator, tail);
    return line.toOwnedSlice(allocator);
}

test "a long line of frame-like fragments is parsed in linear time" {
    const allocator = std.testing.allocator;
    // Every `: 0x` of a 448 KB line is a frame candidate; searching for the
    // trailing `(module)` once per candidate made one call take 25 s.
    const io = std.testing.io;
    const started = std.Io.Clock.Timestamp.now(io, .awake);

    const no_module = try fragmentLine(allocator, 32_000, ")");
    defer allocator.free(no_module);
    try std.testing.expect(stacktrace.parseZigFrame(no_module) == null);
    var frames = try stacktrace.parseFrames(allocator, no_module, 4);
    defer frames.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), frames.count);

    // With a module the first complete candidate is the frame.
    const with_module = try fragmentLine(allocator, 32_000, " (m)");
    defer allocator.free(with_module);
    const frame = stacktrace.parseZigFrame(with_module).?;
    try std.testing.expectEqualStrings("m", frame.module);
    try std.testing.expectEqualStrings(":1:1: 0x1 in x:1:1", frame.location);
    try std.testing.expectEqualStrings("0x1", frame.address);

    const elapsed = started.durationTo(std.Io.Clock.Timestamp.now(io, .awake));
    try std.testing.expect(elapsed.raw.toSeconds() < 10);
}
