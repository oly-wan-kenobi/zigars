//! Tests for parser/toolchain version comparison, confidence downgrade, and
//! syntax cross-check classification.
const std = @import("std");
const parser_toolchain = @import("parser_toolchain.zig");

test "an unknown parser release never reports a mismatch" {
    const unknown_parser = parser_toolchain.assess(.{ .project_version = "0.16.0" });
    try std.testing.expectEqualStrings("unknown", unknown_parser.parser_version);
    try std.testing.expect(unknown_parser.match == null);
    try std.testing.expect(!unknown_parser.mismatch());
    try std.testing.expectEqual(@as(?bool, true), unknown_parser.in_supported_window);
}

test "parseMajorMinor reads release, dev, and prefixed versions" {
    try std.testing.expectEqual([2]u64{ 0, 17 }, parser_toolchain.parseMajorMinor("0.17.1").?);
    try std.testing.expectEqual([2]u64{ 0, 16 }, parser_toolchain.parseMajorMinor("0.16.0-dev.1234+abcdef0").?);
    try std.testing.expectEqual([2]u64{ 0, 16 }, parser_toolchain.parseMajorMinor(" v0.16\n").?);
    try std.testing.expectEqual([2]u64{ 1, 0 }, parser_toolchain.parseMajorMinor("\"1.0.0\"").?);
    try std.testing.expect(parser_toolchain.parseMajorMinor("") == null);
    try std.testing.expect(parser_toolchain.parseMajorMinor("zig") == null);
    try std.testing.expect(parser_toolchain.parseMajorMinor("0") == null);
    try std.testing.expect(parser_toolchain.parseMajorMinor("0.") == null);
    try std.testing.expect(parser_toolchain.parseMajorMinor("99999999999999999999999.1") == null);
}

test "assess matches by major.minor and prefers zig version over the declared minimum" {
    const same_minor = parser_toolchain.assess(.{ .parser_version = "0.17.1", .project_version = "0.17.0\n", .minimum_zig_version = "0.16.0" });
    try std.testing.expectEqual(@as(?bool, true), same_minor.match);
    try std.testing.expect(!same_minor.mismatch());
    try std.testing.expectEqual(parser_toolchain.VersionSource.zig_version, same_minor.source);
    try std.testing.expectEqualStrings("0.17.0", same_minor.project_version.?);
    try std.testing.expectEqualStrings("0.16.0", same_minor.minimum_zig_version.?);
    try std.testing.expectEqual(@as(?bool, true), same_minor.in_supported_window);

    const older_project = parser_toolchain.assess(.{ .parser_version = "0.17.1", .project_version = "0.16.0" });
    try std.testing.expectEqual(@as(?bool, false), older_project.match);
    try std.testing.expect(older_project.mismatch());
    try std.testing.expectEqual(@as(?bool, true), older_project.in_supported_window);

    const newer_project = parser_toolchain.assess(.{ .parser_version = "0.16.0", .project_version = "0.17.1" });
    try std.testing.expect(newer_project.mismatch());

    const outside_window = parser_toolchain.assess(.{ .parser_version = "0.17.1", .project_version = "0.18.0-dev.5+abc" });
    try std.testing.expect(outside_window.mismatch());
    try std.testing.expectEqual(@as(?bool, false), outside_window.in_supported_window);
}

test "assess falls back to the declared minimum and reports unknown versions" {
    const declared = parser_toolchain.assess(.{ .parser_version = "0.17.1", .minimum_zig_version = "0.16.0" });
    try std.testing.expectEqual(parser_toolchain.VersionSource.build_zon_minimum, declared.source);
    try std.testing.expectEqualStrings("0.16.0", declared.project_version.?);
    try std.testing.expect(declared.mismatch());

    const unknown = parser_toolchain.assess(.{ .parser_version = "0.17.1", .project_version = "  ", .minimum_zig_version = "" });
    try std.testing.expectEqual(parser_toolchain.VersionSource.none, unknown.source);
    try std.testing.expect(unknown.project_version == null);
    try std.testing.expect(unknown.match == null);
    try std.testing.expect(unknown.in_supported_window == null);
    try std.testing.expect(!unknown.mismatch());

    const garbage = parser_toolchain.assess(.{ .parser_version = "0.17.1", .project_version = "not-a-version" });
    try std.testing.expect(garbage.match == null);
    try std.testing.expect(!garbage.mismatch());
}

test "downgradeConfidence lowers one tier and keeps the floor" {
    try std.testing.expectEqualStrings("medium", parser_toolchain.downgradeConfidence("high"));
    try std.testing.expectEqualStrings("low", parser_toolchain.downgradeConfidence("medium"));
    try std.testing.expectEqualStrings("low", parser_toolchain.downgradeConfidence("low"));
    try std.testing.expectEqualStrings("custom", parser_toolchain.downgradeConfidence("custom"));
}

test "classify and agreement notes state both verdicts explicitly" {
    try std.testing.expectEqual(parser_toolchain.Agreement.both_accept, parser_toolchain.classify(true, true));
    try std.testing.expectEqual(parser_toolchain.Agreement.both_reject, parser_toolchain.classify(false, false));
    try std.testing.expectEqual(parser_toolchain.Agreement.parser_rejects_toolchain_accepts, parser_toolchain.classify(false, true));
    try std.testing.expectEqual(parser_toolchain.Agreement.parser_accepts_toolchain_rejects, parser_toolchain.classify(true, false));
    try std.testing.expectEqual(parser_toolchain.Agreement.unavailable, parser_toolchain.classify(true, null));
    try std.testing.expect(parser_toolchain.isDisagreement(.parser_rejects_toolchain_accepts));
    try std.testing.expect(parser_toolchain.isDisagreement(.parser_accepts_toolchain_rejects));
    try std.testing.expect(!parser_toolchain.isDisagreement(.both_accept));
    try std.testing.expect(!parser_toolchain.isDisagreement(.unavailable));

    const allocator = std.testing.allocator;
    inline for (.{
        .{ parser_toolchain.Agreement.both_accept, "also accepts" },
        .{ parser_toolchain.Agreement.both_reject, "also rejects" },
        .{ parser_toolchain.Agreement.parser_rejects_toolchain_accepts, "parser reported syntax errors in src/a.zig, but the project toolchain (Zig 0.16.0) accepts" },
        .{ parser_toolchain.Agreement.parser_accepts_toolchain_rejects, "parser accepted src/a.zig, but the project toolchain (Zig 0.16.0) rejects" },
        .{ parser_toolchain.Agreement.unavailable, "could not run (Timeout)" },
    }) |case| {
        const note = try parser_toolchain.agreementNote(allocator, .{
            .file = "src/a.zig",
            .agreement = case[0],
            .parser_version = "0.17.1",
            .project_version = "0.16.0",
            .unavailable_reason = "Timeout",
        });
        defer allocator.free(note);
        try std.testing.expect(std.mem.indexOf(u8, note, case[1]) != null);
    }
    try std.testing.expectEqualStrings("parser_rejects_toolchain_accepts", parser_toolchain.agreementName(.parser_rejects_toolchain_accepts));
}

test "mismatch limitation names both releases and the version source" {
    const allocator = std.testing.allocator;
    const text = try parser_toolchain.mismatchLimitation(allocator, parser_toolchain.assess(.{ .parser_version = "0.17.1", .project_version = "0.16.0" }));
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "Zig 0.17.1 std.zig.Ast parser") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "project toolchain is Zig 0.16.0 (from `zig version`)") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "syntax_crosscheck") != null);
    try std.testing.expectEqualStrings("build_zon_minimum", parser_toolchain.sourceName(.build_zon_minimum));
    try std.testing.expectEqualStrings("unknown", parser_toolchain.sourceLabel(.none));
}

test "mismatch limitation cleans up on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, mismatchLimitationAllocationCase, .{});
}

/// Builds the limitation and a note under allocation-failure testing.
fn mismatchLimitationAllocationCase(allocator: std.mem.Allocator) !void {
    const text = try parser_toolchain.mismatchLimitation(allocator, parser_toolchain.assess(.{ .parser_version = "0.17.1", .minimum_zig_version = "0.16.0" }));
    defer allocator.free(text);
    const note = try parser_toolchain.agreementNote(allocator, .{ .file = "a.zig", .agreement = .both_accept, .parser_version = "0.17.1", .project_version = null });
    defer allocator.free(note);
}

test "stderrExcerpt bounds lines and bytes" {
    const stderr = "\nsrc/a.zig:2:28: error: bad\nline two\nline three\nline four\n";
    try std.testing.expectEqualStrings("src/a.zig:2:28: error: bad\nline two", parser_toolchain.stderrExcerpt(stderr, 2, 400));
    try std.testing.expectEqualStrings("src/a.zig", parser_toolchain.stderrExcerpt(stderr, 10, 9));
    try std.testing.expectEqualStrings("", parser_toolchain.stderrExcerpt("  \n ", 3, 100));
}

test "supported window covers Zig 0.16 and 0.17" {
    try std.testing.expect(parser_toolchain.inSupportedWindow(.{ 0, 16 }));
    try std.testing.expect(parser_toolchain.inSupportedWindow(.{ 0, 17 }));
    try std.testing.expect(!parser_toolchain.inSupportedWindow(.{ 0, 15 }));
    try std.testing.expectEqual(@as(usize, 2), parser_toolchain.supported_window.len);
}

test "optimize modes are spelled for the project's Zig release" {
    try std.testing.expectEqualStrings("safe", parser_toolchain.optimizeModeName(.safe, "0.17.1"));
    try std.testing.expectEqualStrings("fast", parser_toolchain.optimizeModeName(.fast, "0.18.0-dev.1+abc"));
    try std.testing.expectEqualStrings("small", parser_toolchain.optimizeModeName(.small, "1.0.0"));
    try std.testing.expectEqualStrings("ReleaseSafe", parser_toolchain.optimizeModeName(.safe, "0.16.0"));
    try std.testing.expectEqualStrings("Debug", parser_toolchain.optimizeModeName(.debug, null));
    try std.testing.expectEqualStrings("ReleaseSmall", parser_toolchain.optimizeModeName(.small, "garbage"));
    try std.testing.expectEqualStrings("debug|safe|fast|small", parser_toolchain.optimizeModeChoices("0.17.0"));
    try std.testing.expectEqualStrings("Debug|ReleaseSafe|ReleaseFast|ReleaseSmall", parser_toolchain.optimizeModeChoices("0.16.0"));
    try std.testing.expectEqualStrings("Debug|ReleaseSafe|ReleaseFast|ReleaseSmall", parser_toolchain.optimizeModeChoices(null));
}

test "selectRelease keys bundled data by the project's major.minor release" {
    const zig16 = parser_toolchain.selectRelease("0.16.0");
    try std.testing.expectEqual(parser_toolchain.Release.@"0.16", zig16.release);
    try std.testing.expectEqual(parser_toolchain.ReleaseMatch.exact, zig16.match);
    const zig17 = parser_toolchain.selectRelease("0.17.1\n");
    try std.testing.expectEqual(parser_toolchain.Release.@"0.17", zig17.release);
    try std.testing.expectEqualStrings("exact", zig17.match.text());
    const dev17 = parser_toolchain.selectRelease("0.17.0-dev.12+abc");
    try std.testing.expectEqual(parser_toolchain.Release.@"0.17", dev17.release);

    const older = parser_toolchain.selectRelease("0.15.2");
    try std.testing.expectEqual(parser_toolchain.Release.@"0.16", older.release);
    try std.testing.expectEqual(parser_toolchain.ReleaseMatch.project_older_than_bundled, older.match);
    const newer = parser_toolchain.selectRelease("0.18.0");
    try std.testing.expectEqual(parser_toolchain.Release.@"0.17", newer.release);
    try std.testing.expectEqual(parser_toolchain.ReleaseMatch.project_newer_than_bundled, newer.match);
    const major = parser_toolchain.selectRelease("1.0.0");
    try std.testing.expectEqual(parser_toolchain.ReleaseMatch.project_newer_than_bundled, major.match);

    for ([_]?[]const u8{ null, "", "zig" }) |unknown_version| {
        const unknown = parser_toolchain.selectRelease(unknown_version);
        try std.testing.expectEqual(parser_toolchain.newest_release, unknown.release);
        try std.testing.expectEqual(parser_toolchain.ReleaseMatch.project_version_unknown, unknown.match);
    }
    try std.testing.expectEqualStrings("0.17", parser_toolchain.newest_release.text());
}

test "bundled releases mirror the supported window" {
    try std.testing.expectEqual(parser_toolchain.supported_minors.len, parser_toolchain.bundled_releases.len);
    for (parser_toolchain.bundled_releases, parser_toolchain.supported_minors) |release, minor| {
        try std.testing.expectEqual(minor, parser_toolchain.parseMajorMinor(release.text()).?);
    }
}

test "release spans include the releases their data applies to" {
    try std.testing.expect(parser_toolchain.ReleaseSpan.all.includes(.@"0.16"));
    try std.testing.expect(parser_toolchain.ReleaseSpan.all.includes(.@"0.17"));
    try std.testing.expect(parser_toolchain.ReleaseSpan.only_0_16.includes(.@"0.16"));
    try std.testing.expect(!parser_toolchain.ReleaseSpan.only_0_16.includes(.@"0.17"));
    try std.testing.expect(!parser_toolchain.ReleaseSpan.since_0_17.includes(.@"0.16"));
    try std.testing.expect(parser_toolchain.ReleaseSpan.since_0_17.includes(.@"0.17"));
}
