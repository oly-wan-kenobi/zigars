//! Pins the release-intelligence contracts: the plan keeps its seven required
//! evidence checks in order, draft notes apply public section labels, and the
//! evidence pack preserves its seven provided/absent pointer slots.
const std = @import("std");

const release_intelligence = @import("release_intelligence.zig");

test "release plan use case keeps required evidence checklist ordering" {
    var result = try release_intelligence.plan(std.testing.allocator, .{
        .validation = "ok",
        .ci = "ok",
        .api = "ok",
        .docs = "ok",
        .dependencies = "ok",
        .security = "ok",
        .changelog = "ok",
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.release_blocked);
    try std.testing.expectEqual(@as(usize, 7), result.checks.items.len);
    try std.testing.expectEqualStrings("validation", result.checks.items[0].name);
    try std.testing.expectEqualStrings("release notes review", result.checks.items[6].verify_with);
}

test "release notes use case applies public section labels" {
    var draft = try release_intelligence.draftNotes(std.testing.allocator, .{
        .version = "2.0.0",
        .changes = "New release flow.",
        .security = "Reviewed scanner limitations.",
    });
    defer draft.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), draft.sections.items.len);
    try std.testing.expectEqualStrings("Changes", draft.sections.items[0].title);
    try std.testing.expectEqualStrings("Security", draft.sections.items[1].title);
    try std.testing.expect(std.mem.indexOf(u8, draft.markdown, "Reviewed scanner limitations.") != null);
}

test "evidence pack use case preserves seven public pointer slots" {
    var pack = try release_intelligence.evidencePack(std.testing.allocator, .{
        .validation = "zig build test passed",
    });
    defer pack.deinit(std.testing.allocator);

    try std.testing.expect(pack.ready_for_release_review);
    try std.testing.expectEqual(@as(usize, 7), pack.evidence.items.len);
    try std.testing.expect(pack.evidence.items[0].provided);
    try std.testing.expect(!pack.evidence.items[6].provided);
}

test "release plan use case blocks on failing CI and blank validation" {
    var result = try release_intelligence.plan(std.testing.allocator, .{
        .validation = " ",
        .ci = "FAILED: 12 jobs red",
        .api = "x",
        .docs = "x",
        .dependencies = "x",
        .security = "x",
        .changelog = "x",
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(result.release_blocked);
    try std.testing.expectEqualStrings("missing", result.checks.items[0].status);
    try std.testing.expectEqualStrings("failing", result.checks.items[1].status);

    // Failing CI alone is enough to block, even with every slot filled.
    var failing_ci = try release_intelligence.plan(std.testing.allocator, .{
        .validation = "ok",
        .ci = "{\"ok\":false,\"failure_count\":3}",
        .api = "ok",
        .docs = "ok",
        .dependencies = "ok",
        .security = "ok",
        .changelog = "Fixed an error message.",
    });
    defer failing_ci.deinit(std.testing.allocator);
    try std.testing.expect(failing_ci.release_blocked);
    try std.testing.expectEqualStrings("observed", failing_ci.checks.items[6].status);
}

test "semver use case does not read an unchanged api diff or a negated changelog as breaking" {
    const unchanged = try release_intelligence.suggestSemver(std.testing.allocator, .{ .api_diff = "{\"ok\":true,\"added\":[],\"removed\":[],\"changed\":[],\"breaking_change_risk\":false}" });
    try std.testing.expectEqualStrings("patch", unchanged.bump.text());
    const negated = try release_intelligence.suggestSemver(std.testing.allocator, .{ .changelog = "No breaking changes. Fixed typo." });
    try std.testing.expectEqualStrings("patch", negated.bump.text());
    const breaking = try release_intelligence.suggestSemver(std.testing.allocator, .{ .api_diff = "{\"breaking_change_risk\":true,\"removed\":[{\"name\":\"init\"}]}" });
    try std.testing.expectEqualStrings("major", breaking.bump.text());
}

test "evidence pack use case is not ready without evidence" {
    var pack = try release_intelligence.evidencePack(std.testing.allocator, .{});
    defer pack.deinit(std.testing.allocator);
    try std.testing.expect(!pack.ready_for_release_review);
    try std.testing.expectEqual(@as(usize, 0), release_intelligence.providedCount(pack));
    try std.testing.expectEqual(@as(usize, 7), pack.evidence.items.len);
}
