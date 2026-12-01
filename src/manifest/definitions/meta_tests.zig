//! Pins the meta-tool definitions: both are read-only discovery tools with no
//! risk flags (so every profile registers them and their MCP hints are
//! read-only, idempotent, and non-destructive), and the call tool requires a
//! tool name.
const std = @import("std");
const subject = @import("meta.zig");
const zigars_tool_search = subject.zigars_tool_search;
const zigars_tool_call = subject.zigars_tool_call;

test "meta definitions are read-only discovery tools without risk flags" {
    inline for (.{ zigars_tool_search, zigars_tool_call }) |definition| {
        try std.testing.expect(definition.description.len > 0);
        try std.testing.expect(definition.read_only);
        try std.testing.expectEqual(.discovery, definition.group);
        try std.testing.expectEqualDeep(@import("../types.zig").ToolRisk{}, definition.risk);
    }
}

test "zigars_tool_call requires the tool name and takes an arguments object" {
    const fields = zigars_tool_call.input_schema.fields;
    try std.testing.expectEqualStrings("name", fields[0][0]);
    try std.testing.expect(fields[0][2]);
    try std.testing.expectEqualStrings("arguments", fields[1][0]);
    try std.testing.expectEqualStrings("object", fields[1][1]);
    try std.testing.expect(!fields[1][2]);
}

test "zigars_tool_search group filter lists every tool group" {
    const types = @import("../types.zig");
    const hint = types.tooling.hintFor(zigars_tool_search.input_schema, zigars_tool_search.input_schema.fields[1]);
    try std.testing.expectEqual(std.meta.fieldNames(types.ToolGroup).len, hint.enum_values.len);
    try std.testing.expectEqualStrings("discovery", hint.enum_values[0]);
}
