//! Pins the sanitizer classifier, failure classifier, panic-message extractor,
//! and containsAny helper against their recognized output markers.

const std = @import("std");

const crash = @import("crash.zig");

test "sanitizer classifier covers common runtime variants" {
    try std.testing.expectEqual(crash.Sanitizer.asan, crash.classifySanitizer("AddressSanitizer: heap-use-after-free"));
    try std.testing.expectEqual(crash.Sanitizer.ubsan, crash.classifySanitizer("UndefinedBehaviorSanitizer runtime error:"));
    try std.testing.expectEqual(crash.Sanitizer.tsan, crash.classifySanitizer("ThreadSanitizer data race"));
    try std.testing.expectEqual(crash.Sanitizer.msan, crash.classifySanitizer("MemorySanitizer use-of-uninitialized-value"));
    try std.testing.expectEqual(crash.Sanitizer.unknown, crash.classifySanitizer("ordinary output"));
}

test "failure classifier and panic message preserve historic labels" {
    try std.testing.expectEqual(crash.FailureKind.use_after_free, crash.classifyFailure("heap-use-after-free"));
    try std.testing.expectEqual(crash.FailureKind.bounds, crash.classifyFailure("index out of bounds"));
    try std.testing.expectEqual(crash.FailureKind.data_race, crash.classifyFailure("data race"));
    try std.testing.expectEqual(crash.FailureKind.panic, crash.classifyFailure("thread 1 panic: reached unreachable code"));
    try std.testing.expectEqual(crash.FailureKind.leak, crash.classifyFailure("definitely lost"));
    try std.testing.expectEqual(crash.FailureKind.segfault, crash.classifyFailure("SIGSEGV"));
    try std.testing.expectEqual(crash.FailureKind.unknown, crash.classifyFailure("ordinary output"));
    try std.testing.expectEqualStrings("reached unreachable code", crash.panicMessage("thread 123 panic: reached unreachable code\n").?);
    try std.testing.expect(crash.panicMessage("ordinary output") == null);
    try std.testing.expect(crash.containsAny("hello sanitizer", &.{ "none", "sanitizer" }));
    try std.testing.expect(!crash.containsAny("hello", &.{ "asan", "ubsan" }));
}

test "failure classifier anchors panic and leak markers" {
    try std.testing.expectEqual(crash.FailureKind.unknown, crash.classifyFailure("don't panic: everything is fine"));
    try std.testing.expectEqual(crash.FailureKind.unknown, crash.classifyFailure("no leak detected"));
    try std.testing.expectEqual(crash.FailureKind.panic, crash.classifyFailure("panic: reached unreachable code"));
    try std.testing.expectEqual(crash.FailureKind.panic, crash.classifyFailure("  panic: overflow"));
    try std.testing.expectEqual(crash.FailureKind.leak, crash.classifyFailure("Direct leak: 1234 bytes"));
    try std.testing.expectEqual(crash.FailureKind.leak, crash.classifyFailure("detected memory leak of 8 bytes"));
    try std.testing.expect(crash.panicMessage("don't panic: nope") == null);
    try std.testing.expectEqualStrings("overflow", crash.panicMessage("panic: overflow\n").?);
    try std.testing.expectEqualStrings("indented overflow", crash.panicMessage("  panic: indented overflow\n").?);
}

// Output captured from programs built and run with Zig 0.17.1 (Debug unless
// noted); only the directories in front of the file names are shortened.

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

const zig_error_return_trace =
    \\error: Whoops
    \\/work/gt/p2.zig:2:19: 0x11e413c in fail (p2.zig)
    \\fn fail() !void { return error.Whoops; }
    \\                  ^
    \\/work/gt/p2.zig:3:18: 0x11e4197 in mid (p2.zig)
    \\fn mid() !void { try fail(); }
    \\                 ^
    \\/work/gt/p2.zig:5:5: 0x11e4217 in main (p2.zig)
    \\    try mid();
    \\    ^
    \\
;

const zig_test_leak =
    \\4/6 t1.test.leaks...OK
    \\[SafeAllocator] (err): leaked [addr: 7f19a62a8010, len: 16 (0x10) align: 1] allocated at:
    \\/work/gt/t1.zig:10:46: 0x1252b86 in test.leaks (t1.zig)
    \\    const p = try std.testing.allocator.alloc(u8, 16);
    \\                                             ^
    \\
    \\2 passed; 1 skipped; 3 failed.
    \\1 errors were logged.
    \\1 tests leaked memory.
    \\
;

const zig_test_failure =
    \\5/6 t1.test.error: fake: name with colon...FAIL (Boom)
    \\/work/gt/t1.zig:14:5: 0x1252b4c in test.error: fake: name with colon (t1.zig)
    \\    return error.Boom;
    \\    ^
    \\
;

test "failure classifier recognizes Zig 0.17 crash output" {
    try std.testing.expectEqual(crash.FailureKind.segfault, crash.classifyFailure(zig_segfault));
    try std.testing.expectEqualStrings("Segmentation fault at address 0x0", crash.panicMessage(zig_segfault).?);

    try std.testing.expectEqual(crash.FailureKind.error_return_trace, crash.classifyFailure(zig_error_return_trace));
    try std.testing.expectEqualStrings("error_return_trace", crash.FailureKind.error_return_trace.name());
    try std.testing.expect(crash.panicMessage(zig_error_return_trace) == null);
    try std.testing.expectEqual(crash.FailureKind.error_return_trace, crash.classifyFailure(zig_test_failure));

    try std.testing.expectEqual(crash.FailureKind.leak, crash.classifyFailure(zig_test_leak));
    try std.testing.expectEqual(crash.FailureKind.leak, crash.classifyFailure("1 tests leaked memory.\n"));

    // A panic line carries the thread id between `thread` and `panic:`.
    try std.testing.expectEqual(crash.FailureKind.panic, crash.classifyFailure("thread 1161 panic: integer overflow\n"));
    try std.testing.expectEqual(crash.FailureKind.bounds, crash.classifyFailure("thread 1161 panic: index out of bounds: index 3, len 3\n"));
    try std.testing.expectEqualStrings("index out of bounds: index 3, len 3", crash.panicMessage("thread 1634 panic: index out of bounds: index 3, len 3\nCannot print stack trace: stack tracing is disabled\n").?);

    // An `error:` line without a trace under it is not an error return trace.
    try std.testing.expectEqual(crash.FailureKind.unknown, crash.classifyFailure("error: the following test command failed with exit code 1:\n/root/.cache/zig/o/093b/test --seed=0x898892e\n"));
    try std.testing.expectEqual(crash.FailureKind.unknown, crash.classifyFailure("src/main.zig:3:5: error: expected type 'u8'\n"));
    try std.testing.expect(crash.containsAnyIgnoreCase("Segmentation Fault", &.{"segmentation fault"}));
    try std.testing.expect(!crash.containsAnyIgnoreCase("segment", &.{"segmentation fault"}));
}

test "volatile run details are normalized out of crash text" {
    const allocator = std.testing.allocator;
    const first = try crash.normalizeVolatileText(allocator,
        \\thread 22435 panic: index out of bounds: index 3, len 3
        \\/work/gt/p1.zig:4:15: 0x11e5096 in inner (p1.zig)
        \\[SafeAllocator] (err): leaked [addr: 7f19a62a8010, len: 16 (0x10) align: 1] allocated at:
        \\==4711==ERROR: AddressSanitizer: heap-use-after-free on address 0x602000000010
        \\
    );
    defer allocator.free(first);
    const second = try crash.normalizeVolatileText(allocator,
        \\thread 22436 panic: index out of bounds: index 3, len 3
        \\/work/gt/p1.zig:4:15: 0x55d0c0de5096 in inner (p1.zig)
        \\[SafeAllocator] (err): leaked [addr: 7ffe01234560, len: 16 (0x10) align: 1] allocated at:
        \\==90210==ERROR: AddressSanitizer: heap-use-after-free on address 0x6020000000f0
        \\
    );
    defer allocator.free(second);
    try std.testing.expectEqualStrings(first, second);
    try std.testing.expectEqualStrings(
        \\thread N panic: index out of bounds: index 3, len 3
        \\/work/gt/p1.zig:4:15: 0xN in inner (p1.zig)
        \\[SafeAllocator] (err): leaked [addr: N, len: 16 (0xN) align: 1] allocated at:
        \\==N==ERROR: AddressSanitizer: heap-use-after-free on address 0xN
        \\
    , first);

    // What tells two crashes apart is kept: message, location and symbol.
    const other = try crash.normalizeVolatileText(allocator, "thread 7 panic: integer overflow\n/work/gt/p1.zig:9:37: 0x11e4dd2 in main (p1.zig)\n");
    defer allocator.free(other);
    try std.testing.expectEqualStrings("thread N panic: integer overflow\n/work/gt/p1.zig:9:37: 0xN in main (p1.zig)\n", other);

    // Words that merely contain the markers are left alone.
    const plain = try crash.normalizeVolatileText(allocator, "thread pool panic\nbox0x12 == 3 ==\n");
    defer allocator.free(plain);
    try std.testing.expectEqualStrings("thread pool panic\nbox0x12 == 3 ==\n", plain);
}
