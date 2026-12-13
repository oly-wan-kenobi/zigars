//! Pins crash-evidence extraction: sanitizer fusion yields the right
//! classification, a prefixed crash identity, and frame counts bounded by the
//! limit; panic analysis keeps the "unknown panic" fallback; and crash-repro
//! planning classifies the failure kind.
const std = @import("std");

const crash = @import("../../../domain/diagnostics/crash.zig");
const crash_evidence = @import("crash_evidence.zig");

test "sanitizer fusion returns typed classification identity and bounded frames" {
    var result = try crash_evidence.fuseSanitizer(std.testing.allocator, .{
        .source_kind = "content",
        .bytes =
        \\==1==ERROR: AddressSanitizer: heap-use-after-free
        \\#0 0x1 in parse src/main.zig:10
        \\#1 0x2 in caller src/main.zig:20
        ,
        .limit = 1,
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(crash.Sanitizer.asan, result.sanitizer);
    try std.testing.expectEqual(crash.FailureKind.use_after_free, result.failure_kind);
    try std.testing.expect(std.mem.startsWith(u8, result.crash_identity.value, "asan:"));
    try std.testing.expectEqual(@as(usize, 2), result.frames.count);
    try std.testing.expectEqual(@as(usize, 1), result.frames.frames.len);
}

test "panic trace keeps unknown panic fallback and crash repro classification" {
    var panic_result = try crash_evidence.analyzePanicTrace(std.testing.allocator, .{
        .source_kind = "content",
        .bytes = "#0 0x1 in main src/main.zig:1\n",
        .limit = 10,
    });
    defer panic_result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("unknown panic", panic_result.panic_message);
    try std.testing.expect(std.mem.startsWith(u8, panic_result.crash_identity.value, "zig_panic:"));

    var repro = try crash_evidence.planCrashRepro(std.testing.allocator, "SIGSEGV at 0x0\n");
    defer repro.deinit(std.testing.allocator);
    try std.testing.expectEqual(crash.FailureKind.segfault, repro.failure_kind);
    try std.testing.expect(std.mem.startsWith(u8, repro.crash_identity.value, "crash:"));
}

test "crash identity is the same for two runs of the same crash" {
    const allocator = std.testing.allocator;
    // Two Zig 0.17.1 captures of one bounds panic: the thread id changes per
    // run, and addresses change when the binary is position independent.
    const first_run =
        \\thread 22435 panic: index out of bounds: index 3, len 3
        \\/work/gt/p1.zig:4:15: 0x11e5096 in inner (p1.zig)
        \\    return arr[i];
        \\              ^
        \\/work/gt/p1.zig:9:37: 0x11e4dd2 in main (p1.zig)
        \\    std.debug.print("{d}\n", .{inner(i)});
        \\                                    ^
        \\
    ;
    const second_run =
        \\thread 22436 panic: index out of bounds: index 3, len 3
        \\/work/gt/p1.zig:4:15: 0x55d0c0de5096 in inner (p1.zig)
        \\    return arr[i];
        \\              ^
        \\/work/gt/p1.zig:9:37: 0x55d0c0de4dd2 in main (p1.zig)
        \\    std.debug.print("{d}\n", .{inner(i)});
        \\                                    ^
        \\
    ;
    var first = try crash_evidence.analyzePanicTrace(allocator, .{ .source_kind = "content", .bytes = first_run, .limit = 10 });
    defer first.deinit(allocator);
    var second = try crash_evidence.analyzePanicTrace(allocator, .{ .source_kind = "content", .bytes = second_run, .limit = 10 });
    defer second.deinit(allocator);
    try std.testing.expectEqualStrings(first.crash_identity.value, second.crash_identity.value);
    try std.testing.expectEqualStrings("index out of bounds: index 3, len 3", first.panic_message);

    // A different crash site is a different crash.
    const elsewhere = try std.mem.replaceOwned(u8, allocator, first_run, "p1.zig:4:15", "p1.zig:5:15");
    defer allocator.free(elsewhere);
    var other = try crash_evidence.analyzePanicTrace(allocator, .{ .source_kind = "content", .bytes = elsewhere, .limit = 10 });
    defer other.deinit(allocator);
    try std.testing.expect(!std.mem.eql(u8, first.crash_identity.value, other.crash_identity.value));
}
