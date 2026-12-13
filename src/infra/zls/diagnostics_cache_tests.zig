//! Tests for DiagnosticsCache retention and eviction policy.
//! Pins: byte-budget eviction order, oversized-drop without eviction,
//! snapshot sequence ordering, allocation-failure cleanup, and the
//! sequence/version filter of `getAfter`.
const std = @import("std");
const diagnostics_cache = @import("diagnostics_cache.zig");

const DiagnosticsCache = diagnostics_cache.DiagnosticsCache;

/// Builds a bounded in-memory I/O fixture for tests.
fn testIo() std.Io {
    var threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    return threaded.io();
}

/// Parses object from caller-owned input and reports malformed data without taking ownership.
fn parseObject(allocator: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
}

/// Builds an allocator-owned diagnostics snapshot for tests.
fn snapshotDiagnosticsWithAllocator(allocator: std.mem.Allocator) !void {
    const first =
        \\{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"file:///tmp/a.zig","diagnostics":[]}}
    ;
    const second =
        \\{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"file:///tmp/b.zig","diagnostics":[]}}
    ;
    var cache = DiagnosticsCache.init(allocator, testIo(), DiagnosticsCache.default_max_bytes);
    defer cache.deinit();

    const parsed_first = try parseObject(std.testing.allocator, first);
    defer parsed_first.deinit();
    try cache.storeNotification(parsed_first.value.object, first);

    const parsed_second = try parseObject(std.testing.allocator, second);
    defer parsed_second.deinit();
    try cache.storeNotification(parsed_second.value.object, second);

    const snapshot = try cache.snapshot(allocator);
    defer {
        for (snapshot) |item| allocator.free(item);
        allocator.free(snapshot);
    }
}

test "DiagnosticsCache bounds retained diagnostics" {
    const alloc = std.testing.allocator;
    const first =
        \\{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"file:///tmp/a.zig","diagnostics":[]}}
    ;
    const second =
        \\{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"file:///tmp/b.zig","diagnostics":[]}}
    ;
    var cache = DiagnosticsCache.init(alloc, testIo(), first.len + 8);
    defer cache.deinit();

    const parsed_first = try parseObject(alloc, first);
    defer parsed_first.deinit();
    try cache.storeNotification(parsed_first.value.object, first);
    try std.testing.expectEqual(@as(usize, 1), cache.status().files);
    try std.testing.expectEqual(first.len, cache.status().retained_bytes);

    const parsed_second = try parseObject(alloc, second);
    defer parsed_second.deinit();
    try cache.storeNotification(parsed_second.value.object, second);
    const evicted_status = cache.status();
    try std.testing.expectEqual(@as(usize, 1), evicted_status.files);
    try std.testing.expectEqual(second.len, evicted_status.retained_bytes);
    try std.testing.expectEqual(@as(usize, 1), evicted_status.evicted_files);
    try std.testing.expectEqual(first.len, evicted_status.evicted_bytes);
    try std.testing.expect((try cache.get(alloc, "file:///tmp/a.zig")) == null);
    const stored_second = (try cache.get(alloc, "file:///tmp/b.zig")) orelse return error.TestUnexpectedResult;
    defer alloc.free(stored_second);
    try std.testing.expectEqualStrings(second, stored_second);

    cache.setMaxBytes(second.len - 1);
    try cache.storeNotification(parsed_second.value.object, second);
    const oversized_status = cache.status();
    try std.testing.expectEqual(@as(usize, 0), oversized_status.files);
    try std.testing.expectEqual(@as(usize, 0), oversized_status.retained_bytes);
    try std.testing.expectEqual(@as(usize, 1), oversized_status.dropped_oversized);
}

test "oversized diagnostics do not clear unrelated cached diagnostics" {
    const alloc = std.testing.allocator;
    const first =
        \\{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"file:///tmp/a.zig","diagnostics":[]}}
    ;
    const oversized =
        \\{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"file:///tmp/b.zig","diagnostics":[{"message":"this notification is intentionally too large for the cache budget"}]}}
    ;
    var cache = DiagnosticsCache.init(alloc, testIo(), first.len + 4);
    defer cache.deinit();

    const parsed_first = try parseObject(alloc, first);
    defer parsed_first.deinit();
    try cache.storeNotification(parsed_first.value.object, first);

    const parsed_oversized = try parseObject(alloc, oversized);
    defer parsed_oversized.deinit();
    try cache.storeNotification(parsed_oversized.value.object, oversized);

    const status = cache.status();
    try std.testing.expectEqual(@as(usize, 1), status.files);
    try std.testing.expectEqual(first.len, status.retained_bytes);
    try std.testing.expectEqual(@as(usize, 1), status.dropped_oversized);
    const stored_first = (try cache.get(alloc, "file:///tmp/a.zig")) orelse return error.TestUnexpectedResult;
    defer alloc.free(stored_first);
    try std.testing.expectEqualStrings(first, stored_first);
    try std.testing.expect((try cache.get(alloc, "file:///tmp/b.zig")) == null);
}

test "diagnostics snapshot is ordered by update sequence" {
    const alloc = std.testing.allocator;
    const first =
        \\{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"file:///tmp/b.zig","diagnostics":[]}}
    ;
    const second =
        \\{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"file:///tmp/a.zig","diagnostics":[]}}
    ;
    var cache = DiagnosticsCache.init(alloc, testIo(), DiagnosticsCache.default_max_bytes);
    defer cache.deinit();

    const parsed_first = try parseObject(alloc, first);
    defer parsed_first.deinit();
    try cache.storeNotification(parsed_first.value.object, first);

    const parsed_second = try parseObject(alloc, second);
    defer parsed_second.deinit();
    try cache.storeNotification(parsed_second.value.object, second);

    const snapshot = try cache.snapshot(alloc);
    defer {
        for (snapshot) |item| alloc.free(item);
        alloc.free(snapshot);
    }
    try std.testing.expectEqual(@as(usize, 2), snapshot.len);
    try std.testing.expectEqualStrings(first, snapshot[0]);
    try std.testing.expectEqualStrings(second, snapshot[1]);
}

test "diagnostics snapshot cleans cloned values on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, snapshotDiagnosticsWithAllocator, .{});
}

test "getAfter returns a payload only when it was stored after the given sequence" {
    const allocator = std.testing.allocator;
    const old =
        \\{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"file:///tmp/a.zig","diagnostics":[{"message":"old"}]}}
    ;
    const new =
        \\{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"file:///tmp/a.zig","diagnostics":[]}}
    ;
    var cache = DiagnosticsCache.init(allocator, testIo(), DiagnosticsCache.default_max_bytes);
    defer cache.deinit();
    try std.testing.expectEqual(@as(u64, 0), cache.latestSequence());
    try std.testing.expect((try cache.getAfter(allocator, "file:///tmp/a.zig", null, null)) == null);

    const parsed_old = try parseObject(allocator, old);
    defer parsed_old.deinit();
    try cache.storeNotification(parsed_old.value.object, old);
    const before_new = cache.latestSequence();
    // Nothing newer than the current sequence yet; any age still finds it.
    try std.testing.expect((try cache.getAfter(allocator, "file:///tmp/a.zig", before_new, null)) == null);
    const any_age = (try cache.getAfter(allocator, "file:///tmp/a.zig", null, null)).?;
    defer allocator.free(any_age);
    try std.testing.expectEqualStrings(old, any_age);

    const parsed_new = try parseObject(allocator, new);
    defer parsed_new.deinit();
    try cache.storeNotification(parsed_new.value.object, new);
    const fresh = (try cache.getAfter(allocator, "file:///tmp/a.zig", before_new, null)).?;
    defer allocator.free(fresh);
    try std.testing.expectEqualStrings(new, fresh);
    try std.testing.expect(cache.latestSequence() > before_new);
    try std.testing.expect((try cache.getAfter(allocator, "file:///tmp/b.zig", null, null)) == null);
}

test "getAfter skips a notification for an older document version" {
    const allocator = std.testing.allocator;
    const v2 =
        \\{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"file:///tmp/a.zig","version":2,"diagnostics":[{"message":"for v2"}]}}
    ;
    const v3 =
        \\{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"file:///tmp/a.zig","version":3,"diagnostics":[]}}
    ;
    const unversioned =
        \\{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"file:///tmp/a.zig","diagnostics":[]}}
    ;
    var cache = DiagnosticsCache.init(allocator, testIo(), DiagnosticsCache.default_max_bytes);
    defer cache.deinit();

    // A late notification computed for version 2 arrives after version 3 was
    // synced: it is not the diagnostics of version 3, however new it is.
    const before = cache.latestSequence();
    const parsed_v2 = try parseObject(allocator, v2);
    defer parsed_v2.deinit();
    try cache.storeNotification(parsed_v2.value.object, v2);
    try std.testing.expect((try cache.getAfter(allocator, "file:///tmp/a.zig", before, 3)) == null);
    try std.testing.expect((try cache.getAfter(allocator, "file:///tmp/a.zig", null, 3)) == null);
    const same_version = (try cache.getAfter(allocator, "file:///tmp/a.zig", before, 2)).?;
    allocator.free(same_version);

    const parsed_v3 = try parseObject(allocator, v3);
    defer parsed_v3.deinit();
    try cache.storeNotification(parsed_v3.value.object, v3);
    const current = (try cache.getAfter(allocator, "file:///tmp/a.zig", before, 3)).?;
    defer allocator.free(current);
    try std.testing.expectEqualStrings(v3, current);

    // A server that names no version is taken at its word.
    const parsed_unversioned = try parseObject(allocator, unversioned);
    defer parsed_unversioned.deinit();
    try cache.storeNotification(parsed_unversioned.value.object, unversioned);
    const any_version = (try cache.getAfter(allocator, "file:///tmp/a.zig", null, 9)).?;
    defer allocator.free(any_version);
    try std.testing.expectEqualStrings(unversioned, any_version);
}
