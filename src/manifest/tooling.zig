//! Primitive building blocks for manifest tool definitions: schema types,
//! field hint resolution, and runtime default accessors.
//! These types are shared by types.zig, definition files, and catalog renderers.
const std = @import("std");

const command_timeouts = @import("../domain/command_timeouts.zig");
const result_limits = @import("../domain/result_limits.zig");

/// Static catalog JSON that is enriched with generated manifest metadata.
pub const catalog_json = @embedFile("tool_catalog.json");

/// Minimal schema field tuple: name, JSON type, and required flag.
/// Index 0 = field name, index 1 = JSON Schema type (one of `field_json_types`),
/// index 2 = true when the field is required in the MCP input schema.
/// An `array` field must declare its element schema with `FieldHint.items`.
pub const SchemaField = struct { []const u8, []const u8, bool };

/// JSON Schema type names an input field may declare. The manifest aggregate
/// rejects any other name at compile time, and argument validation enforces
/// each of them exactly.
pub const field_json_types = [_][]const u8{ "string", "boolean", "integer", "number", "array", "object" };

/// Returns whether `name` is a JSON Schema type an input field may declare.
pub fn isFieldJsonType(name: []const u8) bool {
    for (field_json_types) |candidate| {
        if (std.mem.eql(u8, candidate, name)) return true;
    }
    return false;
}

/// One property of an object element inside an `array` field.
pub const ItemProperty = struct {
    name: []const u8,
    /// JSON Schema type of the property (one of `field_json_types`, not `array`).
    type: []const u8,
    required: bool = false,
    description: []const u8,
};

/// Element schema of an `array` input field, projected as JSON Schema `items`.
pub const ItemSpec = struct {
    /// JSON Schema type of every element: `string`, `integer`, `number`,
    /// `boolean`, or `object`.
    type: []const u8,
    /// Known properties of an `object` element. Elements may carry further
    /// properties (tool results are accepted as they are), so the projection
    /// does not close the element schema with `additionalProperties`.
    properties: []const ItemProperty = &.{},
};

/// Element schema for arrays of strings.
pub const string_items: ItemSpec = .{ .type = "string" };

/// Element schema for whole-file replacements (`edits`).
pub const edit_items: ItemSpec = .{ .type = "object", .properties = &.{
    .{ .name = "file", .type = "string", .description = "Workspace-relative file to replace (`path` is accepted as an alias)." },
    .{ .name = "content", .type = "string", .required = true, .description = "Complete new content of the file." },
} };

/// Element schema for file identities captured by a patch session.
pub const preimage_items: ItemSpec = .{ .type = "object", .properties = &.{
    .{ .name = "file", .type = "string", .required = true, .description = "Workspace-relative file." },
    .{ .name = "exists", .type = "boolean", .description = "Whether the file existed when its identity was captured." },
    .{ .name = "bytes", .type = "integer", .description = "File size in bytes at capture time." },
    .{ .name = "sha256", .type = "string", .description = "Hex SHA-256 of the file at capture time." },
} };

/// Element schema for normalized lint findings (zig_zlint and zig_zwanzig
/// results); further fields such as line and column are accepted.
pub const lint_finding_items: ItemSpec = .{ .type = "object", .properties = &.{
    .{ .name = "rule", .type = "string", .description = "Rule id." },
    .{ .name = "severity", .type = "string", .description = "Severity: error, warning, or info." },
    .{ .name = "path", .type = "string", .description = "Workspace-relative file." },
    .{ .name = "message", .type = "string", .description = "Finding message." },
} };

/// How a handler reads an `array` argument that also accepts its legacy
/// string form. Before array support every list argument was a string; the
/// adapter still accepts that string unchanged and turns an array into the
/// same string form before the handler runs, so one handler parses both.
pub const ListEncoding = enum {
    /// Legacy form is JSON text such as `[{"file":"a.zig","content":"..."}]`;
    /// an array argument is re-serialized as JSON text.
    json_text,
    /// Legacy form is comma-, whitespace-, or newline-separated text; an array
    /// argument is joined with newlines.
    separated_text,
};
/// Optional metadata override for one schema field.
pub const SchemaFieldHint = struct {
    field_name: []const u8,
    hint: FieldHint,
};
/// Schema fields plus optional field-level UI and validation hints.
pub const SchemaSpec = struct {
    fields: []const SchemaField,
    field_hints: []const SchemaFieldHint = &.{},
    /// Groups of optional fields of which a call must supply at least one
    /// (for example `file` or `files`). Each group is published as an `anyOf`
    /// of `required` clauses and enforced by argument validation.
    require_any: []const []const []const u8 = &.{},
};

/// Shared output schema families used by tools/list outputSchema projection.
/// Every family must be declared by at least one manifest tool; an unused
/// family is an untested public contract and should be removed instead.
pub const OutputSchemaShape = enum {
    analysis_result,
    patch_session,
    artifact,
};

/// Compact output-schema declaration attached to manifest tools.
pub const OutputSchemaSpec = struct {
    shape: OutputSchemaShape,
};

/// Dynamic completion sources advertised by manifest field hints.
pub const CompletionSource = enum {
    resource_uri,
};

/// Human-facing field metadata used when rendering rich catalog schemas.
pub const FieldHint = struct {
    description: []const u8,
    default_bool: ?bool = null,
    default_int: ?i64 = null,
    default_string: ?[]const u8 = null,
    enum_values: []const []const u8 = &.{},
    completion_source: ?CompletionSource = null,
    path_kind: ?[]const u8 = null,
    minimum: ?i64 = null,
    maximum: ?i64 = null,
    /// Further values argument validation accepts for an enum field without
    /// advertising them: older spellings kept for compatibility.
    accepted_aliases: []const []const u8 = &.{},
    /// Element schema; required for (and only valid on) `array` fields.
    items: ?ItemSpec = null,
    /// Legacy string form still accepted for an `array` field (see `ListEncoding`).
    list_encoding: ?ListEncoding = null,
};

/// Largest `limit` any tool accepts; handlers clamp to the same bound.
pub const max_result_limit = result_limits.max_result_limit;
/// Largest `max_bytes` an artifact read accepts (4 MiB).
pub const max_read_bytes = result_limits.max_read_bytes;
/// Agent/client profiles every `client` argument accepts.
pub const client_names = [_][]const u8{ "generic", "codex", "claude", "gemini", "hermes" };
/// Optional backend selectors every `backend` scope argument accepts.
pub const backend_selector_names = [_][]const u8{ "all", "zig", "zls", "zlint", "zwanzig", "zflame", "diff-folded" };

/// `timeout_ms` hint for tools in the standard timeout class.
pub const standard_timeout_hint: FieldHint = .{
    .description = "Per-call command timeout in milliseconds (1 to 3600000). Defaults to the server --timeout-ms (30000 unless configured).",
    .minimum = 1,
    .maximum = command_timeouts.max_timeout_ms,
};

/// `timeout_ms` hint injected for long-running tools (see `withTimeoutClass`).
pub const long_running_timeout_hint: FieldHint = .{
    .description = "Per-call command timeout in milliseconds (1 to 3600000). This long-running tool (it compiles, fetches, or runs project code) defaults to 300000, or to the server --timeout-ms when that is larger.",
    .default_int = command_timeouts.long_running_timeout_ms,
    .minimum = 1,
    .maximum = command_timeouts.max_timeout_ms,
};

/// Returns `spec` with the long-running `timeout_ms` hint prepended when the
/// tool is long-running, declares `timeout_ms`, and has no explicit hint for
/// it. The schema then advertises the same default the runtime applies.
pub fn withTimeoutClass(comptime spec: SchemaSpec, comptime class: command_timeouts.Class) SchemaSpec {
    if (class != .long_running) return spec;
    if (findField(spec, "timeout_ms") == null) return spec;
    for (spec.field_hints) |existing| {
        if (std.mem.eql(u8, existing.field_name, "timeout_ms")) return spec;
    }
    const hints = [_]SchemaFieldHint{.{ .field_name = "timeout_ms", .hint = long_running_timeout_hint }} ++ spec.field_hints[0..spec.field_hints.len].*;
    return .{ .fields = spec.fields, .field_hints = &hints, .require_any = spec.require_any };
}

/// Returns `spec` with the named fields marked required: for a shared schema
/// whose fields one tool's handler cannot run without.
pub fn withRequired(comptime spec: SchemaSpec, comptime names: []const []const u8) SchemaSpec {
    comptime {
        var fields: [spec.fields.len]SchemaField = spec.fields[0..spec.fields.len].*;
        for (names) |name| {
            for (&fields) |*field| {
                if (std.mem.eql(u8, field[0], name)) {
                    field[2] = true;
                    break;
                }
            } else @compileError("withRequired names undeclared field " ++ name);
        }
        const frozen = fields;
        return .{ .fields = &frozen, .field_hints = spec.field_hints, .require_any = spec.require_any };
    }
}

/// Returns `spec` requiring at least one field of each group (see
/// `SchemaSpec.require_any`).
pub fn withRequireAny(comptime spec: SchemaSpec, comptime groups: []const []const []const u8) SchemaSpec {
    return .{ .fields = spec.fields, .field_hints = spec.field_hints, .require_any = spec.require_any ++ groups };
}

/// Creates a schema with no custom field hints.
pub fn schema(comptime fields: []const SchemaField) SchemaSpec {
    return .{ .fields = fields };
}

/// Creates a schema with explicit hints for selected fields.
pub fn schemaWithHints(comptime fields: []const SchemaField, comptime field_hints: []const SchemaFieldHint) SchemaSpec {
    return .{ .fields = fields, .field_hints = field_hints };
}

/// Creates a compact output schema declaration.
pub fn outputSchema(shape: OutputSchemaShape) OutputSchemaSpec {
    return .{ .shape = shape };
}

/// Resolves a field hint, falling back to conventional defaults by field name.
pub fn hintFor(spec: SchemaSpec, field: SchemaField) FieldHint {
    for (spec.field_hints) |override| {
        if (std.mem.eql(u8, override.field_name, field[0])) return override.hint;
    }
    return defaultHintFor(field);
}

/// Supplies common defaults for shared argument names.
/// Each branch covers a conventional field name used across multiple tool definitions.
/// The final fallback emits a minimal hint so catalog rendering never receives null.
fn defaultHintFor(field: SchemaField) FieldHint {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const name = field[0];
    if (std.mem.eql(u8, name, "file")) return .{ .description = "Workspace-relative source file path.", .path_kind = "input_file" };
    if (std.mem.eql(u8, name, "path")) return .{ .description = "Workspace-relative path.", .path_kind = "input_path" };
    if (std.mem.eql(u8, name, "output")) return .{ .description = "Workspace-relative output path.", .path_kind = "output_path" };
    if (std.mem.eql(u8, name, "input")) return .{ .description = "Workspace-relative input artifact path.", .path_kind = "input_file" };
    if (std.mem.eql(u8, name, "before")) return .{ .description = "Workspace-relative baseline input path.", .path_kind = "input_file" };
    if (std.mem.eql(u8, name, "after")) return .{ .description = "Workspace-relative comparison input path.", .path_kind = "input_file" };
    if (std.mem.eql(u8, name, "from")) return .{ .description = "Workspace-relative source file used to resolve a relative import.", .path_kind = "input_file" };
    if (std.mem.eql(u8, name, "content")) return .{ .description = "Complete source text to preview, analyze, or sync in memory." };
    if (std.mem.eql(u8, name, "job_id")) return .{ .description = "Job id returned by zigars_job_start." };
    if (std.mem.eql(u8, name, "cursor")) return .{ .description = "Pagination cursor: the cursor value from the previous page; omit for the first page." };
    if (std.mem.eql(u8, name, "diff")) return .{ .description = "Unified diff text; changed files are taken from its +++/--- file headers." };
    if (std.mem.eql(u8, name, "changed_files")) return .{ .description = "Changed workspace-relative file paths.", .items = string_items, .list_encoding = .separated_text };
    if (std.mem.eql(u8, name, "edits")) return .{ .description = "Whole-file replacements, one {file, content} object per file.", .items = edit_items, .list_encoding = .json_text };
    if (std.mem.eql(u8, name, "expected_preimages")) return .{ .description = "File identities returned by zigars_patch_session_create or zigars_patch_session_preview; apply refuses a file whose current identity differs.", .items = preimage_items, .list_encoding = .json_text };
    if (std.mem.eql(u8, name, "zlint_findings")) return .{ .description = "ZLint findings: the findings array from zig_zlint.", .items = lint_finding_items, .list_encoding = .json_text };
    if (std.mem.eql(u8, name, "zwanzig_findings")) return .{ .description = "zwanzig findings: the findings array from zig_zwanzig.", .items = lint_finding_items, .list_encoding = .json_text };
    if (std.mem.eql(u8, name, "findings")) return .{ .description = "Normalized lint findings, as returned by zig_zlint or zig_zwanzig.", .items = lint_finding_items, .list_encoding = .json_text };
    if (std.mem.eql(u8, name, "apply")) return .{ .description = "Must be true before a tool writes source or workspace artifacts.", .default_bool = false };
    if (std.mem.eql(u8, name, "timeout_ms")) return standard_timeout_hint;
    if (std.mem.eql(u8, name, "max_bytes")) return .{ .description = "Maximum bytes to read from a bounded artifact or document (at most 4 MiB).", .default_int = 65536, .minimum = 1, .maximum = max_read_bytes };
    if (std.mem.eql(u8, name, "token_budget")) return .{ .description = "Approximate output token budget for result-shape planning.", .minimum = 1 };
    if (std.mem.eql(u8, name, "wait_ms")) return .{ .description = "How long to wait for asynchronous ZLS diagnostics.", .default_int = 500, .minimum = 0 };
    if (std.mem.eql(u8, name, "limit")) return .{ .description = "Maximum number of records to return.", .minimum = 1, .maximum = max_result_limit };
    if (std.mem.eql(u8, name, "line") or std.mem.eql(u8, name, "start_line") or std.mem.eql(u8, name, "end_line")) return .{ .description = "Zero-based line number.", .minimum = 0 };
    if (std.mem.eql(u8, name, "character") or std.mem.eql(u8, name, "start_char") or std.mem.eql(u8, name, "end_char")) return .{ .description = "Zero-based UTF-16 character offset.", .minimum = 0 };
    if (std.mem.eql(u8, name, "args")) return .{ .description = "Extra whitespace-split argv fragments. zigars does not invoke a shell." };

    if (std.mem.eql(u8, name, "client")) return .{ .description = "Agent/client profile.", .default_string = "generic", .enum_values = &client_names };

    if (std.mem.eql(u8, name, "probe_backends") or std.mem.eql(u8, name, "probe_managers")) return .{ .description = "Run extra backend probes instead of using cheap static checks.", .default_bool = false };
    if (std.mem.eql(u8, name, "include_hashes")) return .{ .description = "Include bounded artifact hashes where practical.", .default_bool = true };
    if (std.mem.eql(u8, name, "include_clean_tree")) return .{ .description = "Run a bounded git clean-tree check as part of the report.", .default_bool = false };
    if (std.mem.eql(u8, name, "include_none")) return .{ .description = "Include tools whose risk level is none.", .default_bool = false };
    if (std.mem.eql(u8, name, "include_configured_paths")) return .{ .description = "Include the server's currently configured backend paths in setup catalog output.", .default_bool = true };
    if (std.mem.eql(u8, name, "refresh")) return .{ .description = "Rebuild the cached workspace index.", .default_bool = false };
    if (std.mem.eql(u8, name, "stop_on_failure")) return .{ .description = "Stop validation after the first failed phase.", .default_bool = false };
    if (std.mem.eql(u8, name, "include_declaration")) return .{ .description = "Include the declaration location in reference results.", .default_bool = true };
    // Only the zflame renderers take a boolean `hash`; a string `hash` (a
    // package hash) must declare its own hint instead of inheriting this one.
    if (std.mem.eql(u8, name, "hash") and std.mem.eql(u8, field[1], "boolean")) return .{ .description = "Enable zflame hash coloring when supported.", .default_bool = false };
    // No generic fallback: a field without an explicit or conventional hint
    // gets an empty description, which the manifest aggregate rejects at
    // compile time ("needs a description").
    return .{ .description = "" };
}

/// Returns the declared boolean default for a field, or the caller fallback.
pub fn boolDefault(spec: SchemaSpec, name: []const u8, fallback: bool) bool {
    const field = findField(spec, name) orelse return fallback;
    const hint = hintFor(spec, field);
    return hint.default_bool orelse fallback;
}

/// Returns the declared integer default for a field, or the caller fallback.
pub fn intDefault(spec: SchemaSpec, name: []const u8, fallback: i64) i64 {
    const field = findField(spec, name) orelse return fallback;
    const hint = hintFor(spec, field);
    return hint.default_int orelse fallback;
}

/// Finds a schema field by name without allocating.
fn findField(spec: SchemaSpec, name: []const u8) ?SchemaField {
    for (spec.fields) |field| {
        if (std.mem.eql(u8, field[0], name)) return field;
    }
    return null;
}
