//! Pins the rewrite safety net: results that gain parse errors are refused,
//! and pathologically nested input is rejected by the token scan before the
//! recursive parser ever sees it.

const std = @import("std");

const syntax_guard = @import("syntax_guard.zig");

/// One repeated-nesting shape: `prefix open*n mid close*n suffix`.
const Shape = struct {
    prefix: []const u8,
    open: []const u8,
    mid: []const u8,
    close: []const u8 = "",
    suffix: []const u8,
    language: syntax_guard.Language = .zig,
};

/// Every way the parser recurses: brackets, prefix operators, type prefixes,
/// statement and expression chains, payload captures, and mismatched closers.
const shapes = [_]Shape{
    .{ .prefix = "const x = ", .open = "(", .mid = "1", .close = ")", .suffix = ";" },
    .{ .prefix = "fn f() void {", .open = "{", .mid = "", .close = "}", .suffix = "}" },
    .{ .prefix = "const x = ", .open = "a[", .mid = "0", .close = "]", .suffix = ";" },
    .{ .prefix = "const x = ", .open = "f(", .mid = "1", .close = ")", .suffix = ";" },
    .{ .prefix = "const x = ", .open = ".{ .a = ", .mid = "1", .close = " }", .suffix = ";" },
    .{ .prefix = "const S = ", .open = "struct { const T = ", .mid = "u8", .close = "; }", .suffix = ";" },
    .{ .prefix = "fn f() void { ", .open = "switch (a) { else => ", .mid = "{}", .close = ", }", .suffix = " }" },
    .{ .prefix = "const x: ", .open = "[1]", .mid = "u8", .suffix = " = undefined;" },
    .{ .prefix = "const x: ", .open = "?", .mid = "u8", .suffix = " = null;" },
    .{ .prefix = "const x: ", .open = "*align(1) ", .mid = "u8", .suffix = " = undefined;" },
    .{ .prefix = "const x: ", .open = "fn () ", .mid = "void", .suffix = " = undefined;" },
    .{ .prefix = "const x: ", .open = "anyframe->", .mid = "u8", .suffix = " = undefined;" },
    .{ .prefix = "fn f() ", .open = "A!", .mid = "void", .suffix = " {}" },
    .{ .prefix = "const x = ", .open = "-", .mid = "1", .suffix = ";" },
    .{ .prefix = "const x = ", .open = "!", .mid = "a", .suffix = ";" },
    .{ .prefix = "const x = ", .open = "&", .mid = "a", .suffix = ";" },
    .{ .prefix = "const x = ", .open = "try ", .mid = "a", .suffix = ";" },
    .{ .prefix = "const x = ", .open = "comptime ", .mid = "1", .suffix = ";" },
    .{ .prefix = "const x = ", .open = "if (a) 1 else ", .mid = "2", .suffix = ";" },
    .{ .prefix = "const x = ", .open = "if (a) .{} else ", .mid = "1", .suffix = ";" },
    .{ .prefix = "fn f() void { ", .open = "if (a) ", .mid = "{}", .suffix = " }" },
    .{ .prefix = "fn f() void { ", .open = "if (a) {} else ", .mid = "{}", .suffix = " }" },
    .{ .prefix = "fn f() void { ", .open = "while (a) : (i += 1) ", .mid = "{}", .suffix = " }" },
    .{ .prefix = "fn f() void { ", .open = "for (a, b) |x, y| ", .mid = "{}", .suffix = " }" },
    .{ .prefix = "fn f() void { ", .open = "return a orelse ", .mid = "1", .suffix = "; }" },
    .{ .prefix = "fn f() void { b: { ", .open = "break :b ", .mid = "1", .suffix = "; } }" },
    .{ .prefix = "fn f() void { s: switch (a) { else => ", .open = "continue :s ", .mid = "1", .suffix = ", } }" },
    .{ .prefix = "fn f() void { ", .open = "( { ) ; ", .mid = "", .suffix = "}" },
    .{ .prefix = "", .open = ".{ .a = ", .mid = "1", .close = " }", .suffix = "", .language = .zon },
    .{ .prefix = "", .open = "-", .mid = "1", .suffix = "", .language = .zon },
};

/// Builds one shape repeated `count` times as a NUL-terminated buffer.
fn buildShape(allocator: std.mem.Allocator, shape: Shape, count: usize) ![:0]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, shape.prefix);
    for (0..count) |_| try out.appendSlice(allocator, shape.open);
    try out.appendSlice(allocator, shape.mid);
    for (0..count) |_| try out.appendSlice(allocator, shape.close);
    try out.appendSlice(allocator, shape.suffix);
    return out.toOwnedSliceSentinel(allocator, 0);
}

test "nesting scan accepts ordinary source" {
    const source =
        \\const std = @import("std");
        \\
        \\/// Adds two numbers.
        \\pub fn add(a: i32, b: i32) i32 {
        \\    if (a == 0) return b else if (b == 0) return a;
        \\    const table = [_]i32{ -1, -2, -3, -4 };
        \\    for (table, 0..) |value, index| {
        \\        _ = value;
        \\        _ = index;
        \\    }
        \\    return a + b;
        \\}
    ;
    try std.testing.expect(syntax_guard.nestingWithinLimit(source));
}

test "nesting scan rejects every recursion shape at pathological depth without parsing" {
    const allocator = std.testing.allocator;
    for (shapes) |shape| {
        const source = try buildShape(allocator, shape, 100_000);
        defer allocator.free(source);
        try std.testing.expect(!syntax_guard.nestingWithinLimit(source));
        // The guarded parse reports "too deep" instead of recursing.
        try std.testing.expect(try syntax_guard.parseGuarded(allocator, shape.language, source) == null);
        try std.testing.expect(try syntax_guard.parseErrorCount(allocator, shape.language, source) == null);
    }
}

test "deepest accepted nesting of every shape still parses" {
    const allocator = std.testing.allocator;
    for (shapes) |shape| {
        // Largest repeat count the scan accepts for this shape.
        var low: usize = 0;
        var high: usize = 2 * syntax_guard.max_nesting_cost;
        while (low < high) {
            const mid = (low + high + 1) / 2;
            const candidate = try buildShape(allocator, shape, mid);
            defer allocator.free(candidate);
            if (syntax_guard.nestingWithinLimit(candidate)) low = mid else high = mid - 1;
        }
        try std.testing.expect(low >= 32);
        try std.testing.expect(low < 2 * syntax_guard.max_nesting_cost);

        const source = try buildShape(allocator, shape, low);
        defer allocator.free(source);
        var parsed = (try syntax_guard.parseGuarded(allocator, shape.language, source)).?;
        defer parsed.deinit(allocator);
        try std.testing.expect(parsed.tree.nodes.len > 0);
    }
}

test "payload captures do not release a statement chain" {
    const allocator = std.testing.allocator;
    // The comma inside `|x, y|` is not a list separator; every `for` stays open.
    const source = try buildShape(allocator, .{ .prefix = "fn f() void { ", .open = "for (a, b) |x, y| ", .mid = "{}", .suffix = " }" }, 5_000);
    defer allocator.free(source);
    try std.testing.expect(!syntax_guard.nestingWithinLimit(source));

    // A flat list of negative numbers and a long run of statements are not nesting.
    var flat = std.ArrayList(u8).empty;
    defer flat.deinit(allocator);
    try flat.appendSlice(allocator, "const t = [_]i32{ ");
    for (0..5_000) |_| try flat.appendSlice(allocator, "-1, ");
    try flat.appendSlice(allocator, "};\nfn f() void {\n");
    for (0..5_000) |_| try flat.appendSlice(allocator, "    if (a) { b(); }\n    x = y.?.*;\n");
    try flat.appendSlice(allocator, "}\n");
    const flat_z = try allocator.dupeSentinel(u8, flat.items, 0);
    defer allocator.free(flat_z);
    try std.testing.expect(syntax_guard.nestingWithinLimit(flat_z));
}

test "checkRewrite accepts clean results and refuses new parse errors" {
    const allocator = std.testing.allocator;
    const good = "const a = 1;\n";
    const broken = "const a = ;\n";
    const more_broken = "const a = ;\nconst b = ;\n";

    const clean = try syntax_guard.checkRewrite(allocator, "src/a.zig", good, "const a = 2;\n");
    try std.testing.expectEqual(syntax_guard.Status.ok, clean.status);
    try std.testing.expect(clean.allowsWrite());

    const refused = try syntax_guard.checkRewrite(allocator, "src/a.zig", good, broken);
    try std.testing.expectEqual(syntax_guard.Status.new_parse_errors, refused.status);
    try std.testing.expect(!refused.allowsWrite());
    try std.testing.expectEqual(@as(?usize, 0), refused.errors_before);
    try std.testing.expect(refused.errors_after.? > 0);

    // An input that was already broken may stay as broken, but not get worse.
    const same = try syntax_guard.checkRewrite(allocator, "src/a.zig", broken, "const a = ;\n// note\n");
    try std.testing.expectEqual(syntax_guard.Status.ok, same.status);
    const worse = try syntax_guard.checkRewrite(allocator, "src/a.zig", broken, more_broken);
    try std.testing.expectEqual(syntax_guard.Status.new_parse_errors, worse.status);

    // A doc comment left without a declaration is a parse error.
    const dangling = try syntax_guard.checkRewrite(allocator, "src/root.zig", "/// Doc.\npub const a = 1;\n", "/// Doc.\n");
    try std.testing.expectEqual(syntax_guard.Status.new_parse_errors, dangling.status);
}

test "checkRewrite covers zon, skips other files, and fails closed on deep nesting" {
    const allocator = std.testing.allocator;
    const zon = try syntax_guard.checkRewrite(allocator, "build.zig.zon", ".{ .name = .a }\n", ".{ .name = }\n");
    try std.testing.expectEqual(syntax_guard.Status.new_parse_errors, zon.status);

    const other = try syntax_guard.checkRewrite(allocator, "README.md", "a", "((((");
    try std.testing.expectEqual(syntax_guard.Status.not_checked, other.status);
    try std.testing.expect(other.allowsWrite());

    const deep = try buildShape(allocator, shapes[0], 100_000);
    defer allocator.free(deep);
    const refused = try syntax_guard.checkRewrite(allocator, "src/a.zig", "const a = 1;\n", deep);
    try std.testing.expectEqual(syntax_guard.Status.too_deeply_nested, refused.status);
    try std.testing.expect(!refused.allowsWrite());

    try std.testing.expectEqual(syntax_guard.Language.zig, syntax_guard.languageForPath("src/A.ZIG").?);
    try std.testing.expect(syntax_guard.languageForPath("notes.txt") == null);
}
