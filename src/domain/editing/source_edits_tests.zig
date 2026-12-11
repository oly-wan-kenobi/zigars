//! Pins the AST-backed refactor edits: a moved declaration takes its own doc
//! comments and nothing of its neighbours, and import organizing only moves
//! complete single-line import declarations together with their doc comments.

const std = @import("std");

const source_edits = @import("source_edits.zig");
const syntax_guard = @import("syntax_guard.zig");

/// Asserts that `source` parses without errors.
fn expectParses(source: []const u8) !void {
    const count = try syntax_guard.parseErrorCount(std.testing.allocator, .zig, source);
    try std.testing.expectEqual(@as(?usize, 0), count);
}

test "declaration span carries its own doc comments and leaves the next declaration intact" {
    const allocator = std.testing.allocator;
    const source =
        \\/// Adds two numbers.
        \\pub fn add(a: i32, b: i32) i32 {
        \\    return a + b;
        \\}
        \\
        \\/// Multiplies two numbers.
        \\pub fn mul(a: i32, b: i32) i32 {
        \\    return a * b;
        \\}
        \\
    ;
    const span = (try source_edits.declarationSpan(allocator, source, "add")).?;
    try std.testing.expectEqualStrings(
        \\/// Adds two numbers.
        \\pub fn add(a: i32, b: i32) i32 {
        \\    return a + b;
        \\}
        \\
    , source[span.start..span.end]);

    const remaining = try source_edits.removeSpan(allocator, source, span);
    defer allocator.free(remaining);
    try std.testing.expectEqualStrings(
        \\/// Multiplies two numbers.
        \\pub fn mul(a: i32, b: i32) i32 {
        \\    return a * b;
        \\}
        \\
    , remaining);
    try expectParses(remaining);
}

test "declaration span covers modifiers, semicolons, and trailing comments only" {
    const allocator = std.testing.allocator;
    const source =
        \\const std = @import("std");
        \\
        \\/// Limit.
        \\/// Second doc line.
        \\pub const limit: usize = 4; // trailing note
        \\// A plain comment that belongs to nothing.
        \\export fn exported() void {}
        \\extern "c" fn puts(text: [*:0]const u8) c_int;
        \\var counter: u32 = 0;
        \\test "named" {}
        \\
    ;
    const limit = (try source_edits.declarationSpan(allocator, source, "limit")).?;
    try std.testing.expectEqualStrings(
        \\/// Limit.
        \\/// Second doc line.
        \\pub const limit: usize = 4; // trailing note
        \\
    , source[limit.start..limit.end]);

    const exported = (try source_edits.declarationSpan(allocator, source, "exported")).?;
    try std.testing.expectEqualStrings("export fn exported() void {}\n", source[exported.start..exported.end]);

    const puts = (try source_edits.declarationSpan(allocator, source, "puts")).?;
    try std.testing.expectEqualStrings("extern \"c\" fn puts(text: [*:0]const u8) c_int;\n", source[puts.start..puts.end]);

    const counter = (try source_edits.declarationSpan(allocator, source, "counter")).?;
    try std.testing.expectEqualStrings("var counter: u32 = 0;\n", source[counter.start..counter.end]);

    // Names match whole identifiers only; tests and absent names are not found.
    try std.testing.expect(try source_edits.declarationSpan(allocator, source, "count") == null);
    try std.testing.expect(try source_edits.declarationSpan(allocator, source, "named") == null);
    try std.testing.expect(try source_edits.declarationSpan(allocator, source, "missing") == null);
}

test "declaration span stops at the token when more code shares the line" {
    const allocator = std.testing.allocator;
    const source = "const a = 1; const b = 2;\n";
    const a = (try source_edits.declarationSpan(allocator, source, "a")).?;
    try std.testing.expectEqualStrings("const a = 1;", source[a.start..a.end]);
    const b = (try source_edits.declarationSpan(allocator, source, "b")).?;
    try std.testing.expectEqualStrings("const b = 2;\n", source[b.start..b.end]);

    const quoted = "const @\"odd name\" = 1;\n";
    try std.testing.expect(try source_edits.declarationSpan(allocator, quoted, "odd name") != null);
    try std.testing.expect(try source_edits.declarationSpan(allocator, quoted, "@\"odd name\"") != null);
}

test "removeSpan collapses the blank line a removed declaration leaves behind" {
    const allocator = std.testing.allocator;
    const source = "const a = 1;\n\nconst b = 2;\n\nconst c = 3;\n";
    const middle = (try source_edits.declarationSpan(allocator, source, "b")).?;
    const without_middle = try source_edits.removeSpan(allocator, source, middle);
    defer allocator.free(without_middle);
    try std.testing.expectEqualStrings("const a = 1;\n\nconst c = 3;\n", without_middle);

    const last = (try source_edits.declarationSpan(allocator, source, "c")).?;
    const without_last = try source_edits.removeSpan(allocator, source, last);
    defer allocator.free(without_last);
    try std.testing.expectEqualStrings("const a = 1;\n\nconst b = 2;\n", without_last);
}

test "edits refuse sources that are nested too deeply to parse" {
    const allocator = std.testing.allocator;
    var deep = std.ArrayList(u8).empty;
    defer deep.deinit(allocator);
    try deep.appendSlice(allocator, "const a = ");
    for (0..50_000) |_| try deep.append(allocator, '(');
    try deep.appendSlice(allocator, "1");
    for (0..50_000) |_| try deep.append(allocator, ')');
    try deep.appendSlice(allocator, ";\n");
    try std.testing.expectError(error.SourceTooDeeplyNested, source_edits.declarationSpan(allocator, deep.items, "a"));
    try std.testing.expectError(error.SourceTooDeeplyNested, source_edits.organizeImports(allocator, deep.items));
}

test "edits still work around a declaration the parser rejects" {
    const allocator = std.testing.allocator;
    // `broken` does not parse; the declarations around it keep exact boundaries.
    const source =
        \\const z = @import("z.zig");
        \\const a = @import("a.zig");
        \\
        \\const broken = ;
        \\
        \\/// Kept whole.
        \\pub fn keep() void {}
        \\
    ;
    const span = (try source_edits.declarationSpan(allocator, source, "keep")).?;
    try std.testing.expectEqualStrings("/// Kept whole.\npub fn keep() void {}\n", source[span.start..span.end]);
    try std.testing.expect(try source_edits.declarationSpan(allocator, source, "broken") == null);

    const organized = try source_edits.organizeImports(allocator, source);
    defer allocator.free(organized);
    try std.testing.expect(std.mem.startsWith(u8, organized, "const a = @import(\"a.zig\");\nconst z = @import(\"z.zig\");\n\nconst broken = ;\n"));
    const check = try syntax_guard.checkRewrite(allocator, "src/a.zig", source, organized);
    try std.testing.expectEqual(syntax_guard.Status.ok, check.status);
}

test "organizeImports moves doc comments with their import" {
    const allocator = std.testing.allocator;
    const source =
        \\const std = @import("std");
        \\
        \\/// The b module.
        \\pub const b = @import("b.zig");
        \\/// The a module.
        \\pub const a = @import("a.zig");
        \\
    ;
    const organized = try source_edits.organizeImports(allocator, source);
    defer allocator.free(organized);
    try std.testing.expectEqualStrings(
        \\const std = @import("std");
        \\/// The a module.
        \\pub const a = @import("a.zig");
        \\/// The b module.
        \\pub const b = @import("b.zig");
        \\
    , organized);
    try expectParses(organized);
}

test "organizeImports leaves multi-line and call-fed import statements in place" {
    const allocator = std.testing.allocator;
    const source =
        \\const std = @import("std");
        \\const cfg = @import("cfg.zig").make(.{
        \\    .x = 1,
        \\});
        \\const a = @import("a.zig");
        \\
    ;
    const organized = try source_edits.organizeImports(allocator, source);
    defer allocator.free(organized);
    try std.testing.expectEqualStrings(
        \\const a = @import("a.zig");
        \\const std = @import("std");
        \\const cfg = @import("cfg.zig").make(.{
        \\    .x = 1,
        \\});
        \\
    , organized);
    try expectParses(organized);

    // A statement split over lines is not moved even when it is a plain import.
    const split = "const z = @import(\"z.zig\");\nconst a =\n    @import(\"a.zig\");\nconst b = @import(\"b.zig\");\n";
    const split_result = try source_edits.organizeImports(allocator, split);
    defer allocator.free(split_result);
    try std.testing.expectEqualStrings("const b = @import(\"b.zig\");\nconst z = @import(\"z.zig\");\nconst a =\n    @import(\"a.zig\");\n", split_result);
    try expectParses(split_result);
}

test "organizeImports sorts, deduplicates, and keeps everything else where it was" {
    const allocator = std.testing.allocator;
    const source =
        \\//! Module docs.
        \\const std = @import("std");
        \\const mem = @import("std").mem; // field access is still an import
        \\
        \\pub fn main() void {
        \\    const scoped = @import("scoped.zig");
        \\    _ = scoped;
        \\}
        \\
        \\const b = @import("b.zig");
        \\const std = @import("std");
        \\var mutable = @import("m.zig");
        \\const one = @import("one.zig"); const two = 2;
        \\
        \\test {
        \\    _ = @import("t.zig");
        \\}
        \\
    ;
    const organized = try source_edits.organizeImports(allocator, source);
    defer allocator.free(organized);
    try std.testing.expectEqualStrings(
        \\//! Module docs.
        \\const b = @import("b.zig");
        \\const mem = @import("std").mem; // field access is still an import
        \\const std = @import("std");
        \\
        \\pub fn main() void {
        \\    const scoped = @import("scoped.zig");
        \\    _ = scoped;
        \\}
        \\
        \\var mutable = @import("m.zig");
        \\const one = @import("one.zig"); const two = 2;
        \\
        \\test {
        \\    _ = @import("t.zig");
        \\}
        \\
    , organized);
}

test "organizeImports returns the source unchanged when there is nothing to reorder" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{
        "",
        "pub fn main() void {}\n",
        "const std = @import(\"std\");\npub fn main() void {}\n",
        "const a = @import(\"a.zig\");\nconst b = @import(\"b.zig\");\n",
    }) |source| {
        const organized = try source_edits.organizeImports(allocator, source);
        defer allocator.free(organized);
        try std.testing.expectEqualStrings(source, organized);
    }
}
