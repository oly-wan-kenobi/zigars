//! Pins the parser pre-scan: sources that would recurse `std.zig.Ast.parse`
//! past the cap are rejected without being parsed, and ordinary long or
//! moderately nested sources are accepted.
const std = @import("std");

const syntax_nesting = @import("syntax_nesting.zig");

/// `prefix`, then `open` and `close` repeated `depth` times around `core`.
fn nested(allocator: std.mem.Allocator, prefix: []const u8, open: []const u8, core: []const u8, close: []const u8, suffix: []const u8, depth: usize) ![:0]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, prefix);
    for (0..depth) |_| try out.appendSlice(allocator, open);
    try out.appendSlice(allocator, core);
    for (0..depth) |_| try out.appendSlice(allocator, close);
    try out.appendSlice(allocator, suffix);
    return out.toOwnedSliceSentinel(allocator, 0);
}

fn expectTooDeep(source: [:0]const u8) !void {
    try std.testing.expectError(error.NestingTooDeep, syntax_nesting.check(source));
    const report = syntax_nesting.scan(source);
    try std.testing.expect(report.too_deep);
    try std.testing.expect(report.peak_units > syntax_nesting.max_units);
    try std.testing.expect(report.offset < source.len);
}

fn expectAccepted(source: [:0]const u8) !void {
    try syntax_nesting.check(source);
    const report = syntax_nesting.scan(source);
    try std.testing.expect(!report.too_deep);
    try std.testing.expect(report.peak_units <= syntax_nesting.max_units);
}

test "nested parentheses that overflow the parser stack are rejected" {
    const allocator = std.testing.allocator;
    // 3000 levels crash a Debug build of the parser, 20000 a ReleaseSafe one.
    for ([_]usize{ 100, 3000, 20_000, 200_000 }) |depth| {
        const source = try nested(allocator, "const x = ", "(", "1", ")", ";\n", depth);
        defer allocator.free(source);
        try expectTooDeep(source);
    }
}

test "every bracket kind and unclosed nesting is rejected" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { prefix: []const u8, open: []const u8, core: []const u8, close: []const u8 }{
        .{ .prefix = "const x = ", .open = "[", .core = "1", .close = "]" },
        .{ .prefix = "const x = ", .open = ".{", .core = "1", .close = "}" },
        .{ .prefix = "const x = ", .open = ".{ .a = ", .core = "1", .close = " }" },
        .{ .prefix = "fn f() void ", .open = "{", .core = "", .close = "}" },
        .{ .prefix = "const T = ", .open = "struct { a: ", .core = "u8", .close = " }" },
        .{ .prefix = "const x = ", .open = "f(", .core = "1", .close = ")" },
        .{ .prefix = "const x = ", .open = "switch (a) { else => ", .core = "1", .close = " }" },
        // Never closed: the parser still descends once per opener.
        .{ .prefix = "const x = ", .open = "(", .core = "", .close = "" },
        .{ .prefix = "", .open = "{", .core = "", .close = "" },
    };
    for (cases) |case| {
        const source = try nested(allocator, case.prefix, case.open, case.core, case.close, ";\n", 3000);
        defer allocator.free(source);
        try expectTooDeep(source);
    }
}

test "ZON nesting is rejected" {
    const allocator = std.testing.allocator;
    const source = try nested(allocator, "", ".{ .dependencies = ", ".{}", " }", "\n", 3000);
    defer allocator.free(source);
    try expectTooDeep(source);
}

test "prefix operator and keyword chains are rejected" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { prefix: []const u8, open: []const u8, core: []const u8 }{
        .{ .prefix = "const x = ", .open = "!", .core = "a" },
        .{ .prefix = "const x = ", .open = "-", .core = "a" },
        .{ .prefix = "const x = ", .open = "~", .core = "a" },
        .{ .prefix = "const x = ", .open = "&", .core = "a" },
        .{ .prefix = "const x = ", .open = "try ", .core = "a" },
        .{ .prefix = "const T = ", .open = "*", .core = "u8" },
        .{ .prefix = "const T = ", .open = "?", .core = "u8" },
        .{ .prefix = "const T = ", .open = "[]", .core = "u8" },
        .{ .prefix = "const T = ", .open = "[*]const ", .core = "u8" },
        .{ .prefix = "const T = ", .open = "a!", .core = "u8" },
        .{ .prefix = "fn f() void { ", .open = "comptime ", .core = "g()" },
        .{ .prefix = "fn f() void { ", .open = "defer ", .core = "g()" },
        .{ .prefix = "fn f() void { ", .open = "if (a) ", .core = "g()" },
        .{ .prefix = "fn f() void { ", .open = "while (a) ", .core = "g()" },
        .{ .prefix = "fn f() void { ", .open = "for (a) |_| ", .core = "g()" },
        .{ .prefix = "const x = ", .open = "if (a) b else ", .core = "c" },
        .{ .prefix = "const x = ", .open = "a orelse return ", .core = "c" },
    };
    for (cases) |case| {
        const source = try nested(allocator, case.prefix, case.open, case.core, "", ";\n", 20_000);
        defer allocator.free(source);
        try expectTooDeep(source);
    }
}

test "pointer prefixes after a bitwise or are not hidden as a capture" {
    const allocator = std.testing.allocator;
    // `(a) | * * ... u8` reads like the start of a `|*v|` capture, but the
    // `|` is a bitwise or and the parser recurses once per `*`: 20000 of
    // them overflow a Debug parser stack, 50000 a ReleaseSafe one.
    for ([_]usize{ 600, 20_000, 50_000 }) |depth| {
        const bare = try nested(allocator, "const x = (a) | ", "* ", "u8", "", ";\n", depth);
        defer allocator.free(bare);
        try expectTooDeep(bare);
        const named = try nested(allocator, "const x = (a) | b ", "* ", "u8", "", ";\n", depth);
        defer allocator.free(named);
        try expectTooDeep(named);
    }

    // Real captures, pointer ones included, stay accepted and parse.
    var loops: std.ArrayList(u8) = .empty;
    defer loops.deinit(allocator);
    try loops.appendSlice(allocator, "fn f(items: []u8, m: ?*u8) void {\n");
    for (0..2000) |_| {
        try loops.appendSlice(allocator, "    for (items, 0..) |*item, i| item.* +%= @truncate(i);\n");
        try loops.appendSlice(allocator, "    if (m) |*p| p.*.* = 0 else {}\n");
        try loops.appendSlice(allocator, "    while (m) |*p| : (p.* = null) {}\n");
    }
    try loops.appendSlice(allocator, "}\n");
    const loops_source = try loops.toOwnedSliceSentinel(allocator, 0);
    defer allocator.free(loops_source);
    try expectAccepted(loops_source);
    var tree = try std.zig.Ast.parse(allocator, loops_source, .{ .mode = .zig });
    defer tree.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), tree.errors.len);
}

test "moderately nested and long flat sources are accepted and parse" {
    const allocator = std.testing.allocator;

    const parens = try nested(allocator, "const x = ", "(", "1", ")", ";\n", 40);
    defer allocator.free(parens);
    try expectAccepted(parens);
    var tree = try std.zig.Ast.parse(allocator, parens, .{ .mode = .zig });
    tree.deinit(allocator);

    // Length alone is not depth: statements, binary operators, call arguments
    // and container fields are parsed in loops.
    var flat: std.ArrayList(u8) = .empty;
    defer flat.deinit(allocator);
    try flat.appendSlice(allocator, "const S = struct {\n");
    for (0..5000) |index| try flat.print(allocator, "    f{d}: ?*const [4]u8 = null,\n", .{index});
    try flat.appendSlice(allocator, "};\nfn f(a: u32) u32 {\n    var total: u32 = 0;\n");
    for (0..5000) |_| try flat.appendSlice(allocator, "    total += (a + 1) * g(.{ a, -a, !true }, &total);\n");
    try flat.appendSlice(allocator, "    return total");
    for (0..5000) |_| try flat.appendSlice(allocator, " + a");
    try flat.appendSlice(allocator, ";\n}\n");
    const flat_source = try flat.toOwnedSliceSentinel(allocator, 0);
    defer allocator.free(flat_source);
    try expectAccepted(flat_source);
    var flat_tree = try std.zig.Ast.parse(allocator, flat_source, .{ .mode = .zig });
    defer flat_tree.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), flat_tree.errors.len);
}

test "a long statement-level else-if chain is accepted" {
    const allocator = std.testing.allocator;
    var chain: std.ArrayList(u8) = .empty;
    defer chain.deinit(allocator);
    try chain.appendSlice(allocator, "fn f(a: u32) u32 {\n    if (a == 0) {\n        return 0;\n    }");
    for (1..400) |index| try chain.print(allocator, " else if (a == {d}) {{\n        return {d};\n    }}", .{ index, index });
    try chain.appendSlice(allocator, " else {\n        return 1;\n    }\n}\n");
    const source = try chain.toOwnedSliceSentinel(allocator, 0);
    defer allocator.free(source);
    try expectAccepted(source);
    var tree = try std.zig.Ast.parse(allocator, source, .{ .mode = .zig });
    defer tree.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), tree.errors.len);
}

test "only a named function's body counts as a statement block" {
    const allocator = std.testing.allocator;
    // Return types with braces of their own come before the body.
    for ([_][]const u8{ "!void", "error{A}!void", "struct { a: u8 }", "packed struct(u8) { a: u8 }", "union(enum) { a: u8 }", "@TypeOf(g())", "callconv(.c) void" }) |return_type| {
        var chain: std.ArrayList(u8) = .empty;
        defer chain.deinit(allocator);
        try chain.print(allocator, "fn f(a: u32) {s} {{\n    if (a == 0) {{}}", .{return_type});
        for (1..400) |index| try chain.print(allocator, " else if (a == {d}) {{}}", .{index});
        try chain.appendSlice(allocator, "\n}\n");
        const source = try chain.toOwnedSliceSentinel(allocator, 0);
        defer allocator.free(source);
        try expectAccepted(source);
    }

    // The same chain in an initializer of function pointers is an expression
    // chain, which the parser descends into once per link.
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(allocator);
    try list.appendSlice(allocator, "const handlers = [_]*const fn () void{ if (a == 0) {}");
    for (1..400) |index| try list.print(allocator, " else if (a == {d}) {{}}", .{index});
    try list.appendSlice(allocator, " };\n");
    const init_source = try list.toOwnedSliceSentinel(allocator, 0);
    defer allocator.free(init_source);
    try expectTooDeep(init_source);
}

test "project sources stay far below the cap" {
    const sources = [_][:0]const u8{
        @embedFile("syntax_nesting.zig"),
        @embedFile("analysis.zig"),
        @embedFile("build_configuration.zig"),
    };
    for (sources) |source| {
        const report = syntax_nesting.scan(source);
        try std.testing.expect(!report.too_deep);
        try std.testing.expect(report.peak_units < syntax_nesting.max_units / 2);
    }
}

test "stray closers and comments do not hide nesting" {
    const allocator = std.testing.allocator;
    // Mismatched closers do not make the parser return from a level.
    const stray = try nested(allocator, "const x = ", "(]", "1", "", ";\n", 3000);
    defer allocator.free(stray);
    try expectTooDeep(stray);

    // Brackets inside comments and strings are not nesting.
    var quiet: std.ArrayList(u8) = .empty;
    defer quiet.deinit(allocator);
    try quiet.appendSlice(allocator, "// ");
    for (0..5000) |_| try quiet.append(allocator, '(');
    try quiet.appendSlice(allocator, "\nconst s = \"");
    for (0..5000) |_| try quiet.append(allocator, '[');
    try quiet.appendSlice(allocator, "\";\n");
    const quiet_source = try quiet.toOwnedSliceSentinel(allocator, 0);
    defer allocator.free(quiet_source);
    try expectAccepted(quiet_source);
}
