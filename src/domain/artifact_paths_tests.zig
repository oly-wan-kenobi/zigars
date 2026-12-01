//! Tests for artifact_paths.zig: artifact-root membership, protected-source
//! classification, and the apply/extension verdict for caller-chosen outputs.
const std = @import("std");

const artifact_paths = @import("artifact_paths.zig");

test "artifact roots hold files only below the root directory" {
    try std.testing.expect(artifact_paths.isUnderArtifactRoot(".zigars-cache/profile/a.svg"));
    try std.testing.expect(artifact_paths.isUnderArtifactRoot("zig-out/graphs"));
    try std.testing.expect(artifact_paths.isUnderArtifactRoot("./.zigars-cache/x.json"));
    try std.testing.expect(artifact_paths.isUnderArtifactRoot(".zigars-cache\\profile\\a.svg"));
    try std.testing.expect(!artifact_paths.isUnderArtifactRoot(".zigars-cache"));
    try std.testing.expect(!artifact_paths.isUnderArtifactRoot("zig-out/"));
    try std.testing.expect(!artifact_paths.isUnderArtifactRoot("src/zig-out/a.svg"));
    try std.testing.expect(!artifact_paths.isUnderArtifactRoot("zig-outbound/a.svg"));
    try std.testing.expect(!artifact_paths.isUnderArtifactRoot(".zigars-cache/../src/main.zig"));
    try std.testing.expect(!artifact_paths.isUnderArtifactRoot(""));
}

test "protected source covers zig, zon, C-family sources and .git outside artifact roots" {
    const protected = [_][]const u8{
        "src/main.zig", "build.zig",          "build.zig.zon", "deps/pkg/build.zig.zon",
        "src/MAIN.ZIG", "csrc/a.c",           "include/a.h",   "lib/x.cpp",
        "asm/start.S",  "objc/view.m",        ".git/config",   ".git/hooks/pre-commit",
        ".GIT/HEAD",    "vendor/.git/config", "src\\main.zig", ".zigars-cache/../src/main.zig",
    };
    for (protected) |path| {
        if (!artifact_paths.isProtectedSource(path)) {
            std.debug.print("expected protected: {s}\n", .{path});
            return error.TestExpectedEqual;
        }
    }
    const unprotected = [_][]const u8{
        "profile.svg",                        ".zigars-cache/profile/a.svg",
        ".zigars-cache/abi-layout/probe.zig", ".zigars-cache/format-preview/0123.zig",
        "zig-out/generated.zig",              ".zigars/toolchain.json",
        "docs/report.md",                     "sbom.cdx.json",
        ".zig",                               "README",
    };
    for (unprotected) |path| {
        if (artifact_paths.isProtectedSource(path)) {
            std.debug.print("expected unprotected: {s}\n", .{path});
            return error.TestExpectedEqual;
        }
    }
}

test "checkOutput allows artifact-root outputs with the expected extension without apply" {
    const Verdict = artifact_paths.OutputVerdict;
    try std.testing.expectEqual(Verdict.allowed, artifact_paths.checkOutput(".zigars-cache/profile/a.svg", ".svg", false));
    try std.testing.expectEqual(Verdict.allowed, artifact_paths.checkOutput("zig-out/flame.SVG", ".svg", false));
    try std.testing.expectEqual(Verdict.allowed, artifact_paths.checkOutput(".zigars-cache/graphs", "", false));

    // Outside the artifact roots, or with another extension: apply=true needed.
    try std.testing.expectEqual(Verdict.requires_apply, artifact_paths.checkOutput("profile.svg", ".svg", false));
    try std.testing.expectEqual(Verdict.requires_apply, artifact_paths.checkOutput("docs/flame.svg", ".svg", false));
    try std.testing.expectEqual(Verdict.requires_apply, artifact_paths.checkOutput(".zigars-cache/profile/a.html", ".svg", false));
    try std.testing.expectEqual(Verdict.requires_apply, artifact_paths.checkOutput(".zigars-cache", "", false));
    try std.testing.expectEqual(Verdict.allowed, artifact_paths.checkOutput("docs/flame.svg", ".svg", true));

    // Protected source is refused even with apply=true.
    try std.testing.expectEqual(Verdict.protected_source, artifact_paths.checkOutput("src/main.zig", ".svg", false));
    try std.testing.expectEqual(Verdict.protected_source, artifact_paths.checkOutput("src/main.zig", ".svg", true));
    try std.testing.expectEqual(Verdict.protected_source, artifact_paths.checkOutput("build.zig.zon", ".svg", true));
    try std.testing.expectEqual(Verdict.protected_source, artifact_paths.checkOutput(".git/hooks/pre-commit", "", true));
    try std.testing.expectEqualStrings("protected_source", Verdict.protected_source.code());
}

test "hasExtension compares the final component case-insensitively" {
    try std.testing.expect(artifact_paths.hasExtension("a/b/flame.svg", ".svg"));
    try std.testing.expect(artifact_paths.hasExtension("a\\b\\flame.SVG", ".svg"));
    try std.testing.expect(!artifact_paths.hasExtension("a.svg/flame", ".svg"));
    try std.testing.expect(!artifact_paths.hasExtension(".svg", ".svg"));
}

test "checkResolvedOutput classifies canonical paths relative to the workspace root" {
    const Verdict = artifact_paths.OutputVerdict;
    const root = "/ws";
    try std.testing.expectEqual(Verdict.allowed, artifact_paths.checkResolvedOutput(root, "/ws/.zigars-cache/profile/a.svg", ".svg", false));
    try std.testing.expectEqual(Verdict.protected_source, artifact_paths.checkResolvedOutput(root, "/ws/src/main.zig", ".svg", true));
    try std.testing.expectEqual(Verdict.requires_apply, artifact_paths.checkResolvedOutput(root, "/ws/a.svg", ".svg", false));
    try std.testing.expectEqual(Verdict.requires_apply, artifact_paths.checkResolvedOutput(root, "/ws", "", false));
    try std.testing.expectEqualStrings("src/main.zig", artifact_paths.workspaceRelative(root, "/ws/src/main.zig").?);
    try std.testing.expect(artifact_paths.workspaceRelative(root, "/wsx/src/main.zig") == null);
    try std.testing.expect(artifact_paths.workspaceRelative(root, "/ws") == null);
}
