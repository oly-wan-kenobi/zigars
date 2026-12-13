//! Tests for the `zig build --print-configuration` parser. The 0.17 fixture is
//! real Zig 0.17.1 output for a project with custom steps, `-D` options, an
//! installed library, a test step, and an artifact from a path dependency.
const std = @import("std");

const build_configuration = @import("build_configuration.zig");

const fixture_017 = @embedFile("fixtures/build_configuration_017.fixture");

test "parses the Zig 0.17 configuration step graph" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const config = try build_configuration.parse(arena.allocator(), fixture_017);

    try std.testing.expectEqual(@as(usize, 18), config.steps.len);
    try std.testing.expectEqual(@as(usize, 18), config.step_count);
    try std.testing.expect(!config.steps_truncated);
    try std.testing.expectEqual(@as(?u32, 0), config.default_step);
    try std.testing.expectEqualStrings("install", config.defaultStepName().?);

    try std.testing.expectEqual(@as(usize, 7), config.top_level_steps.len);
    const expected_top = [_][]const u8{ "install", "uninstall", "run", "test", "docs", "fmt", "check" };
    for (expected_top, config.top_level_steps, 0..) |name, top, i| {
        try std.testing.expectEqualStrings(name, top.name);
        try std.testing.expectEqual(@as(u32, @intCast(i)), top.step);
    }

    const install = config.steps[0];
    try std.testing.expect(install.isTopLevel());
    try std.testing.expectEqualStrings("Copy build artifacts to prefix path", install.description.?);
    try std.testing.expectEqualSlices(u32, &.{ 7, 8, 9 }, install.deps);
    try std.testing.expectEqualStrings("Format sources", config.steps[5].description.?);
    try std.testing.expectEqual(@as(usize, 0), config.steps[1].deps.len);

    const exe = config.steps[14];
    try std.testing.expectEqualStrings("compile", exe.tag);
    try std.testing.expectEqualStrings("exe", exe.compile.?.kind);
    try std.testing.expectEqualStrings("rich", exe.compile.?.root_name);
    try std.testing.expectEqual(@as(?u32, 104), exe.compile.?.root_module);
    try std.testing.expectEqualStrings("test", config.steps[17].compile.?.kind);
    try std.testing.expectEqualStrings("lib", config.steps[15].compile.?.kind);

    try std.testing.expectEqualStrings("run", config.steps[10].tag);
    try std.testing.expectEqual(@as(?u32, 14), config.steps[10].producer);
    try std.testing.expectEqual(@as(?u32, 17), config.steps[11].producer);
    try std.testing.expectEqualStrings("install_artifact", config.steps[7].tag);
    try std.testing.expectEqualStrings("install_dir", config.steps[12].tag);
    try std.testing.expectEqualStrings("fmt", config.steps[13].tag);
}

test "parses step owners from the root project and dependencies" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const config = try build_configuration.parse(arena.allocator(), fixture_017);

    try std.testing.expectEqualStrings("root", config.steps[14].owner.kindName());
    const helper = config.steps[16];
    try std.testing.expectEqualStrings("compile lib helperlib debug native", helper.name);
    try std.testing.expectEqualStrings("dependency", helper.owner.kindName());
    try std.testing.expectEqual(@as(u32, 121), helper.owner.dependency);
    // The root project installs the dependency's artifact.
    try std.testing.expectEqual(@as(?u32, 9), config.installStepFor(16));
    try std.testing.expectEqual(@as(?u32, 7), config.installStepFor(14));
    try std.testing.expectEqual(@as(?u32, null), config.installStepFor(17));
}

test "parses project and standard -D options" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const config = try build_configuration.parse(arena.allocator(), fixture_017);

    try std.testing.expectEqual(@as(usize, 9), config.options.len);
    const expected = [_]struct { []const u8, []const u8, bool }{
        .{ "target", "string", true },
        .{ "cpu", "string", true },
        .{ "ofmt", "string", true },
        .{ "dynamic-linker", "string", true },
        .{ "optimize", "enum", true },
        .{ "tracing", "bool", false },
        .{ "level", "int", false },
        .{ "mode", "enum", false },
        .{ "name", "string", false },
    };
    for (expected, config.options) |want, option| {
        try std.testing.expectEqualStrings(want[0], option.name);
        try std.testing.expectEqualStrings(want[1], option.type_name);
        try std.testing.expectEqual(want[2], option.isStandard());
    }
    try std.testing.expectEqualStrings("Enable tracing support", config.options[5].description);
    try std.testing.expectEqual(@as(usize, 0), config.search_prefixes.len);
    try std.testing.expectEqual(@as(usize, 0), config.unlazy_deps.len);
}

test "reachability follows dependency edges from a top-level step" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const config = try build_configuration.parse(allocator, fixture_017);

    const seen = try allocator.alloc(bool, config.steps.len);
    @memset(seen, false);
    try config.markReachable(std.testing.allocator, 3, seen);
    // test -> run test -> compile test.
    try std.testing.expect(seen[3] and seen[11] and seen[17]);
    try std.testing.expect(!seen[14]);

    @memset(seen, false);
    try config.markReachable(std.testing.allocator, 0, seen);
    try std.testing.expect(seen[14] and seen[15] and seen[16]);
    try std.testing.expect(!seen[17]);

    // Out-of-range starts mark nothing.
    @memset(seen, false);
    try config.markReachable(std.testing.allocator, 999, seen);
    for (seen) |flag| try std.testing.expect(!flag);
}

test "minimal and tolerant configurations parse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const minimal = try build_configuration.parse(allocator,
        \\.{
        \\    .default_step = 0,
        \\    .top_level_steps = .{ .install = 0 },
        \\    .steps = .{
        \\        .{ .name = "install", .owner = .root, .deps = .{}, .extended = .{ .flags = .{ .tag = .top_level }, .description = "Install" } },
        \\    },
        \\    .system_integrations = .{ .{ .name = "z", .status = .enabled }, .{ .name = "png", .status = 7 } },
        \\    .future_field = .{ .anything = "ignored" },
        \\}
    );
    try std.testing.expectEqual(@as(usize, 1), minimal.steps.len);
    try std.testing.expectEqualStrings("install", minimal.defaultStepName().?);
    try std.testing.expectEqual(@as(usize, 0), minimal.options.len);
    try std.testing.expectEqualStrings("enabled", minimal.system_integrations[0].status);
    try std.testing.expectEqualStrings("unknown", minimal.system_integrations[1].status);

    // A step tag this parser does not know is kept by name; missing extended
    // payloads leave the tag unknown.
    const future = try build_configuration.parse(allocator,
        \\.{ .steps = .{ .{ .name = "x", .extended = .{ .flags = .{ .tag = .brand_new } } }, .{ .name = "y" } } }
    );
    try std.testing.expectEqualStrings("brand_new", future.steps[0].tag);
    try std.testing.expectEqualStrings("unknown", future.steps[1].tag);
    try std.testing.expectEqual(@as(?u32, null), future.default_step);
    try std.testing.expectEqual(@as(?[]const u8, null), future.defaultStepName());

    // An out-of-range default step has no name.
    const dangling = try build_configuration.parse(allocator, ".{ .default_step = 5, .steps = .{} }");
    try std.testing.expectEqual(@as(?[]const u8, null), dangling.defaultStepName());
}

test "malformed configurations are rejected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    try std.testing.expectError(error.InvalidZon, build_configuration.parse(allocator, ""));
    try std.testing.expectError(error.InvalidZon, build_configuration.parse(allocator, ".{ .steps = "));
    try std.testing.expectError(error.InvalidZon, build_configuration.parse(allocator, "error: no build.zig file found\n"));
    try std.testing.expectError(error.UnexpectedShape, build_configuration.parse(allocator, ".{ .default_step = 0 }"));
    try std.testing.expectError(error.UnexpectedShape, build_configuration.parse(allocator, "\"steps\""));
    try std.testing.expectError(error.UnexpectedShape, build_configuration.parse(allocator, ".{ .steps = 3 }"));
    try std.testing.expectError(error.UnexpectedShape, build_configuration.parse(allocator, ".{ .steps = .{ .{ .owner = .root } } }"));
    try std.testing.expectError(error.UnexpectedShape, build_configuration.parse(allocator, ".{ .steps = .{ .{ .name = \"a\", .deps = .{ -1 } } } }"));
    try std.testing.expectError(error.UnexpectedShape, build_configuration.parse(allocator, ".{ .steps = .{}, .top_level_steps = .{ .install = \"x\" } }"));
}

test "parse frees its intermediate trees when it rejects input" {
    // The testing allocator reports leaks: a rejected parse must free the
    // source copy, AST, and ZOIR it built.
    try std.testing.expectError(error.InvalidZon, build_configuration.parse(std.testing.allocator, ".{ .steps = "));
    try std.testing.expectError(error.UnexpectedShape, build_configuration.parse(std.testing.allocator, ".{ .default_step = 0 }"));
}

test "print-configuration support is keyed by the project Zig release" {
    try std.testing.expectEqual(build_configuration.Support.supported, build_configuration.support("0.17.1"));
    try std.testing.expectEqual(build_configuration.Support.supported, build_configuration.support("0.18.0-dev.12+abc"));
    try std.testing.expectEqual(build_configuration.Support.supported, build_configuration.support("1.0.0"));
    try std.testing.expectEqual(build_configuration.Support.too_old, build_configuration.support("0.16.0"));
    try std.testing.expectEqual(build_configuration.Support.too_old, build_configuration.support("0.15.2"));
    try std.testing.expectEqual(build_configuration.Support.unknown, build_configuration.support(null));
    try std.testing.expectEqual(build_configuration.Support.unknown, build_configuration.support("master"));
    try std.testing.expectEqualStrings("too_old", build_configuration.Support.too_old.text());
}

test "configurations past the step cap are truncated and flagged" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(allocator, ".{ .steps = .{");
    const total = build_configuration.max_steps + 3;
    for (0..total) |_| try text.appendSlice(allocator, ".{ .name = \"s\" },");
    try text.appendSlice(allocator, "} }");
    const config = try build_configuration.parse(allocator, text.items);
    try std.testing.expectEqual(build_configuration.max_steps, config.steps.len);
    try std.testing.expectEqual(total, config.step_count);
    try std.testing.expect(config.steps_truncated);
}

test "deeply nested configuration text is rejected before the ZON parser sees it" {
    // 3000 nested tuples overflow the recursive parser's stack in a Debug
    // build, 20000 in a ReleaseSafe one.
    const allocator = std.testing.allocator;
    for ([_]usize{ 3000, 20_000, 100_000 }) |depth| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(allocator);
        try text.appendSlice(allocator, ".{ .steps = ");
        for (0..depth) |_| try text.appendSlice(allocator, ".{");
        try text.appendNTimes(allocator, '}', depth);
        try text.appendSlice(allocator, " }");
        try std.testing.expectError(error.NestingTooDeep, build_configuration.parse(allocator, text.items));
    }
}
