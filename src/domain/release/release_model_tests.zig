//! Behavioral tests for release_model: evidence-check blocking, semver suggestion
//! heuristics, release-note drafting, evidence pack assembly, and allocation-failure cleanup.

const std = @import("std");

const release_model = @import("release_model.zig");

test "release plan classifies missing evidence without claiming skipped checks passed" {
    var plan = try release_model.buildReleasePlan(std.testing.allocator, &.{
        .{ .name = "validation", .text = " tests passed ", .verify_with = "zig build test" },
        .{ .name = "ci", .text = null, .verify_with = "zig_ci_ingest" },
    });
    defer plan.deinit(std.testing.allocator);

    try std.testing.expect(plan.release_blocked);
    try std.testing.expect(plan.checks.items[0].observed);
    try std.testing.expectEqualStrings("observed", plan.checks.items[0].status);
    try std.testing.expectEqualStrings("tests passed", plan.checks.items[0].summary.?);
    try std.testing.expect(!plan.checks.items[1].observed);
    try std.testing.expectEqualStrings("missing", plan.checks.items[1].status);
}

test "semver suggestion is conservative over supplied textual evidence" {
    try std.testing.expectEqual(release_model.SemverBump.major, (try release_model.suggestSemver(std.testing.allocator, "{\"breaking_change_risk\":true}", "", "")).bump);
    try std.testing.expectEqual(release_model.SemverBump.minor, (try release_model.suggestSemver(std.testing.allocator, "", "Added docs capability", "")).bump);
    try std.testing.expectEqual(release_model.SemverBump.patch, (try release_model.suggestSemver(std.testing.allocator, "", "Fixed typo", "")).bump);
}

test "semver suggestion reads api diff fields and ignores negated wording" {
    // An API diff that says nothing changed: its key names ("removed", "added") are not findings.
    const unchanged = try release_model.suggestSemver(std.testing.allocator, "{\"ok\":true,\"added\":[],\"removed\":[],\"changed\":[],\"breaking_change_risk\":false}", "", "");
    try std.testing.expectEqual(release_model.SemverBump.patch, unchanged.bump);
    try std.testing.expectEqual(release_model.ApiDiffEvidence.structured, unchanged.api_diff);

    try std.testing.expectEqual(release_model.SemverBump.major, (try release_model.suggestSemver(std.testing.allocator, "{\"added\":[],\"removed\":[{\"name\":\"init\"}],\"changed\":[]}", "", "")).bump);
    try std.testing.expectEqual(release_model.SemverBump.major, (try release_model.suggestSemver(std.testing.allocator, "{\"removed\":[],\"changed\":[{\"name\":\"init\"}]}", "", "")).bump);
    try std.testing.expectEqual(release_model.SemverBump.minor, (try release_model.suggestSemver(std.testing.allocator, "{\"added\":[{\"name\":\"reset\"}],\"removed\":[],\"changed\":[],\"breaking_change_risk\":false}", "", "")).bump);

    // Negated statements are not evidence of the thing they deny.
    try std.testing.expectEqual(release_model.SemverBump.patch, (try release_model.suggestSemver(std.testing.allocator, "", "No breaking changes. Fixed typo.", "")).bump);
    try std.testing.expectEqual(release_model.SemverBump.patch, (try release_model.suggestSemver(std.testing.allocator, "", "", "Nothing was removed; this is not a breaking change.")).bump);
    try std.testing.expectEqual(release_model.SemverBump.patch, (try release_model.suggestSemver(std.testing.allocator, "", "No new features, non-breaking.", "")).bump);

    // Positive statements still count, also after a negated sentence.
    try std.testing.expectEqual(release_model.SemverBump.major, (try release_model.suggestSemver(std.testing.allocator, "", "No new features. BREAKING: the init signature changed.", "")).bump);
    try std.testing.expectEqual(release_model.SemverBump.major, (try release_model.suggestSemver(std.testing.allocator, "pub fn reset was removed", "", "")).bump);
    try std.testing.expectEqual(release_model.SemverBump.minor, (try release_model.suggestSemver(std.testing.allocator, "", "", "Adds a new tool for coverage.")).bump);

    // Truncated JSON is ignored and reported, not scanned for key names.
    const truncated = try release_model.suggestSemver(std.testing.allocator, "{\"ok\":true,\"added\":[],\"removed\":[", "", "");
    try std.testing.expectEqual(release_model.SemverBump.patch, truncated.bump);
    try std.testing.expectEqual(release_model.ApiDiffEvidence.unreadable, truncated.api_diff);
}

test "release plan blocks on blank evidence and on gate evidence that reports a failure" {
    var plan = try release_model.buildReleasePlan(std.testing.allocator, &.{
        .{ .name = "validation", .text = " ", .verify_with = "zig build test", .reports_outcome = true },
        .{ .name = "ci", .text = "FAILED: 12 jobs red", .verify_with = "zig_ci_ingest", .reports_outcome = true },
        .{ .name = "security", .text = "{\"ok\":false,\"failure_count\":2}", .verify_with = "scan", .reports_outcome = true },
        .{ .name = "docs", .text = "docs-check passed, 0 failed, no errors, failures: 0", .verify_with = "docs", .reports_outcome = true },
        .{ .name = "dependencies", .text = "{\"ok\":true,\"failure_count\":0,\"status\":\"passed\"}", .verify_with = "fetch", .reports_outcome = true },
        .{ .name = "changelog", .text = "Fixed an error in the parser; removed a failing retry loop.", .verify_with = "review" },
    });
    defer plan.deinit(std.testing.allocator);

    try std.testing.expect(plan.release_blocked);
    try std.testing.expect(!plan.checks.items[0].observed);
    try std.testing.expectEqualStrings("missing", plan.checks.items[0].status);
    try std.testing.expect(plan.checks.items[1].observed);
    try std.testing.expectEqualStrings("failing", plan.checks.items[1].status);
    try std.testing.expectEqualStrings("failing", plan.checks.items[2].status);
    try std.testing.expectEqualStrings("observed", plan.checks.items[3].status);
    try std.testing.expectEqualStrings("observed", plan.checks.items[4].status);
    // Descriptive evidence is not a gate outcome.
    try std.testing.expectEqualStrings("observed", plan.checks.items[5].status);

    var failing_only = try release_model.buildReleasePlan(std.testing.allocator, &.{
        .{ .name = "validation", .text = "all tests passed", .verify_with = "zig build test", .reports_outcome = true },
        .{ .name = "ci", .text = "2 jobs failed", .verify_with = "zig_ci_ingest", .reports_outcome = true },
    });
    defer failing_only.deinit(std.testing.allocator);
    try std.testing.expect(failing_only.release_blocked);

    var clean = try release_model.buildReleasePlan(std.testing.allocator, &.{
        .{ .name = "validation", .text = "all tests passed", .verify_with = "zig build test", .reports_outcome = true },
        .{ .name = "ci", .text = "12 jobs green", .verify_with = "zig_ci_ingest", .reports_outcome = true },
    });
    defer clean.deinit(std.testing.allocator);
    try std.testing.expect(!clean.release_blocked);
}

test "evidence pack with no evidence is not ready for release review" {
    var empty = try release_model.buildEvidencePack(std.testing.allocator, &.{
        .{ .name = "validation", .text = null },
        .{ .name = "ci", .text = "" },
        .{ .name = "api", .text = "  \n" },
    });
    defer empty.deinit(std.testing.allocator);
    try std.testing.expect(!empty.ready_for_release_review);
    try std.testing.expectEqual(@as(usize, 0), release_model.providedCount(empty));
    try std.testing.expectEqual(@as(usize, 3), empty.evidence.items.len);
    try std.testing.expect(!empty.evidence.items[2].provided);
}

test "release notes draft omits empty sections and preserves review requirement" {
    var draft = try release_model.draftReleaseNotes(std.testing.allocator, "1.0.0", &.{
        .{ .title = "Changes", .text = "Added release tooling." },
        .{ .title = "Security", .text = "   " },
    });
    defer draft.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), draft.sections.items.len);
    try std.testing.expectEqualStrings("Changes", draft.sections.items[0].title);
    try std.testing.expect(std.mem.indexOf(u8, draft.markdown, "# 1.0.0") != null);
    try std.testing.expect(draft.requires_review);
}

test "release notes draft truncates long bodies and renders empty drafts" {
    const allocator = std.testing.allocator;
    const long_body = try allocator.alloc(u8, 1305);
    defer allocator.free(long_body);
    @memset(long_body, 'x');

    var long_draft = try release_model.draftReleaseNotes(allocator, null, &.{
        .{ .title = "Changes", .text = long_body },
    });
    defer long_draft.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1203), long_draft.sections.items[0].body.len);
    try std.testing.expect(std.mem.endsWith(u8, long_draft.sections.items[0].body, "..."));
    try std.testing.expect(std.mem.indexOf(u8, long_draft.markdown, "# next") != null);

    var empty_draft = try release_model.draftReleaseNotes(allocator, null, &.{});
    defer empty_draft.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, empty_draft.markdown, "_No release evidence was supplied._") != null);
}

test "evidence pack records pointer presence without executing release gates" {
    var pack = try release_model.buildEvidencePack(std.testing.allocator, &.{
        .{ .name = "validation", .text = "" },
        .{ .name = "ci", .text = "workflow run 42" },
    });
    defer pack.deinit(std.testing.allocator);

    try std.testing.expect(pack.ready_for_release_review);
    try std.testing.expectEqual(@as(usize, 2), pack.evidence.items.len);
    try std.testing.expect(!pack.evidence.items[0].provided);
    try std.testing.expect(pack.evidence.items[1].provided);
    try std.testing.expectEqualStrings("workflow run 42", pack.evidence.items[1].summary.?);
}

test "release model allocation failure cleanup is bounded" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, releasePlanWithAllocator, .{});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, releaseNotesWithAllocator, .{});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, evidencePackWithAllocator, .{});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, structuredEvidenceWithAllocator, .{});
}

/// Exercises release-plan construction under allocation-failure testing.
fn releasePlanWithAllocator(allocator: std.mem.Allocator) !void {
    var plan = try release_model.buildReleasePlan(allocator, &.{
        .{ .name = "validation", .text = "tests passed", .verify_with = "zig build test" },
        .{ .name = "ci", .text = null, .verify_with = "zig_ci_ingest" },
    });
    defer plan.deinit(allocator);
}

/// Exercises the JSON-reading paths of the plan and the semver suggestion under allocation-failure testing.
fn structuredEvidenceWithAllocator(allocator: std.mem.Allocator) !void {
    var plan = try release_model.buildReleasePlan(allocator, &.{
        .{ .name = "ci", .text = "{\"ok\":false,\"failure_count\":2}", .verify_with = "zig_ci_ingest", .reports_outcome = true },
    });
    defer plan.deinit(allocator);
    try std.testing.expect(plan.release_blocked);
    const suggestion = try release_model.suggestSemver(allocator, "{\"removed\":[{\"name\":\"init\"}]}", "", "");
    try std.testing.expectEqual(release_model.SemverBump.major, suggestion.bump);
}

/// Exercises release-note markdown construction under allocation-failure testing.
fn releaseNotesWithAllocator(allocator: std.mem.Allocator) !void {
    var draft = try release_model.draftReleaseNotes(allocator, "1.0.0", &.{
        .{ .title = "Changes", .text = "Added release tooling." },
        .{ .title = "Fixes", .text = "Reduced flaky coverage evidence." },
    });
    defer draft.deinit(allocator);
}

/// Exercises release evidence-pack construction under allocation-failure testing.
fn evidencePackWithAllocator(allocator: std.mem.Allocator) !void {
    var pack = try release_model.buildEvidencePack(allocator, &.{
        .{ .name = "validation", .text = "zig build test" },
        .{ .name = "ci", .text = "workflow run 42" },
    });
    defer pack.deinit(allocator);
}
