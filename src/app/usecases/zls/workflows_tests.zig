//! Pins the document-lifecycle workflows to the gateway contract: sync reports
//! the version ZLS now holds, status reports what the session tracks and
//! invents nothing for a file that is not open, and close reports what was
//! closed. None of them asks ZLS for anything beyond the one gateway call.
const std = @import("std");

const app_context = @import("../../context.zig");
const fake_zls_mod = @import("../../../testing/fakes/zls_gateway.zig");
const workflows = @import("workflows.zig");

/// Builds a ZlsContext backed by the caller-owned fake gateway.
fn testContext(fake: *fake_zls_mod.FakeZlsGateway) app_context.ZlsContext {
    return .{
        .workspace = .{ .root = "/repo" },
        .tool_paths = .{ .zls = "/bin/zls" },
        .timeouts = .{ .zls_ms = 1000 },
        .zls_state = .{ .status = "connected" },
        .zls_gateway = fake.port(),
    };
}

test "document status reports the tracked state of an open document" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var fake = fake_zls_mod.FakeZlsGateway.init(std.testing.allocator);
    defer fake.deinit();
    fake.document_status = .{
        .uri = "file:///repo/src/main.zig",
        .open = true,
        .version = 7,
        .dirty = true,
        .content_hash = 0xabc,
        .retained_bytes = 19,
        .open_documents = 3,
        .max_open_documents = 256,
        .session_running = true,
    };

    const value = try workflows.documentStatusValue(arena_state.allocator(), testContext(&fake), "src/main.zig");
    const obj = value.object;
    try std.testing.expectEqualStrings("src/main.zig", obj.get("file").?.string);
    try std.testing.expectEqualStrings("file:///repo/src/main.zig", obj.get("uri").?.string);
    try std.testing.expect(obj.get("open").?.bool);
    try std.testing.expectEqual(@as(i64, 7), obj.get("version").?.integer);
    try std.testing.expect(obj.get("dirty").?.bool);
    try std.testing.expectEqualStrings("0000000000000abc", obj.get("content_hash").?.string);
    try std.testing.expectEqual(@as(i64, 19), obj.get("retained_bytes").?.integer);
    try std.testing.expectEqual(@as(i64, 3), obj.get("open_documents").?.integer);
    try std.testing.expectEqual(@as(i64, 256), obj.get("max_open_documents").?.integer);
    try std.testing.expect(obj.get("zls_running").?.bool);

    try std.testing.expectEqual(@as(usize, 1), fake.document_status_records.items.len);
    try std.testing.expectEqualStrings("src/main.zig", fake.document_status_records.items[0]);
    // Reading the status never syncs the document or queries ZLS.
    try std.testing.expectEqual(@as(usize, 0), fake.syncCalls().len);
    try std.testing.expectEqual(@as(usize, 0), fake.requestCalls().len);
    try std.testing.expectEqual(@as(usize, 0), fake.capabilityCalls().len);
}

test "document status of a file that is not open reports no version or hash" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var fake = fake_zls_mod.FakeZlsGateway.init(std.testing.allocator);
    defer fake.deinit();
    fake.document_status = .{ .uri = "file:///repo/src/other.zig", .open_documents = 1, .max_open_documents = 256 };

    const value = try workflows.documentStatusValue(arena_state.allocator(), testContext(&fake), "src/other.zig");
    const obj = value.object;
    try std.testing.expect(!obj.get("open").?.bool);
    try std.testing.expect(obj.get("version").? == .null);
    try std.testing.expect(!obj.get("dirty").?.bool);
    try std.testing.expect(obj.get("content_hash").? == .null);
    try std.testing.expectEqual(@as(i64, 0), obj.get("retained_bytes").?.integer);
    try std.testing.expectEqual(@as(i64, 1), obj.get("open_documents").?.integer);
    try std.testing.expect(!obj.get("zls_running").?.bool);
}

test "document close reports whether the document was open and whether ZLS was told" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var fake = fake_zls_mod.FakeZlsGateway.init(std.testing.allocator);
    defer fake.deinit();
    fake.close_result = .{ .uri = "file:///repo/src/main.zig", .was_open = true, .notified = false };

    const value = try workflows.documentCloseValue(arena_state.allocator(), testContext(&fake), "zig_document_close", "src/main.zig");
    const obj = value.object;
    try std.testing.expectEqualStrings("src/main.zig", obj.get("file").?.string);
    try std.testing.expectEqualStrings("file:///repo/src/main.zig", obj.get("uri").?.string);
    try std.testing.expect(!obj.get("open").?.bool);
    try std.testing.expect(obj.get("was_open").?.bool);
    try std.testing.expect(!obj.get("zls_notified").?.bool);
    try std.testing.expectEqual(@as(usize, 1), fake.close_records.items.len);
    try std.testing.expectEqualStrings("src/main.zig", fake.close_records.items[0]);
}

test "document sync reports the version ZLS now holds" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var fake = fake_zls_mod.FakeZlsGateway.init(std.testing.allocator);
    defer fake.deinit();
    try fake.expectSync(.{ .file = "src/main.zig", .content = "const a = 1;\n", .provenance = "zig_document_change" }, .{
        .uri = "file:///repo/src/main.zig",
        .basis = "sync_text",
        .version = 4,
    });

    const value = try workflows.documentSyncValue(arena_state.allocator(), testContext(&fake), "zig_document_change", "src/main.zig", "const a = 1;\n");
    const obj = value.object;
    try std.testing.expectEqualStrings("file:///repo/src/main.zig", obj.get("uri").?.string);
    try std.testing.expectEqual(@as(i64, 4), obj.get("version").?.integer);
    try std.testing.expect(obj.get("open").?.bool);
    try std.testing.expect(obj.get("dirty").?.bool);
    try fake.verify();
}

test "document status and close propagate a gateway that cannot answer" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var fake = fake_zls_mod.FakeZlsGateway.init(std.testing.allocator);
    defer fake.deinit();

    try std.testing.expectError(error.Unavailable, workflows.documentStatusValue(arena_state.allocator(), testContext(&fake), "src/main.zig"));
    try std.testing.expectError(error.Unavailable, workflows.documentCloseValue(arena_state.allocator(), testContext(&fake), "zig_document_close", "src/main.zig"));
}
