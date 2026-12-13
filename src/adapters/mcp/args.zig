//! Argument validation for MCP tool invocations against manifest-declared schemas.
const std = @import("std");
const mcp = @import("mcp");

const manifest = @import("../../manifest/mod.zig");
const tool_errors = @import("errors.zig");
const tooling = @import("../../manifest/tooling.zig");

/// Validates JSON args against a manifest schema. Returns null when the args are
/// acceptable, or an error-flagged ToolResult (never a thrown error) for any
/// expected user-facing argument problem so clients receive structured feedback
/// rather than a transport-level failure. Only `error.OutOfMemory` propagates.
pub fn validateToolArgs(allocator: std.mem.Allocator, spec: manifest.ToolMeta, args: ?std.json.Value) mcp.tools.ToolError!?mcp.tools.ToolResult {
    const value = args orelse {
        // Absent params object is valid unless the schema declares a required field.
        for (spec.input_schema.fields) |field| {
            if (field[2]) {
                return try argumentErrorResult(allocator, spec.name, "missing_required_argument", field[0], field[1], "missing");
            }
        }
        return validateRequireAny(allocator, spec, null);
    };

    const obj = switch (value) {
        .object => |object| object,
        else => return try argumentErrorResult(allocator, spec.name, "invalid_arguments", null, "object", jsonTypeName(value)),
    };

    // The message parser already refuses frames nested past
    // `jsonrpc.max_inbound_depth`; arguments that reach a tool some other way
    // (a meta-dispatched call, a direct caller) get the same bound here, before
    // anything walks them. `normalizeListArgs` hands array arguments to std's
    // JSON writer, which asserts past 256 levels.
    if (nestsDeeperThan(value, max_argument_depth)) {
        return try argumentErrorResult(allocator, spec.name, "arguments_too_deep", null, std.fmt.comptimePrint("JSON nested at most {d} levels", .{max_argument_depth}), "deeper nesting");
    }

    var it = obj.iterator();
    while (it.next()) |entry| {
        const field = findSchemaField(spec.input_schema, entry.key_ptr.*) orelse {
            return try argumentErrorResult(allocator, spec.name, "unknown_argument", entry.key_ptr.*, "registered argument name", jsonTypeName(entry.value_ptr.*));
        };
        const hint = tooling.hintFor(spec.input_schema, field);
        if (!schemaTypeMatches(field[1], entry.value_ptr.*) and !isListTextForm(hint, entry.value_ptr.*)) {
            return try argumentErrorResult(allocator, spec.name, "invalid_type", field[0], field[1], jsonTypeName(entry.value_ptr.*));
        }
        if (try validateArrayItems(allocator, spec.name, field, hint, entry.value_ptr.*)) |validation_error| return validation_error;
        if (try validateFieldHint(allocator, spec.name, spec.input_schema, field, entry.value_ptr.*)) |validation_error| return validation_error;
    }

    // Second pass: the loop above only sees supplied keys, so missing required
    // fields are detected here by scanning the schema for absent entries.
    for (spec.input_schema.fields) |field| {
        if (field[2] and obj.get(field[0]) == null) {
            return try argumentErrorResult(allocator, spec.name, "missing_required_argument", field[0], field[1], "missing");
        }
    }
    if (try validateRequireAny(allocator, spec, obj)) |validation_error| return validation_error;

    return null;
}

/// Enforces `require_any`: each group needs at least one supplied field. The
/// error names the group's first field and lists the alternatives.
fn validateRequireAny(allocator: std.mem.Allocator, spec: manifest.ToolMeta, obj: ?std.json.ObjectMap) mcp.tools.ToolError!?mcp.tools.ToolResult {
    for (spec.input_schema.require_any) |group| {
        const present = if (obj) |map| for (group) |name| {
            if (map.get(name) != null) break true;
        } else false else false;
        if (present) continue;
        const expected = enumExpectedString(allocator, group) catch return error.OutOfMemory;
        defer allocator.free(expected);
        return try argumentErrorResult(allocator, spec.name, "missing_required_argument", group[0], expected, "missing");
    }
    return null;
}

/// Finds the manifest schema tuple for a JSON argument name.
pub fn findSchemaField(input_schema: tooling.SchemaSpec, name: []const u8) ?tooling.SchemaField {
    for (input_schema.fields) |field| {
        if (std.mem.eql(u8, field[0], name)) return field;
    }
    return null;
}

/// Returns whether a JSON value satisfies a JSON Schema type name. Every
/// type a manifest field may declare (`tooling.field_json_types`) is enforced
/// exactly; an unknown type name never matches, so a schema typo rejects the
/// argument instead of letting any value through.
fn schemaTypeMatches(expected: []const u8, value: std.json.Value) bool {
    if (std.mem.eql(u8, expected, "string")) return value == .string;
    if (std.mem.eql(u8, expected, "boolean")) return value == .bool;
    if (std.mem.eql(u8, expected, "integer")) return value == .integer;
    if (std.mem.eql(u8, expected, "number")) return switch (value) {
        .integer, .float, .number_string => true,
        else => false,
    };
    if (std.mem.eql(u8, expected, "array")) return value == .array;
    if (std.mem.eql(u8, expected, "object")) return value == .object;
    return false;
}

/// True when `value` is the legacy string form of an `array` field that still
/// accepts it (the field declares a `list_encoding`). The handler parses that
/// string exactly as it did before the field became an array.
fn isListTextForm(hint: tooling.FieldHint, value: std.json.Value) bool {
    return hint.list_encoding != null and value == .string;
}

/// Deepest nesting of arrays and objects accepted in a tool's arguments; the
/// arguments object itself is level 1.
pub const max_argument_depth: usize = mcp.jsonrpc.max_inbound_depth;

/// True when `value` nests arrays and objects more than `levels` deep, the
/// value itself counting as one level. Recursion stops at the limit, so the
/// check is safe on a value of any depth.
fn nestsDeeperThan(value: std.json.Value, levels: usize) bool {
    switch (value) {
        .array => |array| {
            if (levels == 0) return true;
            for (array.items) |item| {
                if (nestsDeeperThan(item, levels - 1)) return true;
            }
            return false;
        },
        .object => |object| {
            if (levels == 0) return true;
            var it = object.iterator();
            while (it.next()) |entry| {
                if (nestsDeeperThan(entry.value_ptr.*, levels - 1)) return true;
            }
            return false;
        },
        else => return false,
    }
}

/// Checks every element of an array argument against the field's published
/// `items` schema: the element type, then, for object elements, each declared
/// property's type and the `required` list. Returns an `invalid_type` or
/// `missing_required_argument` result naming the first bad element, as
/// `field[index]` or `field[index].property`.
///
/// Elements may carry properties the schema does not list (the schema is not
/// closed), and an optional property set to `null` counts as absent: tool
/// results passed back as arguments spell "no value" that way.
fn validateArrayItems(
    allocator: std.mem.Allocator,
    tool_name: []const u8,
    field: tooling.SchemaField,
    hint: tooling.FieldHint,
    value: std.json.Value,
) mcp.tools.ToolError!?mcp.tools.ToolResult {
    const array = switch (value) {
        .array => |array| array,
        else => return null,
    };
    const items = hint.items orelse return null;
    for (array.items, 0..) |item, index| {
        if (!schemaTypeMatches(items.type, item)) {
            const location = std.fmt.allocPrint(allocator, "{s}[{d}]", .{ field[0], index }) catch return error.OutOfMemory;
            defer allocator.free(location);
            return try argumentErrorResult(allocator, tool_name, "invalid_type", location, items.type, jsonTypeName(item));
        }
        const element = switch (item) {
            .object => |object| object,
            else => continue,
        };
        for (items.properties) |property| {
            const supplied: ?std.json.Value = element.get(property.name);
            const present = if (supplied) |property_value| property.required or property_value != .null else false;
            if (present and schemaTypeMatches(property.type, supplied.?)) continue;
            if (!present and !property.required) continue;
            const location = std.fmt.allocPrint(allocator, "{s}[{d}].{s}", .{ field[0], index, property.name }) catch return error.OutOfMemory;
            defer allocator.free(location);
            if (!present) return try argumentErrorResult(allocator, tool_name, "missing_required_argument", location, property.type, "missing");
            return try argumentErrorResult(allocator, tool_name, "invalid_type", location, property.type, jsonTypeName(supplied.?));
        }
    }
    return null;
}

/// Outcome of `prepareToolArgs`.
pub const PreparedArgs = union(enum) {
    /// The arguments failed manifest validation: an error-flagged result
    /// naming the tool, to return without running the handler.
    rejected: mcp.tools.ToolResult,
    /// The arguments to hand the handler, list fields already in the legacy
    /// string form it parses (null when the call sent no arguments).
    ready: ?std.json.Value,
};

/// The one argument pipeline every handler dispatch runs: manifest
/// validation, then `normalizeListArgs`. The registry wrapper (a direct
/// tools/call) and `zigars_tool_call` (a meta-dispatched call) both use it,
/// so a tool sees the same argument shapes whichever way it was called.
/// Handlers read list fields with their string accessor, so a path that
/// skipped normalization would silently drop every array argument.
///
/// `allocator` must be the per-call arena: see `normalizeListArgs`.
pub fn prepareToolArgs(allocator: std.mem.Allocator, spec: manifest.ToolMeta, args: ?std.json.Value) mcp.tools.ToolError!PreparedArgs {
    if (try validateToolArgs(allocator, spec, args)) |validation_error| return .{ .rejected = validation_error };
    const normalized = try normalizeListArgs(allocator, spec, args);
    return .{ .ready = normalized orelse args };
}

/// Rewrites array arguments of fields that declare a `list_encoding` into the
/// legacy string form their handlers parse: JSON text for `.json_text`, and
/// newline-joined elements for `.separated_text` (elements must be strings;
/// validation has already checked them). Returns null when no argument needs
/// rewriting, so the common call shares the caller's value untouched.
///
/// The returned object and every string it creates are allocated from
/// `allocator` and never freed here: a handler result may borrow them, and
/// the tools/call path passes a per-call arena that outlives serialization.
/// Callers with a non-arena allocator must release the object themselves.
pub fn normalizeListArgs(allocator: std.mem.Allocator, spec: manifest.ToolMeta, args: ?std.json.Value) error{OutOfMemory}!?std.json.Value {
    const value = args orelse return null;
    const obj = switch (value) {
        .object => |object| object,
        else => return null,
    };
    var needs_rewrite = false;
    var scan = obj.iterator();
    while (scan.next()) |entry| {
        if (entry.value_ptr.* != .array) continue;
        const field = findSchemaField(spec.input_schema, entry.key_ptr.*) orelse continue;
        if (tooling.hintFor(spec.input_schema, field).list_encoding != null) needs_rewrite = true;
    }
    if (!needs_rewrite) return null;

    var rewritten = std.json.ObjectMap.empty;
    var it = obj.iterator();
    while (it.next()) |entry| {
        var item = entry.value_ptr.*;
        if (item == .array) {
            if (findSchemaField(spec.input_schema, entry.key_ptr.*)) |field| {
                if (tooling.hintFor(spec.input_schema, field).list_encoding) |encoding| {
                    // Encode before reassigning: `item` is the result location.
                    const text = try listTextForm(allocator, encoding, item.array);
                    item = .{ .string = text };
                }
            }
        }
        try rewritten.put(allocator, entry.key_ptr.*, item);
    }
    return .{ .object = rewritten };
}

/// Encodes an array argument as the legacy string a handler parses.
fn listTextForm(allocator: std.mem.Allocator, encoding: tooling.ListEncoding, array: std.json.Array) error{OutOfMemory}![]const u8 {
    switch (encoding) {
        .json_text => return std.json.Stringify.valueAlloc(allocator, std.json.Value{ .array = array }, .{}),
        .separated_text => {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            for (array.items, 0..) |element, index| {
                if (index > 0) try out.append(allocator, '\n');
                switch (element) {
                    .string => |text| try out.appendSlice(allocator, text),
                    // Validation admits only string elements here; encode any
                    // other value as JSON rather than dropping it silently.
                    else => {
                        const encoded = try std.json.Stringify.valueAlloc(allocator, element, .{});
                        defer allocator.free(encoded);
                        try out.appendSlice(allocator, encoded);
                    },
                }
            }
            return out.toOwnedSlice(allocator);
        },
    }
}

/// Applies enum and integer-bound validation from manifest field hints.
fn validateFieldHint(
    allocator: std.mem.Allocator,
    tool_name: []const u8,
    input_schema: tooling.SchemaSpec,
    field: tooling.SchemaField,
    value: std.json.Value,
) mcp.tools.ToolError!?mcp.tools.ToolResult {
    // Reject incompatible inputs early so callers get a precise failure reason.
    const hint = tooling.hintFor(input_schema, field);
    switch (value) {
        .string => |actual| {
            if (hint.enum_values.len > 0 and !containsString(hint.enum_values, actual) and !containsString(hint.accepted_aliases, actual)) {
                const expected = enumExpectedString(allocator, hint.enum_values) catch return error.OutOfMemory;
                defer allocator.free(expected);
                return try argumentErrorResult(allocator, tool_name, "invalid_enum_value", field[0], expected, actual);
            }
        },
        .integer => |actual| {
            if (hint.minimum) |minimum| {
                if (actual < minimum) {
                    const expected = std.fmt.allocPrint(allocator, "integer >= {d}", .{minimum}) catch return error.OutOfMemory;
                    defer allocator.free(expected);
                    const actual_text = std.fmt.allocPrint(allocator, "{d}", .{actual}) catch return error.OutOfMemory;
                    defer allocator.free(actual_text);
                    return try argumentErrorResult(allocator, tool_name, "below_minimum", field[0], expected, actual_text);
                }
            }
            if (hint.maximum) |maximum| {
                if (actual > maximum) {
                    const expected = std.fmt.allocPrint(allocator, "integer <= {d}", .{maximum}) catch return error.OutOfMemory;
                    defer allocator.free(expected);
                    const actual_text = std.fmt.allocPrint(allocator, "{d}", .{actual}) catch return error.OutOfMemory;
                    defer allocator.free(actual_text);
                    return try argumentErrorResult(allocator, tool_name, "above_maximum", field[0], expected, actual_text);
                }
            }
        },
        else => {},
    }
    return null;
}

/// Returns whether `values` contains `needle` by exact byte match.
fn containsString(values: []const []const u8, needle: []const u8) bool {
    for (values) |value| {
        if (std.mem.eql(u8, value, needle)) return true;
    }
    return false;
}

/// Builds a human-readable "one of: a, b, c" enum expectation string.
/// Caller owns the returned bytes and must free them with `allocator`.
fn enumExpectedString(allocator: std.mem.Allocator, values: []const []const u8) ![]u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var out: std.ArrayList(u8) = .empty;
    var out_owned = true;
    defer if (out_owned) out.deinit(allocator);
    try out.appendSlice(allocator, "one of: ");
    for (values, 0..) |value, index| {
        if (index > 0) try out.appendSlice(allocator, ", ");
        try out.appendSlice(allocator, value);
    }
    const bytes = try out.toOwnedSlice(allocator);
    out_owned = false;
    return bytes;
}

/// Maps runtime JSON tags to schema type labels used in manifest argument specs.
fn jsonTypeName(value: std.json.Value) []const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return switch (value) {
        .null => "null",
        .bool => "boolean",
        .integer => "integer",
        .float, .number_string => "number",
        .string => "string",
        .array => "array",
        .object => "object",
    };
}

/// Delegates argument failures to the shared MCP error envelope.
fn argumentErrorResult(
    allocator: std.mem.Allocator,
    tool_name: []const u8,
    code: []const u8,
    field: ?[]const u8,
    expected: []const u8,
    actual: []const u8,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return tool_errors.argument(allocator, tool_name, code, field, expected, actual);
}

test "schema type matching enforces every declared JSON type and rejects unknown names" {
    try std.testing.expect(schemaTypeMatches("string", .{ .string = "text" }));
    try std.testing.expect(schemaTypeMatches("boolean", .{ .bool = true }));
    try std.testing.expect(schemaTypeMatches("integer", .{ .integer = 1 }));
    try std.testing.expect(schemaTypeMatches("number", .{ .float = 1.5 }));
    try std.testing.expect(schemaTypeMatches("number", .{ .integer = 2 }));
    try std.testing.expect(schemaTypeMatches("array", .{ .array = std.json.Array.init(std.testing.allocator) }));
    try std.testing.expect(schemaTypeMatches("object", .{ .object = .empty }));
    try std.testing.expect(!schemaTypeMatches("array", .{ .string = "[]" }));
    try std.testing.expect(!schemaTypeMatches("object", .{ .array = std.json.Array.init(std.testing.allocator) }));
    try std.testing.expect(!schemaTypeMatches("integer", .{ .float = 1.0 }));
    // A misspelled or unknown type name no longer matches every value.
    try std.testing.expect(!schemaTypeMatches("custom", .null));
    try std.testing.expect(!schemaTypeMatches("custom", .{ .string = "text" }));
    for (tooling.field_json_types) |name| try std.testing.expect(!schemaTypeMatches(name, .null));
}
