//! Pins `zigars_tool_search` matching: every keyword must match, the name
//! outranks group, group keywords, and description, comparison ignores case,
//! and an empty query matches everything with score 0.
const std = @import("std");
const subject = @import("tool_search.zig");

const build_graph: subject.Candidate = .{
    .name = "zig_build_graph",
    .description = "Summarize build.zig steps, modules, and artifacts.",
    .group = "static_analysis",
    .group_keywords = &.{ "build graph", "imports" },
};

test "empty query matches every candidate with score zero" {
    try std.testing.expectEqual(@as(?u32, 0), subject.score("", build_graph));
    try std.testing.expectEqual(@as(?u32, 0), subject.score("  , ", build_graph));
}

test "every keyword must match some field" {
    try std.testing.expect(subject.score("build graph", build_graph) != null);
    try std.testing.expect(subject.score("build flamegraph", build_graph) == null);
    try std.testing.expect(subject.score("nothing", build_graph) == null);
}

test "field strength orders matches" {
    const by_name = subject.score("graph", build_graph).?;
    const by_group = subject.score("static", build_graph).?;
    const by_keyword = subject.score("imports", build_graph).?;
    const by_description = subject.score("artifacts", build_graph).?;
    try std.testing.expect(by_name > by_group);
    try std.testing.expect(by_group > by_keyword);
    try std.testing.expect(by_keyword > by_description);
}

test "exact name query scores highest and matching ignores case" {
    const exact = subject.score("zig_build_graph", build_graph).?;
    const partial = subject.score("zig_build", build_graph).?;
    try std.testing.expect(exact > partial);
    try std.testing.expectEqual(exact, subject.score("ZIG_BUILD_GRAPH", build_graph).?);
    try std.testing.expect(subject.score("BUILD,Graph", build_graph) != null);
}

test "keywords beyond the cap are ignored" {
    var query: std.ArrayList(u8) = .empty;
    defer query.deinit(std.testing.allocator);
    for (0..subject.max_keywords) |_| try query.appendSlice(std.testing.allocator, "graph ");
    // The keyword after the cap would not match, but it is never examined.
    try query.appendSlice(std.testing.allocator, "unmatched");
    try std.testing.expect(subject.score(query.items, build_graph) != null);
}
