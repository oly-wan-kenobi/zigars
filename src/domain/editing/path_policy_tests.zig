//! Pins the path classification policy: source paths are editable; cache,
//! artifact, vendor, and generated paths are blocked with the correct reason token.

const std = @import("std");

const path_policy = @import("path_policy.zig");

test "classifies direct source paths as editable" {
    const policy = path_policy.classify("src/main.zig");
    try std.testing.expectEqualStrings("source", policy.classification);
    try std.testing.expect(policy.direct_edit_allowed);
    try std.testing.expectEqualStrings("workspace_source_path", policy.reason);
}

test "classifies generated cache artifact and vendor paths as blocked" {
    const cases = [_]struct {
        path: []const u8,
        classification: []const u8,
        reason: []const u8,
    }{
        .{ .path = ".zig-cache/o/hash/file", .classification = "cache", .reason = "cache_path" },
        .{ .path = ".zigars-cache/patch-sessions/history.jsonl", .classification = "generated_artifact", .reason = "zigars_artifact_path" },
        .{ .path = "third_party/lib/file.zig", .classification = "vendor", .reason = "vendored_dependency_path" },
        .{ .path = "docs/tool-index.generated.md", .classification = "generated", .reason = "generated_filename" },
        .{ .path = "nested/zig-out/file", .classification = "generated_or_vendored", .reason = "workspace_skip_policy" },
    };
    for (cases) |case| {
        const policy = path_policy.classify(case.path);
        try std.testing.expectEqualStrings(case.classification, policy.classification);
        try std.testing.expectEqualStrings(case.reason, policy.reason);
        try std.testing.expect(!policy.direct_edit_allowed);
    }
}

test "version-control metadata is never editable" {
    const blocked = [_][]const u8{
        ".git/config",
        ".git/hooks/pre-commit",
        ".git",
        ".GIT/config",
        "sub/module/.git/HEAD",
        "sub\\.git\\config",
        ".hg/hgrc",
        ".svn/entries",
        ".jj/repo/store",
        "_darcs/prefs/prefs",
        "legacy/CVS/Root",
    };
    for (blocked) |path| {
        const policy = path_policy.classify(path);
        try std.testing.expectEqualStrings("vcs_metadata", policy.classification);
        try std.testing.expectEqualStrings("vcs_metadata_path", policy.reason);
        try std.testing.expect(!policy.direct_edit_allowed);
    }
    // Ordinary tracked files that only share the prefix stay editable source.
    const editable = [_][]const u8{ ".gitignore", ".gitattributes", ".github/workflows/ci.yml", "src/git.zig", "src/cvs/log.zig", "docs/.gitkeep" };
    for (editable) |path| {
        const policy = path_policy.classify(path);
        try std.testing.expectEqualStrings("source", policy.classification);
        try std.testing.expect(policy.direct_edit_allowed);
    }
}

test "vendor paths with dot-slash prefixes are blocked" {
    const cases = [_][]const u8{
        "./vendor/lib/file.zig",
        "./third_party/pkg/a.zig",
        "./deps/external/src.zig",
        "vendor/lib/file.zig",
        "src/nested/vendor/lib/file.zig",
        "src/nested/third_party/lib.zig",
        "src/nested/deps/lib.zig",
    };
    for (cases) |path| {
        const policy = path_policy.classify(path);
        try std.testing.expectEqualStrings("vendor", policy.classification);
        try std.testing.expectEqualStrings("vendored_dependency_path", policy.reason);
        try std.testing.expect(!policy.direct_edit_allowed);
    }
}
