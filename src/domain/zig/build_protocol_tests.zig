//! Pins the build server protocol decoder against byte fixtures captured from
//! real Zig 0.17.1 `zig build --listen=-` sessions (fixtures/build_protocol_*):
//! a passing `zig init` test build, a compile error with a note and a
//! reference trace, a failing unit test (a run step that fails without an
//! error bundle), and a build.zig that does not parse. Also pins the encoder
//! against the bytes Zig accepted, and that malformed or truncated input is
//! rejected without a crash.
const std = @import("std");

const build_protocol = @import("build_protocol.zig");

const init_test_server = @embedFile("fixtures/build_protocol_init_test.server.fixture");
const init_test_client = @embedFile("fixtures/build_protocol_init_test.client.fixture");
const note_server = @embedFile("fixtures/build_protocol_compile_error_note.server.fixture");
const test_fail_server = @embedFile("fixtures/build_protocol_test_fail.server.fixture");
const parse_error_server = @embedFile("fixtures/build_protocol_buildzig_parse_error.server.fixture");

const Message = struct { header: build_protocol.Header, body: []const u8 };

/// Splits a captured byte stream into messages.
fn messages(allocator: std.mem.Allocator, bytes: []const u8) ![]Message {
    var list: std.ArrayList(Message) = .empty;
    errdefer list.deinit(allocator);
    var offset: usize = 0;
    while (offset < bytes.len) {
        if (bytes.len - offset < build_protocol.header_len) return error.Truncated;
        const header = build_protocol.decodeHeader(bytes[offset..][0..build_protocol.header_len]);
        offset += build_protocol.header_len;
        if (bytes.len - offset < header.len) return error.Truncated;
        try list.append(allocator, .{ .header = header, .body = bytes[offset..][0..header.len] });
        offset += header.len;
    }
    return list.toOwnedSlice(allocator);
}

fn completedStep(allocator: std.mem.Allocator, all: []const Message, step: u32) !build_protocol.StepCompleted {
    for (all) |message| {
        if (message.header.tag != .bsp_step_completed) continue;
        const completed = try build_protocol.decodeStepCompleted(allocator, message.body);
        if (completed.step_index == step) return completed;
        completed.deinit(allocator);
    }
    return error.StepNotFound;
}

test "a passing zig init test session decodes step by step" {
    const allocator = std.testing.allocator;
    const all = try messages(allocator, init_test_server);
    defer allocator.free(all);

    try std.testing.expectEqual(build_protocol.ServerTag.bsp_handshake, all[0].header.tag);
    const handshake = try build_protocol.decodeHandshake(all[0].body);
    try std.testing.expectEqual(build_protocol.build_system_version, handshake.version);
    try std.testing.expect(handshake.file_system_watch_supported);
    try std.testing.expectEqual(build_protocol.ServerTag.bsp_configuration, all[1].header.tag);
    try std.testing.expectEqualStrings(".zig-cache/c/a64d1a17560ef89c6001afb7186bf23b", all[1].body);
    try std.testing.expectEqual(build_protocol.ServerTag.bsp_build_started, all[2].header.tag);
    try std.testing.expectEqual(build_protocol.ServerTag.bsp_build_completed, all[all.len - 1].header.tag);

    // Starts and completions interleave: 9 and 10 compile, 6 and 7 run, 3 is `test`.
    var started: std.ArrayList(u32) = .empty;
    defer started.deinit(allocator);
    var completed: std.ArrayList(u32) = .empty;
    defer completed.deinit(allocator);
    for (all[3 .. all.len - 1]) |message| switch (message.header.tag) {
        .bsp_step_started => try started.append(allocator, try build_protocol.decodeStepIndex(message.body)),
        .bsp_step_completed => {
            const step = try build_protocol.decodeStepCompleted(allocator, message.body);
            defer step.deinit(allocator);
            try std.testing.expectEqual(build_protocol.StepStatus.success, step.status);
            try std.testing.expect(step.errors.isEmpty());
            try completed.append(allocator, step.step_index);
        },
        else => return error.UnexpectedTag,
    };
    try std.testing.expectEqualSlices(u32, &.{ 9, 10, 6, 7, 3 }, started.items);
    try std.testing.expectEqualSlices(u32, &.{ 9, 10, 6, 7, 3 }, completed.items);

    // A compile step reports the test binary it emitted.
    const compile = try completedStep(allocator, all, 9);
    defer compile.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), compile.generated_files.len);
    try std.testing.expectEqual(build_protocol.PathPrefix.local_cache, compile.generated_files[0].prefix);
    try std.testing.expectEqualStrings("o/3af71b24c77b4157582a686b82649e5d/test", compile.generated_files[0].sub_path);
}

test "client messages are the bytes Zig 0.17.1 accepted" {
    const allocator = std.testing.allocator;
    const steps = try build_protocol.encodeBuildSteps(allocator, &.{3}, false);
    defer allocator.free(steps);
    const exit = build_protocol.encodeExit();
    try std.testing.expectEqualSlices(u8, init_test_client[0..steps.len], steps);
    try std.testing.expectEqualSlices(u8, init_test_client[steps.len..], &exit);
}

test "a compile error decodes with its source line, note, and reference trace" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const all = try messages(allocator, note_server);

    // `install` (0) depends on the install step (4), which depends on the compile step (8).
    const compile = try completedStep(allocator, all, 8);
    try std.testing.expectEqual(build_protocol.StepStatus.failure, compile.status);
    const decoded = try build_protocol.diagnostics(allocator, compile.errors);
    try std.testing.expectEqual(@as(usize, 1), decoded.errorCount());
    const err = decoded.items[0];
    try std.testing.expectEqualStrings("error", err.line.severity);
    try std.testing.expectEqualStrings("src/main.zig", err.line.path.?);
    try std.testing.expectEqual(@as(i64, 9), err.line.line.?);
    try std.testing.expectEqual(@as(i64, 16), err.line.column.?);
    try std.testing.expectEqualStrings("no field named 'y' in struct 'main.Point'", err.line.message);
    try std.testing.expectEqualStrings("src/main.zig:9:16: error: no field named 'y' in struct 'main.Point'", err.line.raw);
    try std.testing.expectEqualStrings("    return .{ .y = 1 };", err.source_line.?);
    try std.testing.expectEqual(@as(usize, 1), err.notes.len);
    try std.testing.expectEqualStrings("src/main.zig:6:15: note: struct declared here", err.notes[0].line.raw);
    try std.testing.expectEqualStrings("const Point = struct { x: u32 };", err.notes[0].source_line.?);
    try std.testing.expect(err.reference_trace.len >= 2);
    try std.testing.expectEqualStrings("main", err.reference_trace[0].decl_name);
    try std.testing.expectEqualStrings("src/main.zig", err.reference_trace[0].path.?);
    try std.testing.expectEqual(@as(i64, 13), err.reference_trace[0].line.?);
    try std.testing.expectEqualStrings("callMain [inlined]", err.reference_trace[1].decl_name);
    try std.testing.expect(std.mem.endsWith(u8, err.reference_trace[1].path.?, "/lib/std/start.zig"));

    // Dependent steps fail without a bundle of their own.
    const install = try completedStep(allocator, all, 0);
    try std.testing.expectEqual(build_protocol.StepStatus.failure, install.status);
    try std.testing.expect(install.errors.isEmpty());

    const text = try build_protocol.renderText(allocator, decoded.items);
    try std.testing.expectEqualStrings(
        \\src/main.zig:9:16: error: no field named 'y' in struct 'main.Point'
        \\    return .{ .y = 1 };
        \\src/main.zig:6:15: note: struct declared here
        \\const Point = struct { x: u32 };
        \\
    , text);
}

test "a failing unit test fails its run step without an error bundle" {
    const allocator = std.testing.allocator;
    const all = try messages(allocator, test_fail_server);
    defer allocator.free(all);
    const run = try completedStep(allocator, all, 6);
    defer run.deinit(allocator);
    try std.testing.expectEqual(build_protocol.StepStatus.failure, run.status);
    try std.testing.expect(run.errors.isEmpty());
    const top = try completedStep(allocator, all, 3);
    defer top.deinit(allocator);
    try std.testing.expectEqual(build_protocol.StepStatus.failure, top.status);
}

test "a build.zig that does not parse fails the configuration with its errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const all = try messages(allocator, parse_error_server);
    try std.testing.expectEqual(@as(usize, 2), all.len);
    try std.testing.expectEqual(build_protocol.ServerTag.bsp_configuration_failed, all[1].header.tag);
    const bundle = try build_protocol.decodeConfigurationFailed(allocator, all[1].body);
    const decoded = try build_protocol.diagnostics(allocator, bundle);
    try std.testing.expectEqual(@as(usize, 1), decoded.errorCount());
    try std.testing.expectEqualStrings("build.zig:10:20: error: expected expression, found ';'", decoded.items[0].line.raw);
    try std.testing.expectEqualStrings("    const broken = ;", decoded.items[0].source_line.?);
}

test "tags outside the protocol are unknown and statuses outside it decode as unknown" {
    const header = build_protocol.decodeHeader(&.{ 0x07, 0, 0, 0x80, 4, 0, 0, 0 });
    try std.testing.expectEqualStrings("unknown", header.tag.name());
    try std.testing.expectEqual(@as(u32, 4), header.len);
    var body: [20]u8 = @splat(0);
    body[4] = 9;
    const completed = try build_protocol.decodeStepCompleted(std.testing.allocator, &body);
    defer completed.deinit(std.testing.allocator);
    try std.testing.expectEqual(build_protocol.StepStatus.unknown, completed.status);
}

test "truncated and corrupted bodies are rejected without a crash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_][]const u8{ init_test_server, note_server, test_fail_server, parse_error_server }) |capture| {
        const all = try messages(allocator, capture);
        for (all) |message| {
            // Every prefix of a body either decodes or is rejected.
            for (0..message.body.len) |cut| try decodeAny(allocator, message.header.tag, message.body[0..cut]);
            // So does every single-byte corruption.
            const copy = try allocator.dupe(u8, message.body);
            for (0..copy.len) |i| {
                const saved = copy[i];
                copy[i] ^= 0xff;
                try decodeAny(allocator, message.header.tag, copy);
                copy[i] = saved;
            }
        }
    }
    try std.testing.expectError(error.Malformed, build_protocol.decodeHandshake(&.{ 1, 0, 0 }));
    try std.testing.expectError(error.Malformed, build_protocol.decodeStepIndex(""));
    // A length that does not fit the body.
    try std.testing.expectError(error.Malformed, build_protocol.decodeErrorBundle(allocator, &.{ 0xff, 0xff, 0xff, 0xff, 0, 0, 0, 0 }));
}

/// Decodes `body` as `tag` would be, accepting either a value or error.Malformed.
fn decodeAny(allocator: std.mem.Allocator, tag: build_protocol.ServerTag, body: []const u8) !void {
    switch (tag) {
        .bsp_step_completed => {
            const completed = build_protocol.decodeStepCompleted(allocator, body) catch |err| return expectMalformed(err);
            _ = build_protocol.diagnostics(allocator, completed.errors) catch |err| return expectMalformed(err);
        },
        .bsp_configuration_failed => {
            const bundle = build_protocol.decodeConfigurationFailed(allocator, body) catch |err| return expectMalformed(err);
            _ = build_protocol.diagnostics(allocator, bundle) catch |err| return expectMalformed(err);
        },
        .bsp_handshake => _ = build_protocol.decodeHandshake(body) catch |err| return expectMalformed(err),
        .bsp_step_started => _ = build_protocol.decodeStepIndex(body) catch |err| return expectMalformed(err),
        else => {},
    }
}

fn expectMalformed(err: anyerror) !void {
    if (err != error.Malformed) return err;
}

test "step completion decoding frees partial results on allocation failure" {
    const all = try messages(std.testing.allocator, note_server);
    defer std.testing.allocator.free(all);
    for (all) |message| {
        if (message.header.tag != .bsp_step_completed) continue;
        try std.testing.checkAllAllocationFailures(std.testing.allocator, decodeAndFree, .{message.body});
    }
}

fn decodeAndFree(allocator: std.mem.Allocator, body: []const u8) !void {
    const completed = try build_protocol.decodeStepCompleted(allocator, body);
    completed.deinit(allocator);
}

test "notes that point back at their own message are decoded a bounded number of times" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    // One error message (at word 3) whose 200 notes all point back at it:
    // without a budget, decoding it would visit 200^max_note_depth messages.
    const notes_len = 200;
    var extra: [3 + 4 + notes_len]u32 = undefined;
    extra[0] = 1; // one top-level message
    extra[1] = 7; // listed at word 7
    extra[2] = 0; // no @compileLog output
    extra[3] = 1; // msg: string 1
    extra[4] = 1; // count
    extra[5] = 0; // no source location
    extra[6] = notes_len;
    extra[7] = 3; // the list entry: the message at word 3
    for (extra[8..]) |*word| word.* = 3;
    // The note indices start at word 7, so the list entry doubles as note 0.
    const bundle: build_protocol.ErrorBundle = .{ .extra = &extra, .string_bytes = "\x00loop\x00" };
    try std.testing.expectError(error.Malformed, build_protocol.diagnostics(allocator, bundle));
}

test "a source location at the largest line and column decodes without overflow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // The bundle stores zero-based u32 line and column words; adding one to
    // 0xFFFFFFFF in u32 is an integer overflow.
    const max = std.math.maxInt(u32);
    const extra = [_]u32{
        1, // one top-level message
        7, // listed at word 7
        0, // no @compileLog output
        1, // msg: string 1 ("boom")
        1, // count
        8, // source location at word 8
        0, // no notes
        3, // the list entry: the message at word 3
        6, // src_path: string 6 ("a.zig")
        max, // line
        max, // column
        0, 0, 0, // span
        0, // no source line
        0, // empty reference trace
    };
    const bundle: build_protocol.ErrorBundle = .{ .extra = &extra, .string_bytes = "\x00boom\x00a.zig\x00" };
    const decoded = try build_protocol.diagnostics(arena.allocator(), bundle);
    try std.testing.expectEqual(@as(usize, 1), decoded.items.len);
    const line = decoded.items[0].line;
    try std.testing.expectEqual(@as(i64, 4294967296), line.line.?);
    try std.testing.expectEqual(@as(i64, 4294967296), line.column.?);
    try std.testing.expectEqualStrings("a.zig:4294967296:4294967296: error: boom", line.raw);
}
