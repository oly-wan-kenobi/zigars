//! Pins the argument validation contract for the MCP adapter layer:
//! required/optional presence, type checking, enum values, integer bounds,
//! and the M1/M2 reachability invariant (advertised fields must be accepted;
//! removed or inapplicable fields must be rejected as unknown_argument).

const std = @import("std");

const args = @import("../../../../adapters/mcp/args.zig");
const manifest = @import("../../../../manifest/mod.zig");
const tooling = @import("../../../../manifest/tooling.zig");

test "finds schema fields" {
    const spec = manifest.find("zig_check").?;
    const field = args.findSchemaField(spec.input_schema, "file").?;
    try std.testing.expect(field[2]);
    try std.testing.expectEqualStrings("string", field[1]);
}

test "accepts empty argument object for no-argument tool" {
    const spec = manifest.find("zig_version").?;
    var obj = std.json.ObjectMap.empty;
    defer obj.deinit(std.testing.allocator);
    const result = try args.validateToolArgs(std.testing.allocator, spec, .{ .object = obj });
    try std.testing.expect(result == null);
}

test "accepts absent params for tools without required arguments" {
    const spec = manifest.find("zig_version").?;
    try std.testing.expect((try args.validateToolArgs(std.testing.allocator, spec, null)) == null);
}

test "rejects missing required argument when params are absent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const spec = manifest.find("zig_check").?;

    const result = (try args.validateToolArgs(arena.allocator(), spec, null)).?;
    const err = result.structuredContent.?.object;
    try std.testing.expectEqualStrings("missing_required_argument", err.get("code").?.string);
    try std.testing.expectEqualStrings("file", err.get("field").?.string);
}

test "rejects enum arguments outside schema hints" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const spec = manifest.find("zigars_context_pack").?;

    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "mode", .{ .string = "sideways" });
    const result = (try args.validateToolArgs(allocator, spec, .{ .object = obj })).?;
    const err = result.structuredContent.?.object;

    try std.testing.expectEqualStrings("argument_error", err.get("kind").?.string);
    try std.testing.expectEqualStrings("invalid_enum_value", err.get("code").?.string);
    try std.testing.expectEqualStrings("mode", err.get("field").?.string);
    try std.testing.expect(std.mem.indexOf(u8, err.get("expected").?.string, "standard") != null);
    try std.testing.expectEqualStrings("sideways", err.get("actual").?.string);
}

test "validates enum hints in tool context" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const context_spec = manifest.find("zigars_context_pack").?;
    const validate_spec = manifest.find("zigars_validate_patch").?;

    var context_obj = std.json.ObjectMap.empty;
    try context_obj.put(allocator, "mode", .{ .string = "quick" });
    const context_result = (try args.validateToolArgs(allocator, context_spec, .{ .object = context_obj })).?;
    const context_err = context_result.structuredContent.?.object;
    try std.testing.expectEqualStrings("invalid_enum_value", context_err.get("code").?.string);
    try std.testing.expect(std.mem.indexOf(u8, context_err.get("expected").?.string, "deep") != null);
    try std.testing.expect(std.mem.indexOf(u8, context_err.get("expected").?.string, "quick") == null);

    var validate_obj = std.json.ObjectMap.empty;
    try validate_obj.put(allocator, "mode", .{ .string = "quick" });
    try std.testing.expect((try args.validateToolArgs(allocator, validate_spec, .{ .object = validate_obj })) == null);

    var invalid_validate_obj = std.json.ObjectMap.empty;
    try invalid_validate_obj.put(allocator, "mode", .{ .string = "deep" });
    const validate_result = (try args.validateToolArgs(allocator, validate_spec, .{ .object = invalid_validate_obj })).?;
    const validate_err = validate_result.structuredContent.?.object;
    try std.testing.expectEqualStrings("invalid_enum_value", validate_err.get("code").?.string);
    try std.testing.expect(std.mem.indexOf(u8, validate_err.get("expected").?.string, "quick") != null);
    try std.testing.expect(std.mem.indexOf(u8, validate_err.get("expected").?.string, "deep") == null);
}

test "rejects integer arguments below schema minimum" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const spec = manifest.find("zig_std_search").?;

    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "query", .{ .string = "ArrayList" });
    try obj.put(allocator, "limit", .{ .integer = 0 });
    const result = (try args.validateToolArgs(allocator, spec, .{ .object = obj })).?;
    const err = result.structuredContent.?.object;

    try std.testing.expectEqualStrings("argument_error", err.get("kind").?.string);
    try std.testing.expectEqualStrings("below_minimum", err.get("code").?.string);
    try std.testing.expectEqualStrings("limit", err.get("field").?.string);
    try std.testing.expectEqualStrings("integer >= 1", err.get("expected").?.string);
    try std.testing.expectEqualStrings("0", err.get("actual").?.string);
}

/// Returns true when `tool` advertises `field` and a typed value for it is
/// accepted by central validation (i.e. the handler can actually receive it).
///
/// Some tools have other required fields; submitting only `field` can therefore
/// surface a `missing_required_argument` for a *different* field. That is fine —
/// it still proves `field` itself is not rejected as `unknown_argument`, which is
/// the exact reachability contract M1/M2 are about. The check fails only if the
/// field is missing from the schema or is rejected as unknown/invalid for itself.
fn advertisedArgAccepted(tool_name: []const u8, field: []const u8, value: std.json.Value) !bool {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const spec = manifest.find(tool_name).?;
    // The field must be registered in the schema, otherwise it is advertised
    // nowhere and a handler that reads it can never receive it.
    if (args.findSchemaField(spec.input_schema, field) == null) return false;
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, field, value);
    const result = (try args.validateToolArgs(allocator, spec, .{ .object = obj })) orelse return true;
    const err = result.structuredContent.?.object;
    const code = err.get("code").?.string;
    // A missing-required error for another field still proves `field` was accepted.
    if (std.mem.eql(u8, code, "missing_required_argument")) {
        const offending = err.get("field").?.string;
        return !std.mem.eql(u8, offending, field);
    }
    return false;
}

/// Returns true when passing `field` to `tool` is rejected as an unknown argument.
fn unknownArgRejected(tool_name: []const u8, field: []const u8, value: std.json.Value) !bool {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const spec = manifest.find(tool_name).?;
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, field, value);
    const result = (try args.validateToolArgs(allocator, spec, .{ .object = obj })) orelse return false;
    const err = result.structuredContent.?.object;
    return std.mem.eql(u8, err.get("code").?.string, "unknown_argument");
}

test "advertised timeout_ms is honored on backend-spawning static tools" {
    // M1: these handlers read timeout_ms; it must be reachable through the schema.
    const tools = [_][]const u8{
        "zig_zwanzig",
        "zig_zwanzig_rules",
        "zig_analysis_graphs",
        "zig_semantic_refs",
        "zig_semantic_callers",
        "zig_format",
    };
    for (tools) |tool_name| {
        try std.testing.expect(try advertisedArgAccepted(tool_name, "timeout_ms", .{ .integer = 1000 }));
    }
}

test "removed diagnostics wait_ms and timeout_ms are rejected as unknown" {
    // M2f: the diagnostics handler (zigDiagnostics)
    // reads only file + content, so these advertised-but-unread fields were removed
    // from the schemas and must now be rejected as unknown arguments.
    try std.testing.expect(try unknownArgRejected("zig_diagnostics", "wait_ms", .{ .integer = 500 }));
    try std.testing.expect(try unknownArgRejected("zig_diagnostics", "timeout_ms", .{ .integer = 1000 }));
}

test "zigars_profile_bootstrap no longer advertises a mode it ignores" {
    // The handler takes no arguments and always proposes the same profile shape,
    // so the advertised compact/standard/deep mode was removed from the schema.
    try std.testing.expectEqual(@as(usize, 0), manifest.find("zigars_profile_bootstrap").?.input_schema.fields.len);
    try std.testing.expect(try unknownArgRejected("zigars_profile_bootstrap", "mode", .{ .string = "deep" }));
}

test "advertised autodoc is honored on the docs query tool" {
    // docsQueryTool reads autodoc, so zig_docs_query must advertise it.
    try std.testing.expect(try advertisedArgAccepted("zig_docs_query", "autodoc", .{ .string = "[]" }));
}

test "advertised filter is honored on test-event tools and failure fusion" {
    // zigars_failure_fusion and zig_test_events read filter; both must advertise it.
    try std.testing.expect(try advertisedArgAccepted("zigars_failure_fusion", "filter", .{ .string = "MyTest" }));
    try std.testing.expect(try advertisedArgAccepted("zig_test_events", "filter", .{ .string = "MyTest" }));
}

test "advertised coverage cross-fields match the handler reads" {
    // zig_coverage advertises the union of its map/diff/budget operations; the
    // `mode` argument selects which fields the handler actually reads.
    try std.testing.expect(try advertisedArgAccepted("zig_coverage", "mode", .{ .string = "diff" }));
    try std.testing.expect(try advertisedArgAccepted("zig_coverage", "current", .{ .string = "{}" }));
    try std.testing.expect(try advertisedArgAccepted("zig_coverage", "baseline", .{ .string = "{}" }));
    try std.testing.expect(try advertisedArgAccepted("zig_coverage", "coverage", .{ .string = "{}" }));
    try std.testing.expect(try advertisedArgAccepted("zig_coverage", "min_line_rate_bp", .{ .integer = 8000 }));
    try std.testing.expect(try advertisedArgAccepted("zig_coverage", "changed_files", .{ .string = "src/main.zig" }));
}

test "advertised bench compare fields match the handler reads" {
    try std.testing.expect(try advertisedArgAccepted("zig_bench_compare", "current", .{ .string = "{}" }));
    try std.testing.expect(try advertisedArgAccepted("zig_bench_compare", "baseline", .{ .string = "{}" }));
    try std.testing.expect(try advertisedArgAccepted("zig_bench_compare", "threshold_pct", .{ .integer = 5 }));
}

test "advertised corpus is honored on the AFL fuzz tool" {
    // zig_afl_run reads corpus and target; both must be reachable.
    try std.testing.expect(try advertisedArgAccepted("zig_afl_run", "corpus", .{ .string = "corpus" }));
    try std.testing.expect(try advertisedArgAccepted("zig_afl_run", "target", .{ .string = "native" }));
}

test "removed and inapplicable arguments are rejected as unknown" {
    // M2: these arguments were advertised but never read; they must now be rejected.
    try std.testing.expect(try unknownArgRejected("zigars_context_pack", "include", .{ .string = "build" }));
    // zig_coverage advertises the map/diff/budget field union, so a field outside
    // that union (not any operation's input) must still be rejected.
    try std.testing.expect(try unknownArgRejected("zig_coverage", "bogus_field", .{ .string = "{}" }));
    try std.testing.expect(try unknownArgRejected("zig_bench_compare", "results", .{ .string = "{}" }));
    try std.testing.expect(try unknownArgRejected("zig_bench_compare", "limit", .{ .integer = 10 }));
    // libFuzzer takes its corpus inside the command; AFL-specific args are not advertised.
    try std.testing.expect(try unknownArgRejected("zig_libfuzzer_run", "corpus", .{ .string = "corpus" }));
    try std.testing.expect(try unknownArgRejected("zig_libfuzzer_run", "afl_path", .{ .string = "afl-fuzz" }));
    // zig_build_events has no test filter (a build is not test-filtered).
    try std.testing.expect(try unknownArgRejected("zig_build_events", "filter", .{ .string = "MyTest" }));
    // zig_rename / zig_code_action_preview are preview-only and never advertised apply.
    try std.testing.expect(try unknownArgRejected("zig_rename", "apply", .{ .bool = true }));
    try std.testing.expect(try unknownArgRejected("zig_code_action_preview", "apply", .{ .bool = true }));
}

test "rejects integer arguments above schema maximum" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const base = manifest.find("zig_check").?;
    const spec = manifest.ToolMeta{
        .id = base.id,
        .name = "bounded_tool",
        .title = "Bounded Tool",
        .description = "bounded fixture",
        .input_schema = tooling.schemaWithHints(&.{.{ "count", "integer", true }}, &.{
            .{ .field_name = "count", .hint = .{ .description = "Bounded count.", .minimum = 1, .maximum = 3 } },
        }),
        .output_schema = null,
        .read_only = true,
    };

    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "count", .{ .integer = 4 });
    const result = (try args.validateToolArgs(allocator, spec, .{ .object = obj })).?;
    const err = result.structuredContent.?.object;
    try std.testing.expectEqualStrings("above_maximum", err.get("code").?.string);
    try std.testing.expectEqualStrings("integer <= 3", err.get("expected").?.string);
    try std.testing.expectEqualStrings("4", err.get("actual").?.string);
}

/// Fixture spec with one array field per legacy list encoding plus a plain
/// array (no legacy string form), used by the array-argument tests below.
fn listFixtureSpec() manifest.ToolMeta {
    const base = manifest.find("zig_check").?;
    return .{
        .id = base.id,
        .name = "list_tool",
        .title = "List Tool",
        .description = "list fixture",
        .input_schema = tooling.schemaWithHints(&.{
            .{ "files", "array", false },
            .{ "edits", "array", false },
            .{ "tags", "array", false },
            .{ "goal", "string", false },
        }, &.{
            .{ .field_name = "files", .hint = .{ .description = "Files.", .items = tooling.string_items, .list_encoding = .separated_text } },
            .{ .field_name = "edits", .hint = .{ .description = "Edits.", .items = .{ .type = "object" }, .list_encoding = .json_text } },
            .{ .field_name = "tags", .hint = .{ .description = "Tags.", .items = tooling.string_items } },
        }),
        .output_schema = null,
        .read_only = true,
    };
}

test "array arguments accept arrays and the legacy string form only where declared" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const spec = listFixtureSpec();

    var files = std.json.Array.init(allocator);
    try files.append(.{ .string = "src/a.zig" });
    var edits = std.json.Array.init(allocator);
    var edit = std.json.ObjectMap.empty;
    try edit.put(allocator, "file", .{ .string = "src/a.zig" });
    try edits.append(.{ .object = edit });
    var as_arrays = std.json.ObjectMap.empty;
    try as_arrays.put(allocator, "files", .{ .array = files });
    try as_arrays.put(allocator, "edits", .{ .array = edits });
    try as_arrays.put(allocator, "tags", .{ .array = files });
    try std.testing.expect((try args.validateToolArgs(allocator, spec, .{ .object = as_arrays })) == null);

    // Legacy strings stay accepted for fields with a list encoding...
    var as_strings = std.json.ObjectMap.empty;
    try as_strings.put(allocator, "files", .{ .string = "src/a.zig, src/b.zig" });
    try as_strings.put(allocator, "edits", .{ .string = "[{\"file\":\"src/a.zig\",\"content\":\"\"}]" });
    try std.testing.expect((try args.validateToolArgs(allocator, spec, .{ .object = as_strings })) == null);

    // ...but not for a plain array field, and an object is never an array.
    var tag_string = std.json.ObjectMap.empty;
    try tag_string.put(allocator, "tags", .{ .string = "a b" });
    const tag_err = (try args.validateToolArgs(allocator, spec, .{ .object = tag_string })).?.structuredContent.?.object;
    try std.testing.expectEqualStrings("invalid_type", tag_err.get("code").?.string);
    try std.testing.expectEqualStrings("array", tag_err.get("expected").?.string);

    var edit_object = std.json.ObjectMap.empty;
    try edit_object.put(allocator, "edits", .{ .object = edit });
    const object_err = (try args.validateToolArgs(allocator, spec, .{ .object = edit_object })).?.structuredContent.?.object;
    try std.testing.expectEqualStrings("invalid_type", object_err.get("code").?.string);
}

test "array arguments reject elements of the wrong items type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const spec = listFixtureSpec();

    var files = std.json.Array.init(allocator);
    try files.append(.{ .string = "src/a.zig" });
    try files.append(.{ .integer = 7 });
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "files", .{ .array = files });
    const err = (try args.validateToolArgs(allocator, spec, .{ .object = obj })).?.structuredContent.?.object;
    try std.testing.expectEqualStrings("invalid_type", err.get("code").?.string);
    try std.testing.expectEqualStrings("files[1]", err.get("field").?.string);
    try std.testing.expectEqualStrings("string", err.get("expected").?.string);
    try std.testing.expectEqualStrings("integer", err.get("actual").?.string);
}

test "list normalization turns arrays into the legacy string each handler parses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const spec = listFixtureSpec();

    // No array argument: the caller's value is shared untouched.
    var plain = std.json.ObjectMap.empty;
    try plain.put(allocator, "goal", .{ .string = "fix" });
    try std.testing.expect((try args.normalizeListArgs(allocator, spec, .{ .object = plain })) == null);
    try std.testing.expect((try args.normalizeListArgs(allocator, spec, null)) == null);

    var files = std.json.Array.init(allocator);
    try files.append(.{ .string = "src/a.zig" });
    try files.append(.{ .string = "src/b.zig" });
    var edits = std.json.Array.init(allocator);
    var edit = std.json.ObjectMap.empty;
    try edit.put(allocator, "file", .{ .string = "src/a.zig" });
    try edit.put(allocator, "content", .{ .string = "const x = 1;\n" });
    try edits.append(.{ .object = edit });
    var tags = std.json.Array.init(allocator);
    try tags.append(.{ .string = "kept" });
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "files", .{ .array = files });
    try obj.put(allocator, "edits", .{ .array = edits });
    try obj.put(allocator, "tags", .{ .array = tags });
    try obj.put(allocator, "goal", .{ .string = "fix" });

    const normalized = (try args.normalizeListArgs(allocator, spec, .{ .object = obj })).?.object;
    try std.testing.expectEqualStrings("src/a.zig\nsrc/b.zig", normalized.get("files").?.string);
    try std.testing.expectEqualStrings("[{\"file\":\"src/a.zig\",\"content\":\"const x = 1;\\n\"}]", normalized.get("edits").?.string);
    // A field without a legacy string form keeps its array; others pass through.
    try std.testing.expect(normalized.get("tags").? == .array);
    try std.testing.expectEqualStrings("fix", normalized.get("goal").?.string);
    // The caller's object is not mutated.
    try std.testing.expect(obj.get("files").? == .array);
}

test "argument preparation validates, then normalizes list arguments" {
    // The shared pipeline the registry wrapper and zigars_tool_call both run.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const spec = listFixtureSpec();

    var files = std.json.Array.init(allocator);
    try files.append(.{ .string = "src/a.zig" });
    try files.append(.{ .string = "src/b.zig" });
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "files", .{ .array = files });
    switch (try args.prepareToolArgs(allocator, spec, .{ .object = obj })) {
        .rejected => return error.TestUnexpectedResult,
        .ready => |ready| try std.testing.expectEqualStrings("src/a.zig\nsrc/b.zig", ready.?.object.get("files").?.string),
    }

    // Absent arguments stay absent.
    switch (try args.prepareToolArgs(allocator, spec, null)) {
        .rejected => return error.TestUnexpectedResult,
        .ready => |ready| try std.testing.expect(ready == null),
    }

    // Invalid arguments are rejected before any rewrite.
    var bad_files = std.json.Array.init(allocator);
    try bad_files.append(.{ .integer = 7 });
    var bad = std.json.ObjectMap.empty;
    try bad.put(allocator, "files", .{ .array = bad_files });
    switch (try args.prepareToolArgs(allocator, spec, .{ .object = bad })) {
        .rejected => |result| {
            try std.testing.expect(result.is_error);
            try std.testing.expectEqualStrings("invalid_type", result.structuredContent.?.object.get("code").?.string);
        },
        .ready => return error.TestUnexpectedResult,
    }
}

test "handler-required arguments are declared required" {
    // Each handler refuses to run without these, so the schema must say so.
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "zig_symbolize", "addresses" },
        .{ "zig_symbolize", "path" },
        .{ "zig_lldb_backtrace", "binary" },
        .{ "zig_core_inspect", "core" },
        .{ "zigars_next_action", "goal" },
    };
    for (cases) |case| {
        const spec = manifest.find(case[0]).?;
        errdefer std.debug.print("{s}.{s} must be required\n", .{ case[0], case[1] });
        try std.testing.expect(args.findSchemaField(spec.input_schema, case[1]).?[2]);
    }
    // The shared debug schema stays optional for the planner.
    try std.testing.expect(!args.findSchemaField(manifest.find("zig_debug_plan").?.input_schema, "binary").?[2]);
}

test "require_any groups reject a call that supplies none of their fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const spec = manifest.find("zig_update_imports").?;

    var neither = std.json.ObjectMap.empty;
    try neither.put(allocator, "old_import", .{ .string = "a.zig" });
    try neither.put(allocator, "new_import", .{ .string = "b.zig" });
    const err = (try args.validateToolArgs(allocator, spec, .{ .object = neither })).?.structuredContent.?.object;
    try std.testing.expectEqualStrings("missing_required_argument", err.get("code").?.string);
    try std.testing.expectEqualStrings("files", err.get("field").?.string);
    try std.testing.expectEqualStrings("one of: files, file", err.get("expected").?.string);

    var with_file = try neither.clone(allocator);
    try with_file.put(allocator, "file", .{ .string = "src/main.zig" });
    try std.testing.expect((try args.validateToolArgs(allocator, spec, .{ .object = with_file })) == null);
    var with_files = try neither.clone(allocator);
    try with_files.put(allocator, "files", .{ .string = "src/main.zig" });
    try std.testing.expect((try args.validateToolArgs(allocator, spec, .{ .object = with_files })) == null);

    // Absent params report the same group.
    const absent = (try args.validateToolArgs(allocator, manifest.find("zig_samply_import").?, null)).?.structuredContent.?.object;
    try std.testing.expectEqualStrings("missing_required_argument", absent.get("code").?.string);
    try std.testing.expectEqualStrings("content", absent.get("field").?.string);
}

test "evidence tools that cannot run on {} say which fields they need (L19)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    // Each handler refuses `{}`; the schema used to declare nothing required.
    const cases = [_]struct { tool: []const u8, field: []const u8, expected: []const u8, enough: []const []const u8 }{
        .{ .tool = "zig_autodoc_ingest", .field = "content", .expected = "one of: content, path", .enough = &.{"path"} },
        .{ .tool = "zig_doc_example_check", .field = "content", .expected = "one of: content, path", .enough = &.{"content"} },
        .{ .tool = "zig_coverage_baseline", .field = "coverage", .expected = "one of: coverage, path, content", .enough = &.{"content"} },
        .{ .tool = "zig_coverage_merge", .field = "current", .expected = "one of: current, left", .enough = &.{ "left", "baseline" } },
    };
    for (cases) |case| {
        errdefer std.debug.print("tool: {s}\n", .{case.tool});
        const spec = manifest.find(case.tool).?;
        const refused = (try args.validateToolArgs(allocator, spec, .{ .object = std.json.ObjectMap.empty })).?.structuredContent.?.object;
        try std.testing.expectEqualStrings("missing_required_argument", refused.get("code").?.string);
        try std.testing.expectEqualStrings(case.field, refused.get("field").?.string);
        try std.testing.expectEqualStrings(case.expected, refused.get("expected").?.string);
        var enough = std.json.ObjectMap.empty;
        for (case.enough) |name| try enough.put(allocator, name, .{ .string = "x" });
        try std.testing.expect((try args.validateToolArgs(allocator, spec, .{ .object = enough })) == null);
    }
    // Merge needs both sides: the second group is checked as well.
    var one_side = std.json.ObjectMap.empty;
    try one_side.put(allocator, "current", .{ .string = "x" });
    const one_sided = (try args.validateToolArgs(allocator, manifest.find("zig_coverage_merge").?, .{ .object = one_side })).?.structuredContent.?.object;
    try std.testing.expectEqualStrings("baseline", one_sided.get("field").?.string);
}

test "zig_samply_import advertises only the fields its handler reads" {
    // It used to share the profiler capture schema and advertise command,
    // timeout, backend-path, address, port, seconds, and limit fields it ignored.
    for ([_][]const u8{ "command", "timeout_ms", "samply_path", "tracy_capture_path", "probe_backend", "address", "port", "seconds", "limit" }) |field| {
        try std.testing.expect(try unknownArgRejected("zig_samply_import", field, .{ .string = "x" }));
    }
    for ([_][]const u8{ "content", "path", "profile", "output" }) |field| {
        try std.testing.expect(try advertisedArgAccepted("zig_samply_import", field, .{ .string = "{}" }));
    }
}

test "list arguments are JSON arrays that still accept their string form" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const cases = [_]struct { []const u8, []const u8, tooling.ListEncoding }{
        .{ "zigars_patch_session_preview", "edits", .json_text },
        .{ "zigars_patch_session_apply", "expected_preimages", .json_text },
        .{ "zigars_validation_history", "history", .json_text },
        .{ "zig_lint_gate", "findings", .json_text },
        .{ "zig_lint_compare", "zlint_findings", .json_text },
        .{ "zig_static_fusion", "zwanzig_findings", .json_text },
        .{ "zig_update_imports", "files", .separated_text },
        .{ "zigars_impact", "symbols", .separated_text },
        .{ "zig_test_select", "files", .separated_text },
        .{ "zigars_validate_patch", "changed_files", .separated_text },
        .{ "zigars_next_action", "changed_files", .separated_text },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}.{s}\n", .{ case[0], case[1] });
        const spec = manifest.find(case[0]).?;
        const field = args.findSchemaField(spec.input_schema, case[1]).?;
        try std.testing.expectEqualStrings("array", field[1]);
        const hint = tooling.hintFor(spec.input_schema, field);
        try std.testing.expectEqual(case[2], hint.list_encoding.?);
        // Both the array and its string form pass validation of this field.
        try std.testing.expect(try advertisedArgAccepted(case[0], case[1], .{ .array = std.json.Array.init(allocator) }));
        try std.testing.expect(try advertisedArgAccepted(case[0], case[1], .{ .string = "[]" }));
    }
}

test "patch session revert takes no caller-supplied history" {
    // Revert trusts only the server-written history; a forged inline record
    // or another history file must not even reach the handler.
    for ([_][]const u8{ "history", "history_path" }) |field| {
        try std.testing.expect(try unknownArgRejected("zigars_patch_session_revert", field, .{ .string = "{}" }));
    }
    try std.testing.expect(try advertisedArgAccepted("zigars_patch_session_revert", "session_id", .{ .string = "session-0123" }));
}

test "real list arguments reach handlers in the string form they parse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var edit = std.json.ObjectMap.empty;
    try edit.put(allocator, "file", .{ .string = "src/main.zig" });
    try edit.put(allocator, "content", .{ .string = "pub fn main() void {}\n" });
    var edits = std.json.Array.init(allocator);
    try edits.append(.{ .object = edit });
    var preview = std.json.ObjectMap.empty;
    try preview.put(allocator, "edits", .{ .array = edits });
    const spec = manifest.find("zigars_patch_session_preview").?;
    try std.testing.expect((try args.validateToolArgs(allocator, spec, .{ .object = preview })) == null);
    const normalized = (try args.normalizeListArgs(allocator, spec, .{ .object = preview })).?;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, allocator, normalized.object.get("edits").?.string, .{});
    try std.testing.expectEqualStrings("src/main.zig", parsed.array.items[0].object.get("file").?.string);

    // An edit that is not an object is rejected before the handler runs.
    var bad_edits = std.json.Array.init(allocator);
    try bad_edits.append(.{ .string = "src/main.zig" });
    var bad = std.json.ObjectMap.empty;
    try bad.put(allocator, "edits", .{ .array = bad_edits });
    const err = (try args.validateToolArgs(allocator, spec, .{ .object = bad })).?.structuredContent.?.object;
    try std.testing.expectEqualStrings("edits[0]", err.get("field").?.string);

    var files = std.json.Array.init(allocator);
    try files.append(.{ .string = "src/a.zig" });
    try files.append(.{ .string = "src/b.zig" });
    var select = std.json.ObjectMap.empty;
    try select.put(allocator, "files", .{ .array = files });
    const select_spec = manifest.find("zig_test_select").?;
    const select_args = (try args.normalizeListArgs(allocator, select_spec, .{ .object = select })).?;
    try std.testing.expectEqualStrings("src/a.zig\nsrc/b.zig", select_args.object.get("files").?.string);
}

/// Validates a one-field call and returns the error code for that field, or
/// null when the field itself is accepted (a missing *other* required field
/// does not count against it).
fn singleArgCode(allocator: std.mem.Allocator, tool_name: []const u8, field: []const u8, value: std.json.Value) !?[]const u8 {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, field, value);
    const result = (try args.validateToolArgs(allocator, manifest.find(tool_name).?, .{ .object = obj })) orelse return null;
    const err = result.structuredContent.?.object;
    const code = err.get("code").?.string;
    if (std.mem.eql(u8, code, "missing_required_argument") and !std.mem.eql(u8, err.get("field").?.string, field)) return null;
    return code;
}

test "enumeration-like arguments reject values outside their set" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "zig_lint_profile", "profile", "strict" },
        .{ "zig_lint_gate", "profile", "advisory" },
        .{ "zig_semantic_query", "kind", "test" },
        .{ "zig_coverage", "format", "zigars-json" },
        .{ "zig_coverage_baseline", "format", "lcov" },
        .{ "zig_profile_regression", "backend", "tracy" },
        .{ "zigars_backend_install_plan", "manager", "mise" },
        .{ "zigars_agent_guide", "client", "hermes" },
        .{ "zigars_smoke_plan", "client", "hermes" },
        .{ "zigars_adoption_pack", "backend", "diff-folded" },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}.{s}\n", .{ case[0], case[1] });
        try std.testing.expect((try singleArgCode(allocator, case[0], case[1], .{ .string = case[2] })) == null);
        try std.testing.expectEqualStrings("invalid_enum_value", (try singleArgCode(allocator, case[0], case[1], .{ .string = "bogus" })).?);
    }
    // Older spellings stay accepted without being advertised.
    try std.testing.expect((try singleArgCode(allocator, "zigars_backend_verify", "backend", .{ .string = "diff_folded" })) == null);
    try std.testing.expect((try singleArgCode(allocator, "zig_coverage", "format", .{ .string = "json" })) == null);
    const spec = manifest.find("zigars_backend_verify").?;
    const hint = tooling.hintFor(spec.input_schema, args.findSchemaField(spec.input_schema, "backend").?);
    for (hint.enum_values) |value| try std.testing.expect(!std.mem.eql(u8, value, "diff_folded"));
}

test "bounded integer arguments reject out-of-range values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const cases = [_]struct { []const u8, []const u8, i64, []const u8 }{
        .{ "zig_tracy_capture", "port", 0, "below_minimum" },
        .{ "zig_tracy_capture", "port", 65536, "above_maximum" },
        .{ "zig_tracy_capture", "seconds", 3601, "above_maximum" },
        .{ "zigars_artifact_read", "max_bytes", 4 * 1024 * 1024 + 1, "above_maximum" },
        .{ "zig_std_search", "limit", tooling.max_result_limit + 1, "above_maximum" },
        .{ "zig_bench_compare", "threshold_pct", -1, "below_minimum" },
        .{ "zig_lint_gate", "max_warnings", -1, "below_minimum" },
        .{ "zig_code_action_preview", "action_index", -1, "below_minimum" },
        .{ "zig_zon_dep_sync", "expected_preimage_bytes", -1, "below_minimum" },
        .{ "zig_coverage", "min_line_rate_bp", 10_001, "above_maximum" },
        .{ "zig_build", "timeout_ms", 3_600_001, "above_maximum" },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}.{s}={d}\n", .{ case[0], case[1], case[2] });
        try std.testing.expectEqualStrings(case[3], (try singleArgCode(allocator, case[0], case[1], .{ .integer = case[2] })).?);
    }
}

/// Fixture spec whose array fields carry the object item schemas real tools
/// publish for `edits` and `expected_preimages`.
fn itemFixtureSpec() manifest.ToolMeta {
    const base = manifest.find("zig_check").?;
    return .{
        .id = base.id,
        .name = "item_tool",
        .title = "Item Tool",
        .description = "item fixture",
        .input_schema = tooling.schemaWithHints(&.{
            .{ "edits", "array", false },
            .{ "expected_preimages", "array", false },
        }, &.{
            .{ .field_name = "edits", .hint = .{ .description = "Edits.", .items = tooling.edit_items, .list_encoding = .json_text } },
            .{ .field_name = "expected_preimages", .hint = .{ .description = "Preimages.", .items = tooling.preimage_items, .list_encoding = .json_text } },
        }),
        .output_schema = null,
        .read_only = true,
    };
}

/// Validates `arguments_json` against `spec` and returns the error object, or
/// null when the arguments are accepted.
fn itemArgsError(allocator: std.mem.Allocator, spec: manifest.ToolMeta, arguments_json: []const u8) !?std.json.ObjectMap {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, allocator, arguments_json, .{});
    const rejected = (try args.validateToolArgs(allocator, spec, value)) orelse return null;
    try std.testing.expect(rejected.is_error);
    return rejected.structuredContent.?.object;
}

test "array items must carry their required properties with the declared types (F11)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const spec = itemFixtureSpec();

    const Case = struct { arguments: []const u8, code: []const u8, field: []const u8, expected: []const u8, actual: []const u8 };
    const rejected = [_]Case{
        // The two shapes that used to reach the handler and come back as
        // `unexpected_tool_handler_error`.
        .{ .arguments = "{\"edits\":[{}]}", .code = "missing_required_argument", .field = "edits[0].content", .expected = "string", .actual = "missing" },
        .{ .arguments = "{\"edits\":[{\"file\":\"a.zig\",\"content\":\"\"},{\"a\":1}]}", .code = "missing_required_argument", .field = "edits[1].content", .expected = "string", .actual = "missing" },
        .{ .arguments = "{\"edits\":[{\"content\":7}]}", .code = "invalid_type", .field = "edits[0].content", .expected = "string", .actual = "integer" },
        .{ .arguments = "{\"edits\":[{\"content\":null}]}", .code = "invalid_type", .field = "edits[0].content", .expected = "string", .actual = "null" },
        .{ .arguments = "{\"edits\":[{\"file\":7,\"content\":\"\"}]}", .code = "invalid_type", .field = "edits[0].file", .expected = "string", .actual = "integer" },
        .{ .arguments = "{\"expected_preimages\":[{\"exists\":true}]}", .code = "missing_required_argument", .field = "expected_preimages[0].file", .expected = "string", .actual = "missing" },
        .{ .arguments = "{\"expected_preimages\":[{\"file\":\"a.zig\",\"bytes\":\"3\"}]}", .code = "invalid_type", .field = "expected_preimages[0].bytes", .expected = "integer", .actual = "string" },
    };
    for (rejected) |case| {
        errdefer std.debug.print("arguments: {s}\n", .{case.arguments});
        const err = (try itemArgsError(allocator, spec, case.arguments)).?;
        try std.testing.expectEqualStrings("argument_error", err.get("kind").?.string);
        try std.testing.expectEqualStrings(case.code, err.get("code").?.string);
        try std.testing.expectEqualStrings(case.field, err.get("field").?.string);
        try std.testing.expectEqualStrings(case.expected, err.get("expected").?.string);
        try std.testing.expectEqualStrings(case.actual, err.get("actual").?.string);
    }

    const accepted = [_][]const u8{
        "{\"edits\":[]}",
        "{\"edits\":[{\"file\":\"a.zig\",\"content\":\"const x = 1;\\n\"}]}",
        // An optional property set to null is absent; unlisted properties pass.
        "{\"edits\":[{\"file\":null,\"content\":\"\",\"path\":\"a.zig\"}]}",
        "{\"expected_preimages\":[{\"file\":\"a.zig\",\"exists\":true,\"bytes\":3,\"sha256\":\"ab\"},{\"file\":\"b.zig\",\"sha256\":null}]}",
    };
    for (accepted) |arguments| {
        errdefer std.debug.print("arguments: {s}\n", .{arguments});
        try std.testing.expect((try itemArgsError(allocator, spec, arguments)) == null);
    }

    // The registered patch-session tools publish the same item schema, so
    // the reported call is refused by name, before its handler runs.
    for ([_][]const u8{ "zigars_patch_session_create", "zigars_patch_session_preview", "zigars_patch_session_validate", "zigars_patch_session_apply" }) |tool_name| {
        errdefer std.debug.print("tool: {s}\n", .{tool_name});
        const tool_spec = manifest.find(tool_name).?;
        if (args.findSchemaField(tool_spec.input_schema, "edits") == null) continue;
        const err = (try itemArgsError(allocator, tool_spec, "{\"edits\":[{},{\"a\":1}]}")).?;
        try std.testing.expectEqualStrings("edits[0].content", err.get("field").?.string);
    }
}

/// `levels` arrays nested inside each other around the integer 1.
fn nestedArrayValue(allocator: std.mem.Allocator, levels: usize) !std.json.Value {
    var value: std.json.Value = .{ .integer = 1 };
    for (0..levels) |_| {
        var array = std.json.Array.init(allocator);
        try array.append(value);
        value = .{ .array = array };
    }
    return value;
}

test "arguments nested past the depth limit are refused before anything walks them (B3)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const spec = itemFixtureSpec();

    // `{"edits":[{"content":"","extra":<nested arrays>}]}`: the arguments
    // object, the edits array, and the edit object are three levels.
    const outer_levels = 3;
    const buildArguments = struct {
        fn call(gpa: std.mem.Allocator, nested_levels: usize) !std.json.Value {
            var edit = std.json.ObjectMap.empty;
            try edit.put(gpa, "content", .{ .string = "" });
            try edit.put(gpa, "extra", try nestedArrayValue(gpa, nested_levels));
            var edits = std.json.Array.init(gpa);
            try edits.append(.{ .object = edit });
            var arguments = std.json.ObjectMap.empty;
            try arguments.put(gpa, "edits", .{ .array = edits });
            return .{ .object = arguments };
        }
    }.call;

    // At the limit the call is prepared as before: the array becomes the
    // JSON text the handler parses.
    switch (try args.prepareToolArgs(allocator, spec, try buildArguments(allocator, args.max_argument_depth - outer_levels))) {
        .rejected => return error.TestUnexpectedResult,
        .ready => |ready| try std.testing.expect(ready.?.object.get("edits").? == .string),
    }

    // One level more, 300 levels (past the 256 std's JSON writer asserts on),
    // and a depth that would overflow the stack of an unbounded walk.
    for ([_]usize{ args.max_argument_depth - outer_levels + 1, 300, 200_000 }) |nested_levels| {
        errdefer std.debug.print("nested levels: {d}\n", .{nested_levels});
        switch (try args.prepareToolArgs(allocator, spec, try buildArguments(allocator, nested_levels))) {
            .rejected => |result| {
                try std.testing.expect(result.is_error);
                const err = result.structuredContent.?.object;
                try std.testing.expectEqualStrings("argument_error", err.get("kind").?.string);
                try std.testing.expectEqualStrings("arguments_too_deep", err.get("code").?.string);
            },
            .ready => return error.TestUnexpectedResult,
        }
    }
}
