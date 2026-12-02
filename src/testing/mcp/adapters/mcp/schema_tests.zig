//! Pins the MCP JSON schema projection contract: input schemas must include
//! discovery hints and path annotations, enum schemas must emit enum arrays,
//! array fields must emit `items`, every input schema must close itself with
//! `additionalProperties: false`, and output schemas must project the
//! standard envelope shape with required fields, typed `items` for every
//! array property, and no `$schema` marker.

const std = @import("std");

const json_helpers = @import("../../../../adapters/mcp/server/json_helpers.zig");
const schema = @import("../../../../adapters/mcp/schema.zig");
const manifest = @import("../../../../manifest/mod.zig");
const tooling = @import("../../../../manifest/tooling.zig");

test "input schema includes discovery hints" {
    const s = try schema.buildInputSchema(std.testing.allocator, tooling.schema(&.{
        .{ "file", "string", true },
        .{ "apply", "boolean", false },
    }));
    defer deinitSchema(s);
    const file = s.object.get("properties").?.object.get("file").?.object;
    try std.testing.expectEqualStrings("Workspace-relative source file path.", file.get("description").?.string);
    try std.testing.expectEqualStrings("input_file", file.get("x-zigars-path-kind").?.string);
    const apply = s.object.get("properties").?.object.get("apply").?.object;
    try std.testing.expect(!apply.get("default").?.bool);
    try std.testing.expectEqualStrings("object", s.object.get("type").?.string);
    try std.testing.expectEqualStrings("file", s.object.get("required").?.array.items[0].string);
}

test "input schema closes itself with additionalProperties false" {
    // Argument validation rejects undeclared arguments (`unknown_argument`),
    // so the published schema must say so, including for empty schemas.
    const with_fields = try schema.buildInputSchema(std.testing.allocator, tooling.schema(&.{.{ "file", "string", true }}));
    defer deinitSchema(with_fields);
    try std.testing.expectEqual(false, with_fields.object.get("additionalProperties").?.bool);
    const empty = try schema.buildInputSchema(std.testing.allocator, tooling.schema(&.{}));
    defer deinitSchema(empty);
    try std.testing.expectEqual(false, empty.object.get("additionalProperties").?.bool);
    try std.testing.expectEqual(@as(usize, 0), empty.object.get("properties").?.object.count());
    try std.testing.expect(empty.object.get("required") == null);
}

test "every manifest tool publishes a closed input schema with typed arrays" {
    for (manifest.specs) |spec| {
        const s = try schema.buildInputSchema(std.testing.allocator, spec.input_schema);
        defer deinitSchema(s);
        errdefer std.debug.print("{s} input schema is incomplete\n", .{spec.name});
        try std.testing.expectEqual(false, s.object.get("additionalProperties").?.bool);
        var it = s.object.get("properties").?.object.iterator();
        while (it.next()) |entry| {
            const property = entry.value_ptr.object;
            try std.testing.expect(property.get("description").?.string.len > 0);
            if (std.mem.eql(u8, property.get("type").?.string, "array")) {
                try std.testing.expect(property.get("items") != null);
            } else {
                try std.testing.expect(property.get("items") == null);
            }
        }
    }
}

test "require_any groups project as anyOf required clauses" {
    const s = try schema.buildInputSchema(std.testing.allocator, manifest.find("zig_update_imports").?.input_schema);
    defer deinitSchema(s);
    const any_of = s.object.get("anyOf").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), any_of.len);
    try std.testing.expectEqualStrings("files", any_of[0].object.get("required").?.array.items[0].string);
    try std.testing.expectEqualStrings("file", any_of[1].object.get("required").?.array.items[0].string);
    const two = try schema.buildInputSchema(std.testing.allocator, tooling.withRequireAny(tooling.schema(&.{
        .{ "a", "string", false }, .{ "b", "string", false }, .{ "c", "string", false }, .{ "d", "string", false },
    }), &.{ &.{ "a", "b" }, &.{ "c", "d" } }));
    defer deinitSchema(two);
    const all_of = two.object.get("allOf").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), all_of.len);
    try std.testing.expectEqualStrings("d", all_of[1].object.get("anyOf").?.array.items[1].object.get("required").?.array.items[0].string);
}

test "array fields project their items schema" {
    const s = try schema.buildInputSchema(std.testing.allocator, tooling.schemaWithHints(&.{
        .{ "files", "array", false },
        .{ "edits", "array", true },
    }, &.{
        .{ .field_name = "files", .hint = .{ .description = "Files.", .items = tooling.string_items, .list_encoding = .separated_text } },
        .{ .field_name = "edits", .hint = .{ .description = "Edits.", .items = .{ .type = "object", .properties = &.{
            .{ .name = "file", .type = "string", .required = true, .description = "Target file." },
            .{ .name = "content", .type = "string", .required = true, .description = "Replacement text." },
        } }, .list_encoding = .json_text } },
    }));
    defer deinitSchema(s);
    const properties = s.object.get("properties").?.object;
    const files = properties.get("files").?.object;
    try std.testing.expectEqualStrings("array", files.get("type").?.string);
    try std.testing.expectEqualStrings("string", files.get("items").?.object.get("type").?.string);
    const edit_items = properties.get("edits").?.object.get("items").?.object;
    try std.testing.expectEqualStrings("object", edit_items.get("type").?.string);
    try std.testing.expectEqualStrings("string", edit_items.get("properties").?.object.get("content").?.object.get("type").?.string);
    try std.testing.expectEqual(@as(usize, 2), edit_items.get("required").?.array.items.len);
    // Object elements stay open: tool results with extra fields are accepted.
    try std.testing.expect(edit_items.get("additionalProperties") == null);
}

test "input schema builder releases partial schemas on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, buildAndReleaseInputSchema, .{});
}

/// Builds and frees an input schema exercising enums, defaults, and items.
fn buildAndReleaseInputSchema(allocator: std.mem.Allocator) !void {
    const value = try schema.buildInputSchema(allocator, tooling.schemaWithHints(&.{
        .{ "file", "string", true },
        .{ "mode", "string", false },
        .{ "edits", "array", false },
    }, &.{
        .{ .field_name = "mode", .hint = .{ .description = "Mode.", .enum_values = &.{ "quick", "full" } } },
        .{ .field_name = "edits", .hint = .{ .description = "Edits.", .items = .{ .type = "object", .properties = &.{
            .{ .name = "file", .type = "string", .required = true, .description = "Target file." },
        } } } },
    }));
    json_helpers.deinitBorrowedJsonContainers(allocator, value);
}

test "input schema includes enum hints" {
    const s = try schema.buildInputSchema(std.testing.allocator, tooling.schemaWithHints(&.{
        .{ "mode", "string", false },
    }, &.{
        .{ .field_name = "mode", .hint = .{ .description = "Mode.", .enum_values = &.{ "quick", "full" } } },
    }));
    defer deinitSchema(s);
    const mode = s.object.get("properties").?.object.get("mode").?.object;
    try std.testing.expectEqual(@as(usize, 2), mode.get("enum").?.array.items.len);
    try std.testing.expectEqualStrings("quick", mode.get("enum").?.array.items[0].string);
}

test "output schema projects shared envelope shapes" {
    const s = try schema.buildOutputSchema(std.testing.allocator, tooling.outputSchema(.artifact));
    defer deinitSchema(s);
    // Strict MCP clients (e.g. opencode) reject a top-level `$schema` keyword
    // inside outputSchema; it must not be projected.
    try std.testing.expect(s.object.get("$schema") == null);
    // Envelopes are shared bases that tools extend, so they stay open.
    try std.testing.expect(s.object.get("additionalProperties") == null);
    const props = s.object.get("properties").?.object;
    try std.testing.expectEqualStrings("object", s.object.get("type").?.string);
    try std.testing.expect(props.get("kind") != null);
    try std.testing.expect(props.get("resource_uri") != null);
    try std.testing.expectEqualStrings("kind", s.object.get("required").?.array.items[0].string);
    const omitted = props.get("omitted_sections").?.object;
    try std.testing.expectEqualStrings("array", omitted.get("type").?.string);
    try std.testing.expectEqualStrings("object", omitted.get("items").?.object.get("type").?.string);
}

test "analysis_result declares limitations as an array of strings" {
    // Regression: limitations used to be declared as a string while every
    // static-analysis result emitted an array, so SDK clients rejected them.
    const s = try schema.buildOutputSchema(std.testing.allocator, tooling.outputSchema(.analysis_result));
    defer deinitSchema(s);
    const limitations = s.object.get("properties").?.object.get("limitations").?.object;
    try std.testing.expectEqualStrings("array", limitations.get("type").?.string);
    try std.testing.expectEqualStrings("string", limitations.get("items").?.object.get("type").?.string);
}

test "analysis_result declares the parser/toolchain fields parser-backed results emit" {
    const s = try schema.buildOutputSchema(std.testing.allocator, tooling.outputSchema(.analysis_result));
    defer deinitSchema(s);
    const props = s.object.get("properties").?.object;
    try std.testing.expectEqualStrings("object", props.get("toolchain").?.object.get("type").?.string);
    try std.testing.expectEqualStrings("boolean", props.get("toolchain_mismatch").?.object.get("type").?.string);
    try std.testing.expectEqualStrings("object", props.get("syntax_crosscheck").?.object.get("type").?.string);
}

test "every output schema shape emits valid JSON Schema properties" {
    inline for (comptime std.enums.values(tooling.OutputSchemaShape)) |shape| {
        const s = try schema.buildOutputSchema(std.testing.allocator, tooling.outputSchema(shape));
        defer deinitSchema(s);
        try std.testing.expectEqualStrings("object", s.object.get("type").?.string);
        const props = s.object.get("properties").?.object;
        const fields = schema.outputFields(shape);
        try std.testing.expectEqual(fields.len, props.count());
        var it = props.iterator();
        while (it.next()) |entry| {
            const property = entry.value_ptr.object;
            const type_name = property.get("type").?.string;
            try std.testing.expect(isJsonSchemaType(type_name));
            try std.testing.expect(property.get("description").?.string.len > 0);
            if (std.mem.eql(u8, type_name, "array")) {
                const items = property.get("items") orelse return error.ArrayWithoutItems;
                try std.testing.expect(isJsonSchemaType(items.object.get("type").?.string));
            } else {
                try std.testing.expect(property.get("items") == null);
            }
        }
        const required = s.object.get("required").?.array.items;
        for (required) |name| try std.testing.expect(props.get(name.string) != null);
        try std.testing.expectEqualStrings("kind", required[0].string);

        // The projected schema must survive the JSON round trip tools/list uses.
        const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, s.object.get("properties").?, .{});
        defer std.testing.allocator.free(encoded);
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, encoded, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(fields.len, parsed.value.object.count());
    }
}

test "output schema builder releases partial schemas on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, buildAndReleaseAllOutputSchemas, .{});
}

/// Builds and frees every output shape; used to probe each allocation failure point.
fn buildAndReleaseAllOutputSchemas(allocator: std.mem.Allocator) !void {
    inline for (comptime std.enums.values(tooling.OutputSchemaShape)) |shape| {
        const s = try schema.buildOutputSchema(allocator, tooling.outputSchema(shape));
        json_helpers.deinitBorrowedJsonContainers(allocator, s);
    }
}

/// Returns true for the JSON Schema primitive type names.
fn isJsonSchemaType(name: []const u8) bool {
    const known = [_][]const u8{ "string", "boolean", "integer", "number", "array", "object", "null" };
    for (known) |candidate| if (std.mem.eql(u8, candidate, name)) return true;
    return false;
}

/// Releases a schema value built for a test with `std.testing.allocator`.
fn deinitSchema(s: std.json.Value) void {
    json_helpers.deinitBorrowedJsonContainers(std.testing.allocator, s);
}
