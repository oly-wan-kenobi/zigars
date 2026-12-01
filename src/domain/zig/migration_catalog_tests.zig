//! Tests for the release migration tables: rule matching on masked source
//! lines, the `**` repetition operator detector, and default selection.
const std = @import("std");
const migration_catalog = @import("migration_catalog.zig");

/// Collects matches for one line; the caller frees them with `freeMatches`.
fn matchesFor(allocator: std.mem.Allocator, migration: migration_catalog.Migration, line: []const u8) !std.ArrayList(migration_catalog.LineMatch) {
    var out: std.ArrayList(migration_catalog.LineMatch) = .empty;
    errdefer out.deinit(allocator);
    try migration_catalog.matchLine(allocator, migration.rules(), line, &out);
    return out;
}

fn freeMatches(allocator: std.mem.Allocator, matches: *std.ArrayList(migration_catalog.LineMatch)) void {
    for (matches.items) |match| match.deinit(allocator);
    matches.deinit(allocator);
}

fn expectSingle(line: []const u8, rule_id: []const u8) !migration_catalog.LineMatch {
    const allocator = std.testing.allocator;
    var matches = try matchesFor(allocator, .@"0.16-0.17", line);
    defer freeMatches(allocator, &matches);
    if (matches.items.len != 1) {
        std.debug.print("expected one match for `{s}`, got {d}\n", .{ line, matches.items.len });
        return error.TestExpectedEqual;
    }
    try std.testing.expectEqualStrings(rule_id, matches.items[0].rule.id);
    var copy = matches.items[0];
    copy.owns_replacement = false;
    return copy;
}

fn expectNone(migration: migration_catalog.Migration, line: []const u8) !void {
    const allocator = std.testing.allocator;
    var matches = try matchesFor(allocator, migration, line);
    defer freeMatches(allocator, &matches);
    if (matches.items.len != 0) {
        std.debug.print("expected no match for `{s}`, got {s}\n", .{ line, matches.items[0].rule.id });
        return error.TestExpectedEqual;
    }
}

test "repetition operator becomes a concrete @splat for one-element array literals" {
    const allocator = std.testing.allocator;
    var matches = try matchesFor(allocator, .@"0.16-0.17", "pub const zeros = [_]u8{0} ** 4;");
    defer freeMatches(allocator, &matches);
    try std.testing.expectEqual(@as(usize, 1), matches.items.len);
    const match = matches.items[0];
    try std.testing.expectEqualStrings("repetition_operator", match.rule.id);
    try std.testing.expectEqual(@as(usize, 28), match.column);
    try std.testing.expectEqualStrings("@as([4]u8, @splat(0))", match.replacement);
    try std.testing.expectEqual(migration_catalog.Confidence.likely, match.confidence);
    try std.testing.expect(match.owns_replacement);
}

test "repetition operator distinguishes strings, multi-element arrays, and other operands" {
    const string = try expectSingle("const s = \"ab\" ** 3;", "repetition_operator");
    try std.testing.expectEqual(migration_catalog.Confidence.manual_review, string.confidence);
    try std.testing.expect(std.mem.indexOf(u8, string.replacement, "string") != null);

    const multi = try expectSingle("const a = [_]u8{ 1, 2 } ** n;", "repetition_operator");
    try std.testing.expectEqual(migration_catalog.Confidence.manual_review, multi.confidence);

    const trailing = try expectSingle("const a = [_]u8{ 7, } ** 2;", "repetition_operator");
    try std.testing.expectEqual(migration_catalog.Confidence.likely, trailing.confidence);

    const anonymous = try expectSingle("const a: [3]u8 = .{1} ** 3;", "repetition_operator");
    try std.testing.expectEqual(migration_catalog.Confidence.likely, anonymous.confidence);
    try std.testing.expect(std.mem.indexOf(u8, anonymous.replacement, "@splat(value)") != null);

    const other = try expectSingle("const b = base ** 2;", "repetition_operator");
    try std.testing.expectEqual(migration_catalog.Confidence.manual_review, other.confidence);

    _ = try expectSingle("const d = ptr.* ** 2;", "repetition_operator");
    _ = try expectSingle("const e = [_]u8{0}**4;", "repetition_operator");
}

test "pointer-to-pointer types, comments, and strings are not repetition sites" {
    try expectNone(.@"0.16-0.17", "fn f(p: **u8) void {}");
    try expectNone(.@"0.16-0.17", "fn g() **u8 {");
    try expectNone(.@"0.16-0.17", "const T = []**u8;");
    try expectNone(.@"0.16-0.17", "const T = [*]**const u8;");
    try expectNone(.@"0.16-0.17", "const U = ?**u8;");
    try expectNone(.@"0.16-0.17", "// [_]u8{0} ** 4");
    try expectNone(.@"0.16-0.17", "const msg = \"[_]u8{0} ** 4\";");
    try expectNone(.@"0.16-0.17", "    \\\\ **bold** text ** 4");
    try expectNone(.@"0.16-0.17", "const c = '*';");
    try expectNone(.@"0.16-0.17", "/// a ** b in a doc comment");
}

test "renamed builtins, reflection, allocator, Ast, and build rules match" {
    const int_from_enum = try expectSingle("    const n = @intFromEnum(tag);", "int_from_enum");
    try std.testing.expectEqualStrings("@backingInt(", int_from_enum.replacement);
    try std.testing.expect(int_from_enum.rule.fmt_auto_migrates);
    try std.testing.expectEqual(@as(usize, 15), int_from_enum.column);

    const enum_from_int = try expectSingle("return @enumFromInt(raw);", "enum_from_int");
    try std.testing.expectEqualStrings("@fromBackingInt(@intCast(x))", enum_from_int.replacement);

    _ = try expectSingle("inline for (std.meta.fields(T)) |f| {}", "std_meta_fields");
    _ = try expectSingle("for (@typeInfo(T).@\"struct\".fields) |f| {}", "type_info_fields");
    _ = try expectSingle("const decls = @typeInfo(T).@\"opaque\".decls;", "type_info_decls");
    _ = try expectSingle("inline for (std.meta.declarations(T)) |decl| {}", "std_meta_declarations");
    _ = try expectSingle("const params = @typeInfo(F).@\"fn\".params;", "fn_type_info_params");
    _ = try expectSingle("const F = std.lang.Type.StructField;", "removed_type_info_types");
    _ = try expectSingle("const z = try allocator.dupeZ(u8, name);", "allocator_dupe_z");
    _ = try expectSingle("var tree = try std.zig.Ast.parse(gpa, source, .zig);", "ast_parse_mode");
    _ = try expectSingle("    if (b.args) |args| run_cmd.addArgs(args);", "build_args_passthru");
    _ = try expectSingle("const c = @cImport(@cInclude(\"stdio.h\"));", "c_import");
    _ = try expectSingle("const Mode = std.builtin.OptimizeMode;", "std_builtin_namespace");
}

test "already-migrated and look-alike code does not match" {
    try expectNone(.@"0.16-0.17", "var tree = try std.zig.Ast.parse(gpa, source, .{ .mode = .zig });");
    try expectNone(.@"0.16-0.17", "const A = std.lang.Type.Fn.ParamAttributes;");
    try expectNone(.@"0.16-0.17", "const n = @backingInt(tag);");
    try expectNone(.@"0.16-0.17", "const names = std.meta.fieldNames(T);");
    try expectNone(.@"0.16-0.17", "const x = mb.argsList;");
    try expectNone(.@"0.16-0.17", "const s = \"@intFromEnum(x)\";");
    try expectNone(.@"0.16-0.17", "run.addPassthruArgs();");
    try expectNone(.@"0.15-0.16", "// std.io.AnyWriter");
    try expectNone(.@"0.15-0.16", "const msg = \"std.io.AnyReader\";");
}

test "command-line flag rules see string literals but not comments" {
    const lib_dir = try expectSingle("    const argv = &.{ \"zig\", \"build\", \"--zig-lib-dir\", lib };", "zig_lib_dir_flag");
    try std.testing.expectEqualStrings("--zig-lib=<path> (or the ZIG_LIB_DIR environment variable)", lib_dir.replacement);
    _ = try expectSingle("    \\\\zig build --global-cache-dir /tmp/cache", "global_cache_dir_flag");
    _ = try expectSingle("cmd.addArgs(&.{ \"--build-runner\", path });", "build_runner_flag");
    try expectNone(.@"0.16-0.17", "// zig build --zig-lib-dir is gone");
}

test "one line can hit several rules, each once" {
    const allocator = std.testing.allocator;
    var matches = try matchesFor(allocator, .@"0.16-0.17", "const v = @intFromEnum(a) + @intFromEnum(b) + @as(u8, @enumFromInt(c));");
    defer freeMatches(allocator, &matches);
    try std.testing.expectEqual(@as(usize, 2), matches.items.len);
    try std.testing.expectEqualStrings("int_from_enum", matches.items[0].rule.id);
    try std.testing.expectEqualStrings("enum_from_int", matches.items[1].rule.id);
}

test "the 0.15 to 0.16 table keeps its std.io mappings" {
    const allocator = std.testing.allocator;
    var matches = try matchesFor(allocator, .@"0.15-0.16", "const Writer = std.io.AnyWriter;");
    defer freeMatches(allocator, &matches);
    try std.testing.expectEqual(@as(usize, 1), matches.items.len);
    try std.testing.expectEqualStrings("std.Io.Writer", matches.items[0].replacement);
    try std.testing.expectEqual(migration_catalog.Confidence.exact, matches.items[0].confidence);
    try expectNone(.@"0.15-0.16", "pub const zeros = [_]u8{0} ** 4;");
}

test "every rule carries a pattern, replacement, confidence, and verification command" {
    for ([_]migration_catalog.Migration{ .@"0.15-0.16", .@"0.16-0.17" }) |migration| {
        for (migration.rules(), 0..) |rule, index| {
            try std.testing.expect(rule.id.len > 0 and rule.pattern.len > 0 and rule.replacement.len > 0 and rule.note.len > 0);
            try std.testing.expect(std.mem.startsWith(u8, rule.verify_with, "zig "));
            for (migration.rules()[0..index]) |previous| try std.testing.expect(!std.mem.eql(u8, previous.id, rule.id));
        }
    }
    try std.testing.expectEqual(@as(usize, 17), migration_catalog.rules_0_16_0_17.len);
    const command = try migration_catalog.verificationCommand(std.testing.allocator, migration_catalog.rules_0_16_0_17[0], "src/legacy.zig");
    defer std.testing.allocator.free(command);
    try std.testing.expectEqualStrings("zig ast-check src/legacy.zig", command);
}

test "verification commands quote file names from the checkout" {
    const ast_check = migration_catalog.rules_0_16_0_17[0];
    try std.testing.expect(std.mem.indexOf(u8, ast_check.verify_with, "{file}") != null);
    const cases = [_]struct { file: []const u8, expected: []const u8 }{
        .{ .file = "x$(touch pwned).zig", .expected = "'x$(touch pwned).zig'" },
        .{ .file = "src/my file.zig", .expected = "'src/my file.zig'" },
        .{ .file = "it's.zig", .expected = "'it'\\''s.zig'" },
        .{ .file = "a b/it's $(id)`x`;y.zig", .expected = "'a b/it'\\''s $(id)`x`;y.zig'" },
        .{ .file = "-femit-bin=x.zig", .expected = "./-femit-bin=x.zig" },
    };
    for (cases) |case| {
        const command = try migration_catalog.verificationCommand(std.testing.allocator, ast_check, case.file);
        defer std.testing.allocator.free(command);
        const prefix = ast_check.verify_with[0..std.mem.indexOf(u8, ast_check.verify_with, "{file}").?];
        try std.testing.expect(std.mem.startsWith(u8, command, prefix));
        try std.testing.expectEqualStrings(case.expected, command[prefix.len..]);
    }
}

test "default migration ends at the project's release" {
    try std.testing.expectEqual(migration_catalog.Migration.@"0.16-0.17", migration_catalog.defaultFor("0.17.1").migration);
    try std.testing.expectEqualStrings("project_toolchain", migration_catalog.defaultFor("0.17.1").reason);
    try std.testing.expectEqual(migration_catalog.Migration.@"0.15-0.16", migration_catalog.defaultFor("0.16.0").migration);
    try std.testing.expectEqual(migration_catalog.Migration.@"0.15-0.16", migration_catalog.defaultFor("0.14.1").migration);
    try std.testing.expectEqualStrings("nearest_to_project_toolchain", migration_catalog.defaultFor("0.14.1").reason);
    try std.testing.expectEqual(migration_catalog.Migration.@"0.16-0.17", migration_catalog.defaultFor("0.18.0").migration);
    try std.testing.expectEqualStrings("project_version_unknown", migration_catalog.defaultFor(null).reason);
    try std.testing.expectEqual(migration_catalog.Migration.@"0.16-0.17", migration_catalog.defaultFor("garbage").migration);

    try std.testing.expectEqual(migration_catalog.Migration.@"0.16-0.17", migration_catalog.Migration.parse(" 0.16-0.17 ").?);
    try std.testing.expect(migration_catalog.Migration.parse("0.17-0.18") == null);
    try std.testing.expectEqualStrings("0.16", migration_catalog.Migration.@"0.16-0.17".fromVersion());
    try std.testing.expectEqualStrings("0.17", migration_catalog.Migration.@"0.16-0.17".toVersion());
    try std.testing.expectEqual(@as(usize, 2), migration_catalog.migrationNotes(.@"0.16-0.17").len);
    for (migration_catalog.migration_names) |name| try std.testing.expect(migration_catalog.Migration.parse(name) != null);
}

test "matchLine frees synthesized replacements when appending fails" {
    var fail_index: usize = 0;
    while (fail_index < 16) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        const allocator = failing.allocator();
        var out: std.ArrayList(migration_catalog.LineMatch) = .empty;
        defer freeMatches(allocator, &out);
        migration_catalog.matchLine(allocator, migration_catalog.Migration.@"0.16-0.17".rules(), "const z = [_]u8{0} ** 4; const n = @intFromEnum(e);", &out) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(@as(usize, 0), out.items.len);
        };
    }
}
