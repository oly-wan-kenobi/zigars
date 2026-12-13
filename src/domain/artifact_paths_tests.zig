//! Tests for artifact_paths.zig: artifact-root membership, protected-source
//! classification, and the apply/extension verdict for caller-chosen outputs.
const std = @import("std");

const artifact_paths = @import("artifact_paths.zig");

const Platform = artifact_paths.Platform;

test "artifact roots hold files only below the root directory" {
    for ([_]Platform{ .posix, .windows }) |platform| {
        try std.testing.expect(artifact_paths.isUnderArtifactRoot(".zigars-cache/profile/a.svg", platform));
        try std.testing.expect(artifact_paths.isUnderArtifactRoot("zig-out/graphs", platform));
        try std.testing.expect(artifact_paths.isUnderArtifactRoot("./.zigars-cache/x.json", platform));
        try std.testing.expect(!artifact_paths.isUnderArtifactRoot(".zigars-cache", platform));
        try std.testing.expect(!artifact_paths.isUnderArtifactRoot("zig-out/", platform));
        try std.testing.expect(!artifact_paths.isUnderArtifactRoot("src/zig-out/a.svg", platform));
        try std.testing.expect(!artifact_paths.isUnderArtifactRoot("zig-outbound/a.svg", platform));
        try std.testing.expect(!artifact_paths.isUnderArtifactRoot(".zigars-cache/../src/main.zig", platform));
        try std.testing.expect(!artifact_paths.isUnderArtifactRoot(".zigars-cache/a\\..\\..\\src\\main.zig", platform));
        try std.testing.expect(!artifact_paths.isUnderArtifactRoot("", platform));
    }
    try std.testing.expect(artifact_paths.isUnderArtifactRoot(".zigars-cache\\profile\\a.svg", .windows));
}

test "a backslash separates artifact-root components only on Windows" {
    // On Linux and macOS `zig-out\flame.svg` is one file name at the
    // workspace root: it is not under zig-out, needs apply=true, and with a
    // source extension it is protected source like any root-level `.zig`.
    try std.testing.expect(!artifact_paths.isUnderArtifactRoot("zig-out\\flame.svg", .posix));
    try std.testing.expect(!artifact_paths.isUnderArtifactRoot(".zigars-cache\\profile\\a.svg", .posix));
    try std.testing.expect(artifact_paths.isUnderArtifactRoot("zig-out\\flame.svg", .windows));

    const Verdict = artifact_paths.OutputVerdict;
    try std.testing.expectEqual(Verdict.requires_apply, artifact_paths.checkOutput("zig-out\\flame.svg", ".svg", false, .posix));
    try std.testing.expectEqual(Verdict.allowed, artifact_paths.checkOutput("zig-out\\flame.svg", ".svg", false, .windows));
    try std.testing.expectEqual(Verdict.allowed, artifact_paths.checkOutput("zig-out\\flame.svg", ".svg", true, .posix));
    try std.testing.expect(artifact_paths.isProtectedSource("zig-out\\generated.zig", .posix));
    try std.testing.expect(!artifact_paths.isProtectedSource("zig-out\\generated.zig", .windows));

    // Canonical paths from the resolver carry the host's separator after the
    // root, which selects the platform.
    try std.testing.expectEqual(Verdict.requires_apply, artifact_paths.checkResolvedOutput("/ws", "/ws/zig-out\\flame.svg", ".svg", false));
    try std.testing.expectEqual(Verdict.allowed, artifact_paths.checkResolvedOutput("/ws", "/ws/zig-out/flame.svg", ".svg", false));
    try std.testing.expectEqual(Verdict.allowed, artifact_paths.checkResolvedOutput("C:\\ws", "C:\\ws\\zig-out\\flame.svg", ".svg", false));
    try std.testing.expectEqual(Verdict.requires_apply, artifact_paths.checkResolvedOutput("C:\\ws", "C:\\ws\\flame.svg", ".svg", false));
    try std.testing.expect(artifact_paths.isProtectedResolved("/ws", "/ws/zig-out\\generated.zig"));
    try std.testing.expect(!artifact_paths.isProtectedResolved("/ws", "/ws/zig-out/generated.zig"));
    try std.testing.expect(!artifact_paths.isProtectedResolved("C:\\ws", "C:\\ws\\zig-out\\generated.zig"));
    try std.testing.expect(artifact_paths.isProtectedResolved("C:\\ws", "C:\\ws\\src\\main.zig"));
    try std.testing.expect(!artifact_paths.isProtectedResolved("/ws", "/ws"));
}

test "protected source covers zig, zon, C-family sources and .git outside artifact roots" {
    const protected = [_][]const u8{
        "src/main.zig", "build.zig",          "build.zig.zon", "deps/pkg/build.zig.zon",
        "src/MAIN.ZIG", "csrc/a.c",           "include/a.h",   "lib/x.cpp",
        "asm/start.S",  "objc/view.m",        ".git/config",   ".git/hooks/pre-commit",
        ".GIT/HEAD",    "vendor/.git/config", "src\\main.zig", ".zigars-cache/../src/main.zig",
        "a\\.git\\x",
    };
    const unprotected = [_][]const u8{
        "profile.svg",                        ".zigars-cache/profile/a.svg",
        ".zigars-cache/abi-layout/probe.zig", ".zigars-cache/format-preview/0123.zig",
        "zig-out/generated.zig",              ".zigars/toolchain.json",
        "docs/report.md",                     "sbom.cdx.json",
        ".zig",                               "README",
    };
    for ([_]Platform{ .posix, .windows }) |platform| {
        for (protected) |path| {
            if (!artifact_paths.isProtectedSource(path, platform)) {
                std.debug.print("expected protected on {t}: {s}\n", .{ platform, path });
                return error.TestExpectedEqual;
            }
        }
        for (unprotected) |path| {
            if (artifact_paths.isProtectedSource(path, platform)) {
                std.debug.print("expected unprotected on {t}: {s}\n", .{ platform, path });
                return error.TestExpectedEqual;
            }
        }
    }
}

test "checkOutput allows artifact-root outputs with the expected extension without apply" {
    const Verdict = artifact_paths.OutputVerdict;
    for ([_]Platform{ .posix, .windows }) |p| {
        try std.testing.expectEqual(Verdict.allowed, artifact_paths.checkOutput(".zigars-cache/profile/a.svg", ".svg", false, p));
        try std.testing.expectEqual(Verdict.allowed, artifact_paths.checkOutput("zig-out/flame.SVG", ".svg", false, p));
        try std.testing.expectEqual(Verdict.allowed, artifact_paths.checkOutput(".zigars-cache/graphs", "", false, p));

        // Outside the artifact roots, or with another extension: apply=true needed.
        try std.testing.expectEqual(Verdict.requires_apply, artifact_paths.checkOutput("profile.svg", ".svg", false, p));
        try std.testing.expectEqual(Verdict.requires_apply, artifact_paths.checkOutput("docs/flame.svg", ".svg", false, p));
        try std.testing.expectEqual(Verdict.requires_apply, artifact_paths.checkOutput(".zigars-cache/profile/a.html", ".svg", false, p));
        try std.testing.expectEqual(Verdict.requires_apply, artifact_paths.checkOutput(".zigars-cache", "", false, p));
        try std.testing.expectEqual(Verdict.allowed, artifact_paths.checkOutput("docs/flame.svg", ".svg", true, p));

        // Protected source is refused even with apply=true.
        try std.testing.expectEqual(Verdict.protected_source, artifact_paths.checkOutput("src/main.zig", ".svg", false, p));
        try std.testing.expectEqual(Verdict.protected_source, artifact_paths.checkOutput("src/main.zig", ".svg", true, p));
        try std.testing.expectEqual(Verdict.protected_source, artifact_paths.checkOutput("build.zig.zon", ".svg", true, p));
        try std.testing.expectEqual(Verdict.protected_source, artifact_paths.checkOutput(".git/hooks/pre-commit", "", true, p));
    }
    try std.testing.expectEqualStrings("protected_source", Verdict.protected_source.code());
}

test "hasExtension compares the final component case-insensitively" {
    try std.testing.expect(artifact_paths.hasExtension("a/b/flame.svg", ".svg", .posix));
    try std.testing.expect(artifact_paths.hasExtension("a\\b\\flame.SVG", ".svg", .windows));
    try std.testing.expect(artifact_paths.hasExtension("a\\b\\flame.SVG", ".svg", .posix));
    try std.testing.expect(!artifact_paths.hasExtension("a.svg/flame", ".svg", .posix));
    try std.testing.expect(!artifact_paths.hasExtension(".svg", ".svg", .posix));
    // On POSIX `x\.svg` is one name with an extension; on Windows it is `.svg` in `x`.
    try std.testing.expect(artifact_paths.hasExtension("x\\.svg", ".svg", .posix));
    try std.testing.expect(!artifact_paths.hasExtension("x\\.svg", ".svg", .windows));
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

test "path error shapes give over-long paths their own code" {
    try std.testing.expectEqualStrings("path_too_long", artifact_paths.pathErrorShape("PathTooLong").code);
    try std.testing.expectEqualStrings("validate_path", artifact_paths.pathErrorShape("PathTooLong").phase);
    try std.testing.expectEqualStrings("path_outside_workspace", artifact_paths.pathErrorShape("PathOutsideWorkspace").code);
    try std.testing.expectEqualStrings("unsafe_windows_path", artifact_paths.pathErrorShape("UnsafeWindowsPath").code);
}
