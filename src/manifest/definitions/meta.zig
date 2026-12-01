//! Tool definitions for the profile-independent meta-tools in the `discovery`
//! group. Every `--profile` registers both, so a client on the small default
//! surface can still find any manifest tool (`zigars_tool_search`) and run a
//! read-only one by name (`zigars_tool_call`). The registered tools/list stays
//! fixed for the life of the process; these tools never register anything.
//!
//! Both are honestly read-only: the search reads manifest metadata, and the
//! call dispatches only tools whose derived readOnlyHint is true (no writes,
//! LSP-state mutation, project code, caller commands, or backend processes),
//! refusing everything else before it runs.
const std = @import("std");
const types = @import("../types.zig");
const tool_search = @import("../../domain/tool_search.zig");

const fieldHint = types.fieldHint;
const schemaWithHints = types.schemaWithHints;
const tool = types.tool;

/// Every `ToolGroup` name, for the `group` filter enum. Private: every public
/// declaration in a definitions file is a tool.
const group_names: []const []const u8 = blk: {
    const names = std.meta.fieldNames(types.ToolGroup);
    var result: [names.len][]const u8 = undefined;
    for (names, 0..) |name, index| result[index] = name;
    const final = result;
    break :blk &final;
};

/// Search every manifest tool, including ones the active profile does not register.
pub const zigars_tool_search = tool(.{
    .title = "Tool Search",
    .description = "Search every zigars tool by keyword, name, or group, including tools the active --profile does not register. Returns each match's name, title, description, inputSchema, annotations, group, whether it is registered, the smallest --profile that registers it, and whether zigars_tool_call can run it.",
    .input_schema = schemaWithHints(&.{
        .{ "query", "string", false },
        .{ "group", "string", false },
        .{ "limit", "integer", false },
    }, &.{
        fieldHint("query", .{ .description = "Space-separated keywords; every keyword must match the tool name, description, group, or group keywords (case-insensitive). Omit to list tools in manifest order." }),
        fieldHint("group", .{ .description = "Only return tools in this manifest group.", .enum_values = group_names }),
        fieldHint("limit", .{ .description = "Maximum number of tools to return.", .default_int = tool_search.default_limit, .minimum = 1, .maximum = tool_search.max_limit }),
    }),
    .read_only = true,
    .group = .discovery,
    .plan = .{ .pure_analysis = "Manifest lookup over every tool in every profile; does not execute backends, run tools, or mutate workspace state." },
});

/// Run a read-only manifest tool by name, even when the active profile does not register it.
pub const zigars_tool_call = tool(.{
    .title = "Tool Call",
    .description = "Run a read-only zigars tool by name with its arguments, including one the active --profile does not register, through the same argument validation, timeouts, and error envelopes as a direct call. Refuses, without running it, any tool that writes, mutates ZLS state, or runs project code, user commands, or backends; the structured error names the --profile that registers it.",
    .input_schema = schemaWithHints(&.{
        .{ "name", "string", true },
        .{ "arguments", "object", false },
    }, &.{
        fieldHint("name", .{ .description = "Exact tool name, as returned by zigars_tool_search." }),
        fieldHint("arguments", .{ .description = "Arguments object for the named tool, validated against that tool's inputSchema." }),
    }),
    .read_only = true,
    .group = .discovery,
    .plan = .{ .pure_analysis = "Dispatches only tools whose readOnlyHint is true (no writes, ZLS-state mutation, project code, user commands, or backends) and refuses every other tool before it runs." },
});
