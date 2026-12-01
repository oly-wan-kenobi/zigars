//! Pins the MCP JSON schema projection contract: input schemas must include
//! discovery hints and path annotations, enum schemas must emit enum arrays,
//! and output schemas must project the standard envelope shape with required
//! fields, typed `items` for every array property, and no `$schema` marker.

const std = @import("std");
const mcp = @import("mcp");

const json_helpers = @import("../../../../adapters/mcp/server/json_helpers.zig");
const schema = @import("../../../../adapters/mcp/schema.zig");
const tooling = @import("../../../../manifest/tooling.zig");

test "input schema includes discovery hints" {
    var s = try schema.buildInputSchema(std.testing.allocator, tooling.schema(&.{
        .{ "file", "string", true },
        .{ "apply", "boolean", false },
    }));
    defer deinitInputSchema(&s);
    const file = s.properties.?.object.get("file").?.object;
    try std.testing.expectEqualStrings("Workspace-relative source file path.", file.get("description").?.string);
    try std.testing.expectEqualStrings("input_file", file.get("x-zigars-path-kind").?.string);
    const apply = s.properties.?.object.get("apply").?.object;
    try std.testing.expect(!apply.get("default").?.bool);
}

test "input schema includes enum hints" {
    var s = try schema.buildInputSchema(std.testing.allocator, tooling.schemaWithHints(&.{
        .{ "mode", "string", false },
    }, &.{
        .{ .field_name = "mode", .hint = .{ .description = "Mode.", .enum_values = &.{ "quick", "full" } } },
    }));
    defer deinitInputSchema(&s);
    const mode = s.properties.?.object.get("mode").?.object;
    try std.testing.expectEqual(@as(usize, 2), mode.get("enum").?.array.items.len);
    try std.testing.expectEqualStrings("quick", mode.get("enum").?.array.items[0].string);
}

test "output schema projects shared envelope shapes" {
    var s = try schema.buildOutputSchema(std.testing.allocator, tooling.outputSchema(.artifact));
    defer deinitOutputSchema(&s);
    // Strict MCP clients (e.g. opencode) reject a top-level `$schema` keyword
    // inside outputSchema; it must not be projected.
    try std.testing.expect(s.@"$schema" == null);
    const props = s.properties.?.object;
    try std.testing.expectEqualStrings("object", s.type);
    try std.testing.expect(props.get("kind") != null);
    try std.testing.expect(props.get("resource_uri") != null);
    try std.testing.expectEqualStrings("kind", s.required.?[0]);
    const omitted = props.get("omitted_sections").?.object;
    try std.testing.expectEqualStrings("array", omitted.get("type").?.string);
    try std.testing.expectEqualStrings("object", omitted.get("items").?.object.get("type").?.string);
}

test "analysis_result declares limitations as an array of strings" {
    // Regression: limitations used to be declared as a string while every
    // static-analysis result emitted an array, so SDK clients rejected them.
    var s = try schema.buildOutputSchema(std.testing.allocator, tooling.outputSchema(.analysis_result));
    defer deinitOutputSchema(&s);
    const limitations = s.properties.?.object.get("limitations").?.object;
    try std.testing.expectEqualStrings("array", limitations.get("type").?.string);
    try std.testing.expectEqualStrings("string", limitations.get("items").?.object.get("type").?.string);
}

test "analysis_result declares the parser/toolchain fields parser-backed results emit" {
    var s = try schema.buildOutputSchema(std.testing.allocator, tooling.outputSchema(.analysis_result));
    defer deinitOutputSchema(&s);
    const props = s.properties.?.object;
    try std.testing.expectEqualStrings("object", props.get("toolchain").?.object.get("type").?.string);
    try std.testing.expectEqualStrings("boolean", props.get("toolchain_mismatch").?.object.get("type").?.string);
    try std.testing.expectEqualStrings("object", props.get("syntax_crosscheck").?.object.get("type").?.string);
}

test "every output schema shape emits valid JSON Schema properties" {
    inline for (comptime std.enums.values(tooling.OutputSchemaShape)) |shape| {
        var s = try schema.buildOutputSchema(std.testing.allocator, tooling.outputSchema(shape));
        defer deinitOutputSchema(&s);
        try std.testing.expectEqualStrings("object", s.type);
        const props = s.properties.?.object;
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
        for (s.required orelse &.{}) |name| try std.testing.expect(props.get(name) != null);
        try std.testing.expectEqualStrings("kind", s.required.?[0]);

        // The projected schema must survive the JSON round trip tools/list uses.
        const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, s.properties.?, .{});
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
        var s = try schema.buildOutputSchema(allocator, tooling.outputSchema(shape));
        deinitOutputSchemaWith(allocator, &s);
    }
}

/// Returns true for the JSON Schema primitive type names.
fn isJsonSchemaType(name: []const u8) bool {
    const known = [_][]const u8{ "string", "boolean", "integer", "number", "array", "object", "null" };
    for (known) |candidate| if (std.mem.eql(u8, candidate, name)) return true;
    return false;
}

/// Releases allocated JSON schema values built for tests.
fn deinitInputSchema(s: *mcp.types.InputSchema) void {
    // Only release owned state here to avoid invalidating borrowed data.
    if (s.required) |required| std.testing.allocator.free(required);
    if (s.properties) |*properties| {
        var it = properties.object.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.object.get("enum")) |*value| value.array.deinit();
            entry.value_ptr.object.deinit(std.testing.allocator);
        }
        properties.object.deinit(std.testing.allocator);
    }
}

/// Releases allocated JSON output schema values built for tests.
fn deinitOutputSchema(s: *mcp.types.OutputSchema) void {
    deinitOutputSchemaWith(std.testing.allocator, s);
}

/// Releases an output schema, including nested `items` objects, with `allocator`.
fn deinitOutputSchemaWith(allocator: std.mem.Allocator, s: *mcp.types.OutputSchema) void {
    if (s.required) |required| allocator.free(required);
    if (s.properties) |properties| json_helpers.deinitBorrowedJsonContainers(allocator, properties);
}
