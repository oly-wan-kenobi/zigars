//! Pins the JSONL append log: an append never drops a record (rotation into
//! an archive instead of an overwrite), a file that cannot be read is never
//! rewritten, and malformed lines are skipped and counted. Also home of the
//! in-memory workspace store the validation tests share.
const std = @import("std");

const ports = @import("../../ports.zig");
const jsonl_log = @import("jsonl_log.zig");
const Limits = jsonl_log.Limits;
const Rotation = jsonl_log.Rotation;
const readExisting = jsonl_log.readExisting;
const append = jsonl_log.append;
const archivePath = jsonl_log.archivePath;
const scanLines = jsonl_log.scanLines;

/// An in-memory workspace store for tests that need real append behaviour:
/// files keep what was written, a read honours `max_bytes` the way the
/// filesystem adapter does (`StreamTooLong` above the bound, an empty probe
/// for 0), and single paths can be made unreadable or unwritable.
pub const MemoryStore = struct {
    files: [8]File = undefined,
    count: usize = 0,
    /// Writes to this path fail with `PermissionDenied`.
    fail_write_to: ?[]const u8 = null,
    /// Reads of this path fail with `AccessDenied`.
    unreadable: ?[]const u8 = null,
    read_count: usize = 0,
    write_count: usize = 0,

    pub const File = struct { path: []const u8, bytes: []const u8 };

    pub fn deinit(self: *MemoryStore) void {
        for (self.files[0..self.count]) |file| {
            std.testing.allocator.free(file.path);
            std.testing.allocator.free(file.bytes);
        }
    }

    pub fn port(self: *MemoryStore) ports.WorkspaceStore {
        return .{ .ptr = self, .vtable = &.{ .read = read, .write = write } };
    }

    pub fn find(self: *MemoryStore, path: []const u8) ?*File {
        for (self.files[0..self.count]) |*file| {
            if (std.mem.eql(u8, file.path, path)) return file;
        }
        return null;
    }

    pub fn put(self: *MemoryStore, path: []const u8, bytes: []const u8) !void {
        const owned = try std.testing.allocator.dupe(u8, bytes);
        if (self.find(path)) |file| {
            std.testing.allocator.free(file.bytes);
            file.bytes = owned;
            return;
        }
        errdefer std.testing.allocator.free(owned);
        self.files[self.count] = .{ .path = try std.testing.allocator.dupe(u8, path), .bytes = owned };
        self.count += 1;
    }

    fn read(ptr: *anyopaque, _: std.mem.Allocator, request: ports.WorkspaceReadRequest) ports.PortError!ports.WorkspaceReadResult {
        const self: *MemoryStore = @ptrCast(@alignCast(ptr));
        self.read_count += 1;
        if (self.unreadable) |path| if (std.mem.eql(u8, path, request.path)) return error.AccessDenied;
        const file = self.find(request.path) orelse return error.FileNotFound;
        if (request.max_bytes) |max| {
            if (max == 0) return .{ .bytes = "" };
            if (file.bytes.len > max) return error.StreamTooLong;
        }
        return .{ .bytes = file.bytes };
    }

    fn write(ptr: *anyopaque, request: ports.WorkspaceWriteRequest) ports.PortError!ports.WorkspaceWriteResult {
        const self: *MemoryStore = @ptrCast(@alignCast(ptr));
        self.write_count += 1;
        if (self.fail_write_to) |path| if (std.mem.eql(u8, path, request.path)) return error.PermissionDenied;
        self.put(request.path, request.bytes) catch return error.OutOfMemory;
        return .{ .bytes_written = request.bytes.len };
    }
};

const test_limits: Limits = .{ .max_bytes = 40, .retain_bytes = 24 };

fn appendForTest(store: *MemoryStore, record: []const u8, stamp_ms: i64) ports.PortError!?Rotation {
    var existing = try readExisting(std.testing.allocator, store.port(), "log.jsonl", test_limits.max_bytes, "test read");
    defer existing.deinit(std.testing.allocator);
    if (existing == .unreadable) return existing.unreadable;
    return append(std.testing.allocator, store.port(), .{
        .path = "log.jsonl",
        .existing = existing.bytes(),
        .record = record,
        .limits = test_limits,
        .stamp_ms = stamp_ms,
        .provenance = "test append",
    });
}

test "append keeps every record when the file outgrows its bound" {
    var store = MemoryStore{};
    defer store.deinit();

    // Four 10-byte lines fill the 40-byte bound exactly; none rotates.
    for ([_][]const u8{ "{\"n\":001}", "{\"n\":002}", "{\"n\":003}", "{\"n\":004}" }) |record| {
        try std.testing.expect(try appendForTest(&store, record, 1) == null);
    }
    try std.testing.expectEqual(@as(usize, 40), store.find("log.jsonl").?.bytes.len);

    // The fifth does not fit: the oldest lines move out, the newest stay.
    var rotation = (try appendForTest(&store, "{\"n\":005}", 77)).?;
    defer rotation.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("log.77.jsonl", rotation.archive_path);
    try std.testing.expectEqualStrings("{\"n\":001}\n{\"n\":002}\n{\"n\":003}\n", store.find("log.77.jsonl").?.bytes);
    try std.testing.expectEqualStrings("{\"n\":004}\n{\"n\":005}\n", store.find("log.jsonl").?.bytes);
    try std.testing.expectEqual(@as(usize, 30), rotation.archived_bytes);
    try std.testing.expectEqual(@as(usize, 10), rotation.retained_bytes);
}

test "append never rewrites a file it could not read" {
    var store = MemoryStore{};
    defer store.deinit();
    // Larger than the read bound, as a file written by an older version can be.
    const line = "{\"n\":001}\n";
    const oversized = line ++ line ++ line ++ line ++ line;
    try store.put("log.jsonl", oversized);
    try std.testing.expectError(error.StreamTooLong, appendForTest(&store, "{\"n\":006}", 1));
    try std.testing.expectEqualStrings(oversized, store.find("log.jsonl").?.bytes);

    store.unreadable = "log.jsonl";
    try std.testing.expectError(error.AccessDenied, appendForTest(&store, "{\"n\":006}", 1));
    try std.testing.expectEqualStrings(oversized, store.find("log.jsonl").?.bytes);
    try std.testing.expectEqual(@as(usize, 1), store.count);
}

test "append leaves the live file alone when the archive cannot be written" {
    var store = MemoryStore{};
    defer store.deinit();
    const full = "{\"n\":001}\n{\"n\":002}\n{\"n\":003}\n{\"n\":004}\n";
    try store.put("log.jsonl", full);

    store.fail_write_to = "log.9.jsonl";
    try std.testing.expectError(error.PermissionDenied, appendForTest(&store, "{\"n\":005}", 9));
    try std.testing.expectEqualStrings(full, store.find("log.jsonl").?.bytes);

    // An archive name that is taken is never overwritten.
    store.fail_write_to = null;
    try store.put("log.9.jsonl", "earlier archive\n");
    var rotation = (try appendForTest(&store, "{\"n\":005}", 9)).?;
    defer rotation.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("log.9-1.jsonl", rotation.archive_path);
    try std.testing.expectEqualStrings("earlier archive\n", store.find("log.9.jsonl").?.bytes);
}

test "append terminates an unterminated last line and refuses an oversized record" {
    var store = MemoryStore{};
    defer store.deinit();
    try store.put("log.jsonl", "{\"n\":001}");
    try std.testing.expect(try appendForTest(&store, "{\"n\":002}", 1) == null);
    try std.testing.expectEqualStrings("{\"n\":001}\n{\"n\":002}\n", store.find("log.jsonl").?.bytes);

    const too_large: [40]u8 = @splat('x');
    try std.testing.expectError(error.OutputLimitExceeded, appendForTest(&store, &too_large, 1));
    try std.testing.expectEqualStrings("{\"n\":001}\n{\"n\":002}\n", store.find("log.jsonl").?.bytes);

    // One unbroken line has no boundary to cut at, so all of it is archived.
    const unbroken: [36]u8 = @splat('y');
    try store.put("log.jsonl", &unbroken);
    var rotation = (try appendForTest(&store, "{\"n\":003}", 5)).?;
    defer rotation.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(unbroken ++ "\n", store.find("log.5.jsonl").?.bytes);
    try std.testing.expectEqualStrings("{\"n\":003}\n", store.find("log.jsonl").?.bytes);
}

test "archivePath puts the stamp before the extension" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { path: []const u8, attempt: usize, expected: []const u8 }{
        .{ .path = ".zigars-cache/validation/history.jsonl", .attempt = 0, .expected = ".zigars-cache/validation/history.12.jsonl" },
        .{ .path = "notes.v1/memory", .attempt = 0, .expected = "notes.v1/memory.12" },
        .{ .path = ".hidden", .attempt = 2, .expected = ".hidden.12-2" },
    };
    for (cases) |case| {
        const actual = try archivePath(allocator, case.path, 12, case.attempt);
        defer allocator.free(actual);
        try std.testing.expectEqualStrings(case.expected, actual);
    }
}

test "scanLines skips and counts lines that are not JSON objects" {
    const text =
        \\{"n":1}
        \\not json at all
        \\
        \\{"n":2}
        \\42
        \\{"n":3,"torn":
    ;
    var lines = try scanLines(std.testing.allocator, text);
    defer lines.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), lines.records.len);
    try std.testing.expectEqual(@as(usize, 3), lines.malformed);
    try std.testing.expectEqualStrings("{\"n\":2}", lines.newest(1)[0]);
    try std.testing.expectEqual(@as(usize, 2), lines.newest(10).len);
}

test "append tries the next archive name when a candidate answers the probe with an error" {
    var store = MemoryStore{};
    defer store.deinit();
    const full = "{\"n\":001}\n{\"n\":002}\n{\"n\":003}\n{\"n\":004}\n";
    try store.put("log.jsonl", full);

    // Something sits at the first name but cannot be read (a directory, a
    // file without permission): it is occupied, not a reason to fail.
    store.unreadable = "log.9.jsonl";
    var rotation = (try appendForTest(&store, "{\"n\":005}", 9)).?;
    defer rotation.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("log.9-1.jsonl", rotation.archive_path);
    try std.testing.expect(store.find("log.9.jsonl") == null);
    try std.testing.expectEqualStrings("{\"n\":001}\n{\"n\":002}\n{\"n\":003}\n", store.find("log.9-1.jsonl").?.bytes);
    try std.testing.expectEqualStrings("{\"n\":004}\n{\"n\":005}\n", store.find("log.jsonl").?.bytes);
}

/// Builds `{"a":` repeated `depth` times, an innermost `0`, and the closing
/// braces: one object nested `depth` levels deep.
fn nestedObjectLine(allocator: std.mem.Allocator, depth: usize) ![]u8 {
    const open = "{\"a\":";
    const line = try allocator.alloc(u8, depth * open.len + 1 + depth);
    for (0..depth) |level| @memcpy(line[level * open.len ..][0..open.len], open);
    line[depth * open.len] = '0';
    @memset(line[depth * open.len + 1 ..], '}');
    return line;
}

test "scanLines counts a line nested deeper than the record bound as malformed" {
    const allocator = std.testing.allocator;
    const deep = try nestedObjectLine(allocator, 100_000);
    defer allocator.free(deep);
    const at_bound = try nestedObjectLine(allocator, jsonl_log.max_record_depth);
    defer allocator.free(at_bound);
    const past_bound = try nestedObjectLine(allocator, jsonl_log.max_record_depth + 1);
    defer allocator.free(past_bound);

    const text = try std.mem.join(allocator, "\n", &.{ "{\"n\":1}", deep, at_bound, past_bound, "{\"n\":2}" });
    defer allocator.free(text);
    var lines = try scanLines(allocator, text);
    defer lines.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), lines.records.len);
    try std.testing.expectEqual(@as(usize, 2), lines.malformed);
    try std.testing.expectEqualStrings(at_bound, lines.records[1]);
}
