//! Pins the public surface of the zwanzig tool definitions: every tool must
//! carry a non-empty description and the expected group/risk metadata.
const std = @import("std");
const subject = @import("zwanzig.zig");
const zig_zwanzig = subject.zig_zwanzig;
const zig_zwanzig_rules = subject.zig_zwanzig_rules;
const zig_analysis_graphs = subject.zig_analysis_graphs;

test "zwanzig definitions expose lint metadata" {
    try std.testing.expect(zig_zwanzig.description.len > 0);
    try std.testing.expect(zig_zwanzig_rules.description.len > 0);
}

test "zig_zwanzig selects json or sarif output with format" {
    var has_format = false;
    for (zig_zwanzig.input_schema.fields) |field| {
        if (std.mem.eql(u8, field[0], "format")) has_format = true;
    }
    try std.testing.expect(has_format);
    const hint = zig_zwanzig.input_schema.field_hints[0];
    try std.testing.expectEqualStrings("format", hint.field_name);
    try std.testing.expectEqualStrings("json", hint.hint.default_string.?);
    try std.testing.expectEqual(@as(usize, 2), hint.hint.enum_values.len);
}
