//! Fixture-driven tests for analysis.zig: parser-backed source summaries,
//! malformed-source partial results, heuristic advisory scanners, and the
//! workspace path-skip policy.
const std = @import("std");

const analysis = @import("analysis.zig");

test "parser-backed source summary covers static-analysis fixture" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const summary = try analysis.parseSourceSummary(arena.allocator(), "fixture.zig", @embedFile("fixtures/static_analysis_tricky.fixture"));
    try std.testing.expectEqual(analysis.ParseStatus.ok, summary.parse.status);
    try std.testing.expect(!summary.parse.partial_result);
    try std.testing.expect(hasDeclaration(summary.declarations, "Outer"));
    try std.testing.expect(hasDeclaration(summary.declarations, "nested"));
    try std.testing.expect(hasDeclaration(summary.declarations, "LocalErrors"));
    try std.testing.expect(hasImport(summary.imports, "std", "std"));
    try std.testing.expect(hasImport(summary.imports, "math.zig", "math_alias"));
    try std.testing.expect(hasTest(summary.tests, "outer works"));
    try std.testing.expect(hasTest(summary.tests, "escaped \"quote\" text"));
    try std.testing.expect(!hasDeclaration(summary.declarations, "Missing"));
    try std.testing.expect(!hasImport(summary.imports, "std", "wrong_alias"));
    try std.testing.expect(!hasImportValue(summary.imports, "missing.zig"));
    try std.testing.expect(!hasTest(summary.tests, "missing"));
}

test "parser-backed source summary marks malformed fixtures partial" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const malformed = try analysis.parseSourceSummary(arena.allocator(), "malformed.zig", @embedFile("fixtures/static_analysis_malformed.fixture"));
    try std.testing.expectEqual(analysis.ParseStatus.syntax_errors, malformed.parse.status);
    try std.testing.expect(malformed.parse.partial_result);
    try std.testing.expect(!malformed.parse.result_complete);
    try std.testing.expect(malformed.parse.parse_error_count > 0);
    try std.testing.expect(hasImportValue(malformed.imports, "std"));

    const sample = try analysis.parseSourceSummary(arena.allocator(), "usingnamespace.zig", @embedFile("fixtures/static_analysis_usingnamespace.fixture"));
    try std.testing.expectEqual(analysis.ParseStatus.syntax_errors, sample.parse.status);
    try std.testing.expect(hasImport(sample.imports, "std", "std"));
}

test "heuristic summaries preserve advisory source policy" {
    const text =
        \\pub fn main() void {}
        \\const Hidden = struct {};
        \\const std = @import("std");
    ;
    const summary = try analysis.declarationSummaryText(std.testing.allocator, "x.zig", text);
    defer std.testing.allocator.free(summary);
    try std.testing.expect(std.mem.indexOf(u8, summary, "Capability tier: advisory_orientation") != null);
    try std.testing.expect(std.mem.indexOf(u8, summary, "pub fn main") != null);

    const allocations = try analysis.allocationSummaryText(std.testing.allocator, "x.zig", "var list: std.ArrayList(u8) = .empty;\n");
    defer std.testing.allocator.free(allocations);
    try std.testing.expect(std.mem.indexOf(u8, allocations, "ArrayList") != null);
}

test "workspace skip policy remains cache and artifact oriented" {
    try std.testing.expect(analysis.skipWorkspacePath(".zig-cache/o/file.zig"));
    try std.testing.expect(analysis.skipWorkspacePath(".zigars-cache/profile/out.zig"));
    try std.testing.expect(analysis.skipWorkspacePath("zig-out/bin/main.zig"));
    try std.testing.expect(analysis.skipWorkspacePath("zig-pkg/mcp/src/server.zig"));
    try std.testing.expect(!analysis.skipWorkspacePath("src/main.zig"));
}

test "workspace skip policy matches whole path components" {
    // Names that merely start with a skipped directory name are real sources.
    try std.testing.expect(!analysis.skipWorkspacePath("zig-outline.zig"));
    try std.testing.expect(!analysis.skipWorkspacePath("zig-output/real.zig"));
    try std.testing.expect(!analysis.skipWorkspacePath("zig-pkgs/dep.zig"));
    try std.testing.expect(!analysis.skipWorkspacePath("src/zig-out.zig"));
    try std.testing.expect(!analysis.skipWorkspacePath(".zig-cache.zig"));
    try std.testing.expect(!analysis.skipWorkspacePath("src/.gitignore.zig"));
    try std.testing.expect(!analysis.skipWorkspacePath("src/node_modules.zig"));

    // A skipped directory is skipped as a whole component at any depth.
    try std.testing.expect(analysis.skipWorkspacePath("zig-out"));
    try std.testing.expect(analysis.skipWorkspacePath(".git/hooks/x.zig"));
    try std.testing.expect(analysis.skipWorkspacePath("node_modules/pkg/x.zig"));
    try std.testing.expect(analysis.skipWorkspacePath("web/node_modules/pkg/x.zig"));
    try std.testing.expect(analysis.skipWorkspacePath("sub/.zig-cache/o/x.zig"));
    try std.testing.expect(analysis.skipWorkspacePath("sub\\zig-out\\bin\\x.zig"));
}

test "source summary survives prototypes the parser recovered without a return type" {
    // Each source leaves a fn_proto node without a return type in the error
    // tree; asking the tree for that node's last token unwraps null.
    const sources = [_][]const u8{
        "extern fn m();\n",
        "fn m();\n",
        "pub fn m(a: u8);\n",
        "const F = fn();\n",
        "const S = struct { f: fn(), };\n",
        "const S = struct {\n    f: fn (a: u8),\n    pub fn g();\n};\n",
        "pub extern \"c\" fn m(a: c_int, ...);\n",
        "export fn m() callconv(.c);\n",
        "test \"t\" { const f: fn() = undefined; _ = f; }\n",
    };
    for (sources) |source| {
        const summary = try analysis.parseSourceSummary(std.testing.allocator, "proto.zig", source);
        defer summary.deinit(std.testing.allocator);
        try std.testing.expectEqual(analysis.ParseStatus.syntax_errors, summary.parse.status);
        try std.testing.expect(summary.parse.partial_result);
        try std.testing.expect(!summary.parse.result_complete);
        try std.testing.expect(summary.parse.parse_error_count > 0);
    }

    // Evidence around the broken declaration is still reported.
    const mixed =
        \\const std = @import("std");
        \\pub fn before() void {}
        \\extern fn broken();
        \\pub fn after() void {}
        \\test "kept" {}
        \\
    ;
    const summary = try analysis.parseSourceSummary(std.testing.allocator, "mixed.zig", mixed);
    defer summary.deinit(std.testing.allocator);
    try std.testing.expectEqual(analysis.ParseStatus.syntax_errors, summary.parse.status);
    try std.testing.expect(hasDeclaration(summary.declarations, "before"));
    try std.testing.expect(hasDeclaration(summary.declarations, "broken"));
    try std.testing.expect(hasDeclaration(summary.declarations, "after"));
    try std.testing.expect(hasImport(summary.imports, "std", "std"));
    try std.testing.expect(hasTest(summary.tests, "kept"));
    for (summary.declarations) |declaration| {
        if (!std.mem.eql(u8, declaration.name orelse "", "broken")) continue;
        try std.testing.expectEqual(@as(usize, 3), declaration.line);
        try std.testing.expectEqualStrings("extern fn broken();", declaration.signature);
    }
}

test "source summary survives every truncation and byte deletion of a fixture" {
    // Damaged sources reach every recovery path of the parser; none of the
    // resulting error trees may crash the summary walk.
    const fixture = @embedFile("fixtures/static_analysis_tricky.fixture");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = try std.testing.allocator.alloc(u8, fixture.len);
    defer std.testing.allocator.free(scratch);
    for (0..fixture.len) |cut| {
        _ = try analysis.parseSourceSummary(arena.allocator(), "cut.zig", fixture[0..cut]);
        @memcpy(scratch[0..cut], fixture[0..cut]);
        @memcpy(scratch[cut .. fixture.len - 1], fixture[cut + 1 ..]);
        _ = try analysis.parseSourceSummary(arena.allocator(), "del.zig", scratch[0 .. fixture.len - 1]);
        _ = arena.reset(.retain_capacity);
    }
}

test "source summary refuses to parse deeply nested source and keeps token evidence" {
    const allocator = std.testing.allocator;
    // 3000 levels overflow a Debug parser stack, 20000 a ReleaseSafe one.
    for ([_]usize{ 3000, 20_000, 100_000 }) |depth| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(allocator);
        try text.appendSlice(allocator, "const std = @import(\"std\");\npub fn before() void {}\nconst deep = ");
        try text.appendNTimes(allocator, '(', depth);
        try text.append(allocator, '1');
        try text.appendNTimes(allocator, ')', depth);
        try text.appendSlice(allocator, ";\nconst util = @import(\"util.zig\");\ntest \"after\" {}\n");

        const summary = try analysis.parseSourceSummary(allocator, "deep.zig", text.items);
        defer summary.deinit(allocator);
        try std.testing.expectEqual(analysis.ParseStatus.nesting_too_deep, summary.parse.status);
        try std.testing.expectEqualStrings("nesting_too_deep", analysis.parseStatusName(summary.parse.status));
        try std.testing.expect(summary.parse.partial_result);
        try std.testing.expect(!summary.parse.result_complete);
        try std.testing.expect(hasDeclaration(summary.declarations, "before"));
        try std.testing.expect(hasImport(summary.imports, "std", "std"));
        try std.testing.expect(hasImport(summary.imports, "util.zig", "util"));
        try std.testing.expect(hasTest(summary.tests, "after"));

        try std.testing.expectEqual(@as(usize, 1), try analysis.syntaxErrorCount(allocator, text.items));
    }
}

test "source summary of many declarations is not quadratic" {
    // 30000 imports, functions and tests. Looking up each node's line or
    // alias by rescanning from the start of the file took minutes at this
    // size; one pass takes well under a second.
    const allocator = std.testing.allocator;
    const count = 30_000;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    for (0..count) |index| {
        try text.print(allocator, "const m{d} = @import(\"m{d}.zig\");\npub fn f{d}() void {{}}\ntest \"t{d}\" {{}}\n", .{ index, index, index, index });
    }

    const summary = try analysis.parseSourceSummary(allocator, "many.zig", text.items);
    defer summary.deinit(allocator);
    try std.testing.expectEqual(analysis.ParseStatus.ok, summary.parse.status);
    try std.testing.expectEqual(@as(usize, count), summary.imports.len);
    try std.testing.expectEqual(@as(usize, count), summary.tests.len);
    try std.testing.expectEqual(@as(usize, 3 * count), summary.declarations.len);
    const last_import = summary.imports[count - 1];
    try std.testing.expectEqual(@as(usize, 3 * count - 2), last_import.line);
    try std.testing.expectEqualStrings("m29999.zig", last_import.import);
    try std.testing.expectEqualStrings("m29999", last_import.alias.?);
    try std.testing.expectEqual(@as(usize, 3 * count), summary.tests[count - 1].line);
    try std.testing.expectEqual(@as(usize, 3 * count - 1), summary.declarations[3 * count - 2].line);
}

/// Total bytes of every declaration signature and test declaration text.
fn evidenceTextBytes(summary: analysis.SourceSummary) usize {
    var total: usize = 0;
    for (summary.declarations) |declaration| total += declaration.signature.len;
    for (summary.tests) |item| total += item.declaration.len;
    return total;
}

test "declaration text of a source with a syntax error stays linear on one long line" {
    // One syntax error makes the whole file an error tree. Each declaration's
    // text used to run to the end of its line, so N declarations on one line
    // gave O(N^2) bytes (80 MB of signatures for a 40 KB line).
    const allocator = std.testing.allocator;
    const count = 4000;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    for (0..count) |_| try text.appendSlice(allocator, "const a=1;");
    for (0..count) |_| try text.appendSlice(allocator, "test{}");
    try text.appendSlice(allocator, "const = ;");

    const summary = try analysis.parseSourceSummary(allocator, "line.zig", text.items);
    defer summary.deinit(allocator);
    try std.testing.expectEqual(analysis.ParseStatus.syntax_errors, summary.parse.status);
    try std.testing.expect(summary.declarations.len >= 2 * count);
    try std.testing.expectEqual(@as(usize, count), summary.tests.len);
    try std.testing.expect(evidenceTextBytes(summary) <= 2 * text.items.len);
    try std.testing.expectEqualStrings("const a=1;", summary.declarations[0].signature);
    try std.testing.expectEqualStrings("test{}", summary.tests[0].declaration);
    for (summary.declarations) |declaration| try std.testing.expect(declaration.signature.len <= analysis.max_error_tree_text);
}

test "declaration text of an error tree stops at its own end or the byte cap" {
    const allocator = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    try text.appendSlice(allocator, "pub fn f() void { if (a) {} else {} } const x = .{}; const y = (1);\ntest \"a");
    // A long test name and a long run without `;` or `}` are cut at the cap,
    // never inside the multi-byte character.
    for (0..300) |_| try text.appendSlice(allocator, "\u{e9}");
    try text.appendSlice(allocator, "\" {}\nfn g() u8 ");
    for (0..300) |_| try text.appendSlice(allocator, "a.b ");
    try text.appendSlice(allocator, "\nconst = ;\n");

    const summary = try analysis.parseSourceSummary(allocator, "ends.zig", text.items);
    defer summary.deinit(allocator);
    try std.testing.expectEqual(analysis.ParseStatus.syntax_errors, summary.parse.status);
    var seen: usize = 0;
    for (summary.declarations) |declaration| {
        try std.testing.expect(declaration.signature.len <= analysis.max_error_tree_text);
        try std.testing.expect(std.unicode.utf8ValidateSlice(declaration.signature));
        const name = declaration.name orelse continue;
        if (std.mem.eql(u8, name, "f")) {
            try std.testing.expectEqualStrings("pub fn f() void { if (a) {} else {} }", declaration.signature);
            seen += 1;
        } else if (std.mem.eql(u8, name, "x")) {
            try std.testing.expectEqualStrings("const x = .{};", declaration.signature);
            seen += 1;
        } else if (std.mem.eql(u8, name, "y")) {
            try std.testing.expectEqualStrings("const y = (1);", declaration.signature);
            seen += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 3), seen);
    for (summary.tests) |item| {
        try std.testing.expect(item.declaration.len <= analysis.max_error_tree_text);
        try std.testing.expect(std.unicode.utf8ValidateSlice(item.declaration));
    }
}

test "token-scan test evidence of a too-deep source is bounded per test" {
    const allocator = std.testing.allocator;
    const count = 4000;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    for (0..count) |_| try text.appendSlice(allocator, "test{}");
    try text.appendSlice(allocator, "\nconst deep = ");
    try text.appendNTimes(allocator, '(', 3000);
    try text.appendSlice(allocator, ";\n");

    const summary = try analysis.parseSourceSummary(allocator, "deep_line.zig", text.items);
    defer summary.deinit(allocator);
    try std.testing.expectEqual(analysis.ParseStatus.nesting_too_deep, summary.parse.status);
    try std.testing.expectEqual(@as(usize, count), summary.tests.len);
    for (summary.tests) |item| try std.testing.expect(item.declaration.len <= analysis.max_error_tree_text);
}

test "extern and export lines are named after their declaration keyword" {
    try std.testing.expectEqualStrings("write", analysis.declName("extern \"c\" fn write(fd: c_int) isize;", "extern").?);
    try std.testing.expectEqualStrings("foo", analysis.declName("pub extern fn foo() void;", "extern").?);
    try std.testing.expectEqualStrings("errno", analysis.declName("extern threadlocal var errno: c_int;", "extern").?);
    try std.testing.expectEqualStrings("entry", analysis.declName("export fn entry() void {}", "export").?);
    try std.testing.expectEqualStrings("table", analysis.declName("export const table = [_]u8{};", "export").?);
    try std.testing.expectEqualStrings("c_api", analysis.declName("pub extern c_api", "extern").?);
    try std.testing.expectEqualStrings("main", analysis.declName("pub fn main() void {}", "fn").?);
}

test "import targets come from tokens, not from comments or string contents" {
    const source: [:0]const u8 =
        \\// Historical note: this file used to @import("ghost_comment.zig").
        \\/// Doc comments mention @import("ghost_doc.zig") too.
        \\const std = @import("std");
        \\const text =
        \\    \\const ghost = @import("ghost_multiline.zig");
        \\;
        \\const quoted = "@import(\"ghost_string.zig\")";
        \\const spaced = @import ( "spaced.zig" );
        \\const escaped = @import("dir\x2fescaped.zig");
        \\const dynamic = @import(name);
        \\
    ;
    var found: std.ArrayList([]const u8) = .empty;
    defer {
        for (found.items) |name| std.testing.allocator.free(name);
        found.deinit(std.testing.allocator);
    }
    var targets = analysis.ImportTargetIterator.init(source);
    while (targets.next()) |target| {
        const name = try analysis.importTargetName(std.testing.allocator, target);
        errdefer std.testing.allocator.free(name);
        try found.append(std.testing.allocator, name);
    }
    try std.testing.expectEqual(@as(usize, 3), found.items.len);
    try std.testing.expectEqualStrings("std", found.items[0]);
    try std.testing.expectEqualStrings("spaced.zig", found.items[1]);
    try std.testing.expectEqualStrings("dir/escaped.zig", found.items[2]);
}

test "parseSourceSummary frees partial toOwnedSlice results on allocation failure" {
    const source =
        \\const std = @import("std");
        \\pub fn foo() void {}
        \\test "basic" {}
        \\
    ;
    var fail_index: usize = 0;
    while (fail_index < 80) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        const allocator = failing.allocator();
        if (analysis.parseSourceSummary(allocator, "fixture.zig", source)) |result| {
            var owned = result;
            owned.deinit(allocator);
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }
}

// KCOV_EXCL_START
/// Test helper: returns whether declaration evidence contains a named declaration.
fn hasDeclaration(items: []const analysis.Declaration, name: []const u8) bool {
    for (items) |item| {
        if (item.name) |actual| if (std.mem.eql(u8, actual, name)) return true;
    }
    return false;
}

/// Test helper: returns whether import evidence contains the expected import and alias.
fn hasImport(items: []const analysis.Import, import_name: []const u8, alias: []const u8) bool {
    for (items) |item| {
        if (!std.mem.eql(u8, item.import, import_name)) continue;
        if (item.alias) |actual| if (std.mem.eql(u8, actual, alias)) return true;
    }
    return false;
}

/// Test helper: returns whether import evidence contains the expected import path.
fn hasImportValue(items: []const analysis.Import, value: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item.import, value)) return true;
    }
    return false;
}

/// Test helper: returns whether test evidence contains a named test declaration.
fn hasTest(items: []const analysis.TestDecl, name: []const u8) bool {
    for (items) |item| {
        if (item.name) |actual| if (std.mem.eql(u8, actual, name)) return true;
    }
    return false;
}
// KCOV_EXCL_STOP
