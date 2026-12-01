//! Schema projection from manifest hints into MCP-compatible JSON schema values.
const std = @import("std");
const mcp = @import("mcp");

const json_helpers = @import("server/json_helpers.zig");
const tooling = @import("../../manifest/tooling.zig");

/// Converts a manifest input schema into the complete JSON Schema 2020-12
/// object `tools/list` publishes: `type`, `properties`, `required` (omitted
/// when no field is required), and `additionalProperties: false`, because
/// argument validation rejects any argument the schema does not declare
/// (`unknown_argument`). Array fields carry their `items` schema. The whole
/// returned value is owned by `allocator`; on any allocation failure every
/// partially built container is released before the error propagates.
pub fn buildInputSchema(allocator: std.mem.Allocator, spec: tooling.SchemaSpec) !std.json.Value {
    var schema = std.json.ObjectMap.empty;
    errdefer json_helpers.deinitBorrowedJsonContainers(allocator, .{ .object = schema });
    try schema.put(allocator, "type", .{ .string = "object" });

    var properties = std.json.ObjectMap.empty;
    var properties_owned = true;
    defer if (properties_owned) json_helpers.deinitBorrowedJsonContainers(allocator, .{ .object = properties });
    var required = std.json.Array.init(allocator);
    var required_owned = true;
    defer if (required_owned) required.deinit();

    for (spec.fields) |field| {
        var property = std.json.ObjectMap.empty;
        var property_owned = true;
        defer if (property_owned) json_helpers.deinitBorrowedJsonContainers(allocator, .{ .object = property });
        try property.put(allocator, "type", .{ .string = field[1] });
        try applyFieldHint(allocator, &property, spec, field);
        try properties.put(allocator, field[0], .{ .object = property });
        property_owned = false;
        if (field[2]) try required.append(.{ .string = field[0] });
    }

    try schema.put(allocator, "properties", .{ .object = properties });
    properties_owned = false;
    if (required.items.len > 0) {
        try schema.put(allocator, "required", .{ .array = required });
        required_owned = false;
    }
    if (spec.require_any.len > 0) {
        const constraint = try requireAnyValue(allocator, spec.require_any);
        schema.put(allocator, if (spec.require_any.len == 1) "anyOf" else "allOf", constraint) catch |err| {
            json_helpers.deinitBorrowedJsonContainers(allocator, constraint);
            return err;
        };
    }
    try schema.put(allocator, "additionalProperties", .{ .bool = false });
    return .{ .object = schema };
}

/// Projects `require_any` groups: one group becomes the `anyOf` array
/// `[{"required":["a"]},{"required":["b"]}]`; several become an `allOf` of
/// such `anyOf` objects. Owned by `allocator`.
fn requireAnyValue(allocator: std.mem.Allocator, groups: []const []const []const u8) !std.json.Value {
    if (groups.len == 1) return anyOfRequiredValue(allocator, groups[0]);
    var all = std.json.Array.init(allocator);
    errdefer json_helpers.deinitBorrowedJsonContainers(allocator, .{ .array = all });
    for (groups) |group| {
        var wrapper = std.json.ObjectMap.empty;
        var wrapper_owned = true;
        defer if (wrapper_owned) json_helpers.deinitBorrowedJsonContainers(allocator, .{ .object = wrapper });
        const any_of = try anyOfRequiredValue(allocator, group);
        wrapper.put(allocator, "anyOf", any_of) catch |err| {
            json_helpers.deinitBorrowedJsonContainers(allocator, any_of);
            return err;
        };
        try all.append(.{ .object = wrapper });
        wrapper_owned = false;
    }
    return .{ .array = all };
}

/// Builds `[{"required":[name]}, ...]` for one require_any group.
fn anyOfRequiredValue(allocator: std.mem.Allocator, group: []const []const u8) !std.json.Value {
    var any_of = std.json.Array.init(allocator);
    errdefer json_helpers.deinitBorrowedJsonContainers(allocator, .{ .array = any_of });
    for (group) |name| {
        var clause = std.json.ObjectMap.empty;
        var clause_owned = true;
        defer if (clause_owned) json_helpers.deinitBorrowedJsonContainers(allocator, .{ .object = clause });
        var required = std.json.Array.init(allocator);
        var required_owned = true;
        defer if (required_owned) required.deinit();
        try required.append(.{ .string = name });
        try clause.put(allocator, "required", .{ .array = required });
        required_owned = false;
        try any_of.append(.{ .object = clause });
        clause_owned = false;
    }
    return .{ .array = any_of };
}

/// Converts a shared manifest output envelope into an MCP outputSchema object
/// (`type`, `properties`, `required`). Array-typed properties always carry an
/// `items` schema so strict JSON Schema consumers (and the official MCP SDK
/// validators) see a complete contract. The schema stays open (no
/// `additionalProperties`): every envelope is a shared base that tools extend
/// with their own result fields. The whole returned value, including nested
/// `items` objects, is owned by `allocator`; on any allocation failure every
/// partially built container is released before the error propagates.
pub fn buildOutputSchema(allocator: std.mem.Allocator, spec: tooling.OutputSchemaSpec) !std.json.Value {
    const fields = outputFields(spec.shape);
    var schema = std.json.ObjectMap.empty;
    errdefer json_helpers.deinitBorrowedJsonContainers(allocator, .{ .object = schema });
    try schema.put(allocator, "type", .{ .string = "object" });

    var properties = std.json.ObjectMap.empty;
    var properties_owned = true;
    defer if (properties_owned) json_helpers.deinitBorrowedJsonContainers(allocator, .{ .object = properties });
    var required = std.json.Array.init(allocator);
    var required_owned = true;
    defer if (required_owned) required.deinit();

    for (fields) |field| {
        const property = try outputPropertyValue(allocator, field);
        properties.put(allocator, field.name, property) catch |err| {
            json_helpers.deinitBorrowedJsonContainers(allocator, property);
            return err;
        };
        if (field.required) try required.append(.{ .string = field.name });
    }

    try schema.put(allocator, "properties", .{ .object = properties });
    properties_owned = false;
    if (required.items.len > 0) {
        try schema.put(allocator, "required", .{ .array = required });
        required_owned = false;
    }
    return .{ .object = schema };
}

/// Projects one declared output field into its JSON Schema property object
/// (`type`, `description`, and `items` for arrays). Owned by `allocator`.
fn outputPropertyValue(allocator: std.mem.Allocator, field: OutputField) !std.json.Value {
    var property = std.json.ObjectMap.empty;
    errdefer json_helpers.deinitBorrowedJsonContainers(allocator, .{ .object = property });
    try property.put(allocator, "type", .{ .string = field.type });
    try property.put(allocator, "description", .{ .string = field.description });
    if (field.items) |item_type| {
        var items = std.json.ObjectMap.empty;
        errdefer items.deinit(allocator);
        try items.put(allocator, "type", .{ .string = item_type });
        try property.put(allocator, "items", .{ .object = items });
    }
    return .{ .object = property };
}

/// Projects an `array` field's element schema: `type`, plus `properties` and
/// `required` for object elements. Owned by `allocator`.
fn itemSchemaValue(allocator: std.mem.Allocator, items: tooling.ItemSpec) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    errdefer json_helpers.deinitBorrowedJsonContainers(allocator, .{ .object = obj });
    try obj.put(allocator, "type", .{ .string = items.type });
    if (items.properties.len == 0) return .{ .object = obj };

    var properties = std.json.ObjectMap.empty;
    var properties_owned = true;
    defer if (properties_owned) json_helpers.deinitBorrowedJsonContainers(allocator, .{ .object = properties });
    var required = std.json.Array.init(allocator);
    var required_owned = true;
    defer if (required_owned) required.deinit();
    for (items.properties) |item_property| {
        var property = std.json.ObjectMap.empty;
        var property_owned = true;
        defer if (property_owned) property.deinit(allocator);
        try property.put(allocator, "type", .{ .string = item_property.type });
        try property.put(allocator, "description", .{ .string = item_property.description });
        try properties.put(allocator, item_property.name, .{ .object = property });
        property_owned = false;
        if (item_property.required) try required.append(.{ .string = item_property.name });
    }
    try obj.put(allocator, "properties", .{ .object = properties });
    properties_owned = false;
    if (required.items.len > 0) {
        try obj.put(allocator, "required", .{ .array = required });
        required_owned = false;
    }
    return .{ .object = obj };
}

/// Adds zigars-specific JSON schema hints such as defaults, enums, and path kind.
fn applyFieldHint(
    allocator: std.mem.Allocator,
    property: *std.json.ObjectMap,
    spec: tooling.SchemaSpec,
    field: tooling.SchemaField,
) !void {
    const hint = tooling.hintFor(spec, field);
    try property.put(allocator, "description", .{ .string = hint.description });
    // The three typed defaults are mutually exclusive; a field declares at most
    // one JSON default. Assert that invariant so a future hint that sets two
    // defaults fails loudly instead of silently letting the last writer win.
    const default_count = @as(u2, @intFromBool(hint.default_bool != null)) +
        @intFromBool(hint.default_int != null) +
        @intFromBool(hint.default_string != null);
    std.debug.assert(default_count <= 1);
    if (hint.default_bool) |value| {
        try property.put(allocator, "default", .{ .bool = value });
    } else if (hint.default_int) |value| {
        try property.put(allocator, "default", .{ .integer = value });
    } else if (hint.default_string) |value| {
        try property.put(allocator, "default", .{ .string = value });
    }
    // Non-standard "x-" extension key: advertises which arguments are workspace
    // paths so clients can prompt appropriately without changing JSON-schema type.
    if (hint.path_kind) |value| try property.put(allocator, "x-zigars-path-kind", .{ .string = value });
    if (hint.minimum) |value| try property.put(allocator, "minimum", .{ .integer = value });
    if (hint.maximum) |value| try property.put(allocator, "maximum", .{ .integer = value });
    if (hint.enum_values.len > 0) {
        var values = std.json.Array.init(allocator);
        var values_owned = true;
        defer if (values_owned) values.deinit();
        for (hint.enum_values) |value| try values.append(.{ .string = value });
        try property.put(allocator, "enum", .{ .array = values });
        values_owned = false;
    }
    if (hint.items) |items| {
        const items_value = try itemSchemaValue(allocator, items);
        property.put(allocator, "items", items_value) catch |err| {
            json_helpers.deinitBorrowedJsonContainers(allocator, items_value);
            return err;
        };
    }
}

/// One projected outputSchema property: JSON name, type, requiredness, and the
/// client-facing description. `items` names the JSON type of every element and
/// is required for (and only valid on) `array` properties; the comptime check
/// below rejects a shape table that breaks that rule.
pub const OutputField = struct {
    name: []const u8,
    type: []const u8,
    items: ?[]const u8 = null,
    required: bool,
    description: []const u8,
};

/// JSON Schema primitive type names a projected output property may declare.
const output_json_types = [_][]const u8{ "string", "boolean", "integer", "number", "array", "object" };

comptime {
    for (std.enums.values(tooling.OutputSchemaShape)) |shape| validateOutputFields(shape, outputFields(shape));
}

/// Compile-time JSON Schema validity gate for one shape's field table: every
/// property declares a known type, arrays declare a known `items` type,
/// non-arrays declare none, names are unique, and `kind` is required.
fn validateOutputFields(comptime shape: tooling.OutputSchemaShape, comptime fields: []const OutputField) void {
    var has_required_kind = false;
    for (fields, 0..) |field, index| {
        if (!isOutputJsonType(field.type)) @compileError("outputSchema " ++ @tagName(shape) ++ "." ++ field.name ++ " declares unknown JSON type " ++ field.type);
        const is_array = std.mem.eql(u8, field.type, "array");
        if (is_array) {
            const item_type = field.items orelse @compileError("outputSchema " ++ @tagName(shape) ++ "." ++ field.name ++ " is an array without an items type");
            if (!isOutputJsonType(item_type) or std.mem.eql(u8, item_type, "array")) @compileError("outputSchema " ++ @tagName(shape) ++ "." ++ field.name ++ " declares unsupported items type " ++ item_type);
        } else if (field.items != null) {
            @compileError("outputSchema " ++ @tagName(shape) ++ "." ++ field.name ++ " declares items on a non-array property");
        }
        if (field.description.len == 0) @compileError("outputSchema " ++ @tagName(shape) ++ "." ++ field.name ++ " needs a description");
        for (fields[0..index]) |previous| {
            if (std.mem.eql(u8, previous.name, field.name)) @compileError("outputSchema " ++ @tagName(shape) ++ " declares " ++ field.name ++ " twice");
        }
        if (std.mem.eql(u8, field.name, "kind") and field.required and std.mem.eql(u8, field.type, "string")) has_required_kind = true;
    }
    if (!has_required_kind) @compileError("outputSchema " ++ @tagName(shape) ++ " must require a string kind");
}

/// Returns true for the JSON Schema primitive names zigars projects.
fn isOutputJsonType(name: []const u8) bool {
    for (output_json_types) |candidate| if (std.mem.eql(u8, candidate, name)) return true;
    return false;
}

/// Returns the compact shared output fields for an envelope shape. Tools share a
/// few envelope shapes rather than each declaring a bespoke outputSchema, so the
/// advertised result contract stays small and uniform across the catalog. Every
/// structured result (success or error) of a tool that declares a shape must
/// satisfy these types; `src/testing/mcp/output_schema_conformance_tests.zig`
/// replays real handlers against this table.
pub fn outputFields(shape: tooling.OutputSchemaShape) []const OutputField {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return switch (shape) {
        .analysis_result => &.{
            .{ .name = "kind", .type = "string", .required = true, .description = "Stable analysis result kind." },
            .{ .name = "ok", .type = "boolean", .required = false, .description = "Whether the analysis completed without a tool error." },
            .{ .name = "evidence_source", .type = "string", .required = false, .description = "Primary evidence basis for the analysis." },
            .{ .name = "confidence", .type = "string", .required = false, .description = "Declared confidence tier." },
            .{ .name = "limitations", .type = "array", .items = "string", .required = false, .description = "Bounded analysis limitations, one caveat per entry." },
            .{ .name = "toolchain", .type = "object", .required = false, .description = "Parser-backed results: Zig release of the in-process std.zig.Ast parser (parser_zig_version), the project's Zig (project_zig_version), and whether their major.minor releases match." },
            .{ .name = "toolchain_mismatch", .type = "boolean", .required = false, .description = "Parser-backed results: true when the parser and project Zig releases differ, which lowers confidence one tier." },
            .{ .name = "syntax_crosscheck", .type = "object", .required = false, .description = "On a toolchain mismatch: the project toolchain's `zig ast-check` verdict (ok, stderr_excerpt) and whether it agrees with the in-process parser." },
            .{ .name = "resolution", .type = "string", .required = false, .description = "Suggested deterministic follow-up." },
            .{ .name = "elicitation_used", .type = "boolean", .required = false, .description = "Whether MCP elicitation/create contributed to the result." },
            .{ .name = "elicitation_status", .type = "string", .required = false, .description = "Normalized elicitation/create status when a workflow attempted or reported elicitation." },
            .{ .name = "elicitation_unavailable_reason", .type = "string", .required = false, .description = "Why elicitation was not used when the workflow could otherwise ask for confirmation." },
            .{ .name = "sampling_used", .type = "boolean", .required = false, .description = "Whether MCP sampling contributed to the result summary." },
            .{ .name = "sampling_status", .type = "string", .required = false, .description = "Normalized sampling/createMessage status when a workflow attempted or reported sampling." },
            .{ .name = "sampled_summary", .type = "string", .required = false, .description = "Client-sampled summary text when sampling/createMessage succeeds." },
            .{ .name = "summary_unavailable_reason", .type = "string", .required = false, .description = "Why protocol sampling did not provide a summary." },
        },
        .patch_session => &.{
            .{ .name = "kind", .type = "string", .required = true, .description = "Stable patch/session result kind." },
            .{ .name = "session_id", .type = "string", .required = false, .description = "Process or workspace-local session identity." },
            .{ .name = "applied", .type = "boolean", .required = false, .description = "Whether a mutation was applied." },
            .{ .name = "preimages", .type = "array", .items = "object", .required = false, .description = "Preimage identity objects used to gate mutation." },
            .{ .name = "artifacts", .type = "array", .items = "object", .required = false, .description = "Artifact identity objects emitted by the workflow." },
            .{ .name = "resolution", .type = "string", .required = false, .description = "Next action guidance." },
            .{ .name = "elicitation_used", .type = "boolean", .required = false, .description = "Whether MCP elicitation/create contributed to the result." },
            .{ .name = "elicitation_status", .type = "string", .required = false, .description = "Normalized elicitation/create status when a patch-session apply attempted or reported elicitation." },
            .{ .name = "elicitation_unavailable_reason", .type = "string", .required = false, .description = "Why elicitation was not used when apply confirmation falls back to apply=true and preimage checks." },
        },
        .artifact => &.{
            .{ .name = "kind", .type = "string", .required = true, .description = "Stable artifact result kind." },
            .{ .name = "ok", .type = "boolean", .required = true, .description = "Whether the artifact operation succeeded." },
            .{ .name = "path", .type = "string", .required = false, .description = "Workspace-relative artifact path." },
            .{ .name = "sha256", .type = "string", .required = false, .description = "Artifact sha256 identity." },
            .{ .name = "resource_uri", .type = "string", .required = false, .description = "MCP resource URI for reading the artifact by sha." },
            .{ .name = "omitted_sections", .type = "array", .items = "object", .required = false, .description = "Explicit result-shape omissions, each naming the section, reason, and recovery path." },
            .{ .name = "resolution", .type = "string", .required = false, .description = "Next action guidance." },
        },
    };
}
