//! Profile-independent meta-tools. `zigars_tool_search` searches every
//! manifest tool, registered or not, and `zigars_tool_call` runs a read-only
//! one by name. Every `--profile` registers both, so a client on the small
//! default surface keeps reach to the whole catalog while tools/list stays
//! fixed for the life of the process (MCP 2026-07-28 forbids a list that
//! varies per connection or as a side effect of other requests).
//!
//! The call tool dispatches only tools for which
//! `manifest.callableViaToolCall` holds: the derived readOnlyHint is true, so
//! the tool writes nothing and runs no project code, user command, or backend.
//! A client may auto-approve such a tool anyway, so the meta-call bypasses no
//! permission prompt. Anything else is refused before it runs with a
//! structured error naming the `--profile` that registers it.
const std = @import("std");
const mcp = @import("mcp");

const manifest = @import("../../manifest/mod.zig");
const mcp_args = @import("args.zig");
const mcp_errors = @import("errors.zig");
const mcp_result = @import("result.zig");
const registry = @import("registry.zig");
const schema_projection = @import("schema.zig");
const tool_search = @import("../../domain/tool_search.zig");

const search_tool_name = "zigars_tool_search";
const call_tool_name = "zigars_tool_call";

/// Returns the profile the runtime registered. Runtimes without a
/// `config.profile` (test fixtures) report the default profile.
pub fn activeProfile(runtime: anytype) manifest.ToolProfile {
    const Runtime = @typeInfo(@TypeOf(runtime)).pointer.child;
    if (comptime @hasField(Runtime, "config")) {
        if (comptime @hasField(@TypeOf(runtime.config), "profile")) return runtime.config.profile;
    }
    return manifest.profiles.default_profile;
}

/// Returns the `zigars_tool_search` handler for a runtime type.
pub fn searchHandler(comptime RuntimePtr: type) registry.ToolHandler(RuntimePtr) {
    return struct {
        /// Searches the manifest on behalf of the registered runtime's profile.
        fn call(runtime: RuntimePtr, allocator: std.mem.Allocator, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
            return search(allocator, activeProfile(runtime), args);
        }
    }.call;
}

/// Returns the `zigars_tool_call` handler for a runtime type. `Resolver` must
/// declare `pub fn resolve(comptime id: manifest.ToolId) registry.ToolHandler(RuntimePtr)`
/// returning the same handler registration uses for that tool; it is asked
/// only for tools the meta-call may run.
pub fn callHandler(comptime RuntimePtr: type, comptime Resolver: type) registry.ToolHandler(RuntimePtr) {
    const table = comptime dispatchTable(RuntimePtr, Resolver);
    return struct {
        /// Validates and dispatches one meta-call.
        fn call(runtime: RuntimePtr, allocator: std.mem.Allocator, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
            const name = argString(args, "name") orelse return mcp_errors.missingArgument(allocator, call_tool_name, "name", "string");
            const entry = manifest.findEntry(name) orelse return unknownTool(allocator, name);
            const handler = table[@backingInt(entry.id)] orelse return refuse(allocator, entry, activeProfile(runtime));
            // The same argument pipeline a direct tools/call runs: manifest
            // validation (its envelope names the requested tool, not the
            // meta-call), then array arguments rewritten into the legacy
            // string form the handler parses. `allocator` is the per-call
            // arena the registry wrapper received.
            const call_args = switch (try mcp_args.prepareToolArgs(allocator, entry.meta, innerArguments(args))) {
                .rejected => |validation_error| return validation_error,
                .ready => |ready| ready,
            };
            return handler(runtime, allocator, call_args);
        }
    }.call;
}

/// Comptime table of the handlers `zigars_tool_call` may run, indexed by
/// `ToolId`; null for every tool it refuses.
fn dispatchTable(comptime RuntimePtr: type, comptime Resolver: type) [manifest.entries.len]?registry.ToolHandler(RuntimePtr) {
    @setEvalBranchQuota(1_000_000);
    var table: [manifest.entries.len]?registry.ToolHandler(RuntimePtr) = @splat(null);
    for (manifest.entries) |entry| {
        if (manifest.callableViaToolCall(entry.id)) table[@backingInt(entry.id)] = Resolver.resolve(entry.id);
    }
    return table;
}

/// One search hit: the manifest entry index and its match score.
const Match = struct {
    index: usize,
    score: u32,
};

/// Orders hits by descending score, then manifest order.
fn matchLessThan(_: void, left: Match, right: Match) bool {
    if (left.score != right.score) return left.score > right.score;
    return left.index < right.index;
}

/// Runs `zigars_tool_search` for a server registered with `active`. The
/// registry wrapper has already validated the arguments against the schema;
/// the group check below also guards direct callers.
pub fn search(allocator: std.mem.Allocator, active: manifest.ToolProfile, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    const query = argString(args, "query") orelse "";
    const group_text = argString(args, "group");
    const group: ?manifest.ToolGroup = if (group_text) |text| std.meta.stringToEnum(manifest.ToolGroup, text) orelse
        return mcp_errors.invalidArgument(allocator, search_tool_name, "group", "manifest tool group", text, "Call zigars_tool_search without group, or use a group name from its inputSchema enum.") else null;
    const limit: usize = @intCast(std.math.clamp(argInt(args, "limit") orelse tool_search.default_limit, 1, tool_search.max_limit));

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const value = searchValue(arena.allocator(), active, query, group, limit) catch return error.OutOfMemory;
    return mcp_result.structured(allocator, value);
}

/// Builds the search result JSON in `scratch` (an arena; nothing is freed
/// individually).
fn searchValue(
    scratch: std.mem.Allocator,
    active: manifest.ToolProfile,
    query: []const u8,
    group: ?manifest.ToolGroup,
    limit: usize,
) !std.json.Value {
    var matches: std.ArrayList(Match) = .empty;
    for (manifest.entries, 0..) |entry, index| {
        if (group) |wanted| if (entry.group != wanted) continue;
        const score = tool_search.score(query, .{
            .name = entry.name,
            .description = entry.meta.description,
            .group = manifest.groupName(entry.group),
            .group_keywords = manifest.groupKeywords(entry.group),
        }) orelse continue;
        try matches.append(scratch, .{ .index = index, .score = score });
    }
    std.mem.sort(Match, matches.items, {}, matchLessThan);
    const returned = @min(limit, matches.items.len);

    var tools = std.json.Array.init(scratch);
    for (matches.items[0..returned]) |match| try tools.append(try toolValue(scratch, manifest.entries[match.index], active));

    var obj: std.json.ObjectMap = .empty;
    try obj.put(scratch, "kind", .{ .string = search_tool_name });
    try obj.put(scratch, "ok", .{ .bool = true });
    try obj.put(scratch, "query", .{ .string = query });
    try obj.put(scratch, "group", if (group) |value| .{ .string = manifest.groupName(value) } else .null);
    try obj.put(scratch, "active_profile", .{ .string = manifest.profiles.profileName(active) });
    try obj.put(scratch, "catalog_tool_count", .{ .integer = @intCast(manifest.entries.len) });
    try obj.put(scratch, "total_matches", .{ .integer = @intCast(matches.items.len) });
    try obj.put(scratch, "returned", .{ .integer = @intCast(returned) });
    try obj.put(scratch, "truncated", .{ .bool = returned < matches.items.len });
    try obj.put(scratch, "tools", .{ .array = tools });
    try obj.put(scratch, "resolution", .{ .string = "Call a tool with registered=true directly. Run one with callable_via_tool_call=true through zigars_tool_call {\"name\":...,\"arguments\":{...}}. Any other tool needs zigars restarted with --profile set to its profile (or a larger one)." });
    return .{ .object = obj };
}

/// One search hit as JSON: the tools/list fields plus profile metadata.
fn toolValue(scratch: std.mem.Allocator, entry: manifest.ToolEntry, active: manifest.ToolProfile) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(scratch, "name", .{ .string = entry.name });
    // The same human-readable title registration advertises in tools/list.
    try obj.put(scratch, "title", .{ .string = entry.meta.title });
    try obj.put(scratch, "description", .{ .string = entry.meta.description });
    try obj.put(scratch, "group", .{ .string = manifest.groupName(entry.group) });
    try obj.put(scratch, "inputSchema", try inputSchemaValue(scratch, entry.meta.input_schema));
    try obj.put(scratch, "annotations", try annotationsValue(scratch, registry.annotationsFor(entry.meta)));
    try obj.put(scratch, "registered", .{ .bool = manifest.idInProfile(entry.id, active) });
    try obj.put(scratch, "profile", .{ .string = manifest.profiles.profileName(manifest.minimalProfileFor(entry.id)) });
    try obj.put(scratch, "callable_via_tool_call", .{ .bool = manifest.callableViaToolCall(entry.id) });
    return .{ .object = obj };
}

/// Projects a manifest input schema exactly as tools/list serializes it.
fn inputSchemaValue(scratch: std.mem.Allocator, spec: manifest.tooling.SchemaSpec) !std.json.Value {
    return schema_projection.buildInputSchema(scratch, spec);
}

/// Serializes tool annotations with the same keys tools/list uses.
fn annotationsValue(scratch: std.mem.Allocator, annotations: mcp.tools.ToolAnnotations) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(scratch, "readOnlyHint", .{ .bool = annotations.readOnlyHint });
    try obj.put(scratch, "destructiveHint", .{ .bool = annotations.destructiveHint });
    try obj.put(scratch, "idempotentHint", .{ .bool = annotations.idempotentHint });
    try obj.put(scratch, "openWorldHint", .{ .bool = annotations.openWorldHint });
    return .{ .object = obj };
}

/// The `arguments` object to hand the dispatched tool, or null when absent.
/// The registry wrapper has already rejected a non-object `arguments`.
fn innerArguments(args: ?std.json.Value) ?std.json.Value {
    const obj = switch (args orelse return null) {
        .object => |object| object,
        else => return null,
    };
    return obj.get("arguments");
}

/// Structured argument error for a name that is not a manifest tool. A
/// retired id gets its replacement call from the migration table instead.
fn unknownTool(allocator: std.mem.Allocator, name: []const u8) mcp.tools.ToolError!mcp.tools.ToolResult {
    if (manifest.migrations.find(name)) |migration| return retiredTool(allocator, migration);
    return mcp_errors.result(allocator, .{
        .kind = "argument_error",
        .tool = call_tool_name,
        .operation = "dispatch_tool",
        .phase = "resolve_tool",
        .code = "unknown_tool",
        .category = "argument",
        .resolution = "Call zigars_tool_search to find the exact tool name, then retry zigars_tool_call with it.",
        .details = &.{
            .{ .key = "field", .value = .{ .string = "name" } },
            .{ .key = "expected", .value = .{ .string = "manifest tool name" } },
            .{ .key = "actual", .value = .{ .string = name } },
        },
    });
}

/// Structured argument error for a retired tool id, naming the replacement
/// call (tool and selector arguments) the same way a direct tools/call of
/// the retired id does (see server/retired_tools.zig).
fn retiredTool(allocator: std.mem.Allocator, migration: manifest.migrations.Migration) mcp.tools.ToolError!mcp.tools.ToolResult {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    // The table's selector arguments are compact JSON pinned by manifest tests.
    const replacement_arguments = std.json.parseFromSliceLeaky(std.json.Value, scratch, migration.replacement_args, .{}) catch return error.OutOfMemory;
    const resolution = (if (migration.replacement) |replacement|
        std.fmt.allocPrint(scratch, "{s} was retired; call {s} with {s} instead (directly, or through zigars_tool_call when it is read-only). {s}", .{ migration.old, replacement, migration.replacement_args, migration.note })
    else
        std.fmt.allocPrint(scratch, "{s} was retired. {s}", .{ migration.old, migration.note })) catch return error.OutOfMemory;
    return mcp_errors.result(allocator, .{
        .kind = "argument_error",
        .tool = call_tool_name,
        .operation = "dispatch_tool",
        .phase = "resolve_tool",
        .code = "retired_tool",
        .category = "argument",
        .resolution = resolution,
        .details = &.{
            .{ .key = "field", .value = .{ .string = "name" } },
            .{ .key = "expected", .value = .{ .string = "manifest tool name" } },
            .{ .key = "actual", .value = .{ .string = migration.old } },
            .{ .key = "retired_tool", .value = .{ .string = migration.old } },
            .{ .key = "replacement", .value = if (migration.replacement) |replacement| .{ .string = replacement } else .null },
            .{ .key = "replacement_arguments", .value = replacement_arguments },
            .{ .key = "note", .value = .{ .string = migration.note } },
            .{ .key = "migration_guide", .value = .{ .string = "docs/tool-migration.md" } },
        },
    });
}

/// Structured refusal for a tool the meta-call must not run. It names the
/// smallest `--profile` that registers the tool, whether this server already
/// registers it (then the client should call it directly, under its own
/// permission prompt), and the capabilities that make it ineligible.
fn refuse(allocator: std.mem.Allocator, entry: manifest.ToolEntry, active: manifest.ToolProfile) mcp.tools.ToolError!mcp.tools.ToolResult {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const required = manifest.minimalProfileFor(entry.id);
    const registered = manifest.idInProfile(entry.id, active);
    const required_name = manifest.profiles.profileName(required);
    const restart_argument = std.fmt.allocPrint(scratch, "--profile {s}", .{required_name}) catch return error.OutOfMemory;
    const blocking = blockingCapabilities(scratch, entry) catch return error.OutOfMemory;

    const self_call = entry.id == .zigars_tool_call;
    const code = if (self_call) "recursive_tool_call" else if (registered) "tool_requires_direct_call" else "tool_requires_profile";
    const resolution = (if (self_call)
        std.fmt.allocPrint(scratch, "zigars_tool_call cannot dispatch itself; pass the target tool's name directly.", .{})
    else if (registered)
        std.fmt.allocPrint(scratch, "{s} is registered by this server (--profile {s}); call it directly so the client's permission prompt applies. zigars_tool_call runs only read-only tools.", .{ entry.name, manifest.profiles.profileName(active) })
    else
        std.fmt.allocPrint(scratch, "{s} can write, change ZLS state, or run project code, user commands, or backends, so zigars_tool_call will not run it. Restart zigars with {s}{s} to register it, then call it directly so the client's permission prompt applies.", .{ entry.name, restart_argument, if (required == .full) "" else " (or a larger profile)" })) catch return error.OutOfMemory;

    return mcp_errors.result(allocator, .{
        .tool = call_tool_name,
        .operation = "dispatch_tool",
        .phase = "check_tool_call_policy",
        .code = code,
        .category = "permission",
        .resolution = resolution,
        .details = &.{
            .{ .key = "requested_tool", .value = .{ .string = entry.name } },
            .{ .key = "registered", .value = .{ .bool = registered } },
            .{ .key = "active_profile", .value = .{ .string = manifest.profiles.profileName(active) } },
            .{ .key = "required_profile", .value = .{ .string = required_name } },
            .{ .key = "restart_argument", .value = .{ .string = restart_argument } },
            .{ .key = "read_only_hint", .value = .{ .bool = manifest.readOnlyHintFor(entry.meta) } },
            .{ .key = "blocking_capabilities", .value = blocking },
        },
    });
}

/// Risk capabilities that keep a tool out of the meta-call, as a JSON array
/// owned by `scratch`.
fn blockingCapabilities(scratch: std.mem.Allocator, entry: manifest.ToolEntry) !std.json.Value {
    var names = std.json.Array.init(scratch);
    const risk = entry.risk;
    if (!entry.meta.read_only) try names.append(.{ .string = "not_read_only" });
    if (risk.writes_source) try names.append(.{ .string = "writes_source" });
    if (risk.writes_artifacts) try names.append(.{ .string = "writes_artifacts" });
    if (risk.mutates_lsp_state) try names.append(.{ .string = "mutates_lsp_state" });
    if (risk.executes_project_code) try names.append(.{ .string = "executes_project_code" });
    if (risk.executes_user_command) try names.append(.{ .string = "executes_user_command" });
    if (risk.executes_backend) try names.append(.{ .string = "executes_backend" });
    return .{ .array = names };
}

/// Reads a string argument, or null when absent or not a string.
fn argString(args: ?std.json.Value, name: []const u8) ?[]const u8 {
    const obj = switch (args orelse return null) {
        .object => |object| object,
        else => return null,
    };
    return switch (obj.get(name) orelse return null) {
        .string => |text| text,
        else => null,
    };
}

/// Reads an integer argument, or null when absent or not an integer.
fn argInt(args: ?std.json.Value, name: []const u8) ?i64 {
    const obj = switch (args orelse return null) {
        .object => |object| object,
        else => return null,
    };
    return switch (obj.get(name) orelse return null) {
        .integer => |value| value,
        else => null,
    };
}
