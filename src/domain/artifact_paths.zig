//! Policy for where zigars may write generated artifacts (SVG flamegraphs,
//! DOT graphs, baselines, reports, generated configs).
//!
//! Two rules apply to every artifact write:
//!
//! - Artifacts never overwrite or create source. A path is protected source
//!   when its extension marks a file `zig build` compiles or reads as package
//!   metadata (Zig, ZON, C, C++, Objective-C, assembly), or when it lies under
//!   `.git/`. Paths under an artifact root are never source: zig-out holds
//!   build output and `.zigars-cache` holds zigars's own cache, including the
//!   `.zig` probe files zigars generates there. Only an apply-gated source
//!   mutation (a patch session, a formatter apply, a revert) may write
//!   protected source.
//! - An artifact tool that lets the caller choose `output` writes without
//!   apply=true only under an artifact root and only with the tool's
//!   expected extension. Any other location needs apply=true.
//!
//! Paths are workspace-relative. The checks that refuse (`.git`, `..`) split
//! on both `/` and `\`, so they fail closed on every host. The checks that
//! allow (being under an artifact root, the file name an extension is read
//! from) split on the separators of the host whose path it is, given as a
//! `Platform`: on Linux and macOS `\` is an ordinary file-name byte, so
//! `zig-out\x.svg` is a file at the workspace root, not one under zig-out.
//! Extensions and the `.git` component compare case-insensitively so the
//! policy also protects case-insensitive file systems. Artifact roots compare
//! exactly, which errs toward protection. This module is pure.
const std = @import("std");

const workspace_scope = @import("workspace_scope.zig");

/// Path syntax of the host a path comes from: `.posix` separates components
/// with `/` only, `.windows` with `/` and `\`.
pub const Platform = workspace_scope.Platform;

/// Workspace-relative directories that hold generated output only.
pub const artifact_roots = [_][]const u8{ ".zigars-cache", "zig-out" };

/// Extensions of files that `zig build` compiles or reads as package metadata.
pub const source_extensions = [_][]const u8{
    ".zig", ".zon", ".c",   ".h",   ".cc", ".cpp", ".cxx", ".c++",
    ".hh",  ".hpp", ".hxx", ".h++", ".m",  ".mm",  ".s",   ".sx",
};

/// Outcome of checking a caller-chosen artifact output path.
pub const OutputVerdict = enum {
    /// Under an artifact root with the expected extension, or apply=true.
    allowed,
    /// Outside the artifact roots or without the expected extension; the
    /// caller must pass apply=true to write there.
    requires_apply,
    /// The path is protected source; no artifact write may touch it.
    protected_source,

    /// Stable snake_case code for structured results.
    pub fn code(self: OutputVerdict) []const u8 {
        return @tagName(self);
    }
};

/// True for a byte that separates components on `platform`.
fn isSeparator(byte: u8, platform: Platform) bool {
    return byte == '/' or (platform == .windows and byte == '\\');
}

/// Iterates the non-empty, non-`.` components of a workspace-relative path.
const ComponentIterator = struct {
    path: []const u8,
    platform: Platform,
    index: usize = 0,

    fn next(self: *ComponentIterator) ?[]const u8 {
        while (self.index < self.path.len) {
            while (self.index < self.path.len and isSeparator(self.path[self.index], self.platform)) self.index += 1;
            const start = self.index;
            while (self.index < self.path.len and !isSeparator(self.path[self.index], self.platform)) self.index += 1;
            const component = self.path[start..self.index];
            if (component.len == 0 or std.mem.eql(u8, component, ".")) continue;
            return component;
        }
        return null;
    }
};

/// Returns the last component of a workspace-relative path.
fn basename(path: []const u8, platform: Platform) []const u8 {
    var it = ComponentIterator{ .path = path, .platform = platform };
    var last: []const u8 = "";
    while (it.next()) |component| last = component;
    return last;
}

/// True when any component of `path`, split on both separators, equals
/// `name` (ASCII case-insensitively when `ignore_case`).
fn hasComponent(path: []const u8, name: []const u8, ignore_case: bool) bool {
    var it = ComponentIterator{ .path = path, .platform = .windows };
    while (it.next()) |component| {
        if (if (ignore_case) std.ascii.eqlIgnoreCase(component, name) else std.mem.eql(u8, component, name)) return true;
    }
    return false;
}

/// True when the first component of `path`, split on `platform`'s
/// separators, is one of `artifact_roots` and a file name follows it. A `..`
/// component anywhere, under either separator, disqualifies the path, so an
/// unnormalized `.zigars-cache/../src/main.zig` is never treated as an
/// artifact location.
pub fn isUnderArtifactRoot(path: []const u8, platform: Platform) bool {
    if (hasComponent(path, "..", false)) return false;
    var it = ComponentIterator{ .path = path, .platform = platform };
    const first = it.next() orelse return false;
    // The root directory itself is not an artifact file location.
    if (it.next() == null) return false;
    for (artifact_roots) |root| {
        if (std.mem.eql(u8, first, root)) return true;
    }
    return false;
}

/// True when any component of `path` is `.git` (case-insensitive).
fn isUnderGitDir(path: []const u8) bool {
    return hasComponent(path, ".git", true);
}

/// True when the final component of `path` ends with `extension`
/// (case-insensitive). `extension` includes the leading dot.
pub fn hasExtension(path: []const u8, extension: []const u8, platform: Platform) bool {
    const name = basename(path, platform);
    if (name.len <= extension.len) return false;
    return std.ascii.endsWithIgnoreCase(name, extension);
}

/// True when the final component carries a source extension.
fn hasSourceExtension(path: []const u8, platform: Platform) bool {
    for (source_extensions) |extension| {
        if (hasExtension(path, extension, platform)) return true;
    }
    return false;
}

/// True when an artifact write must not touch `path`: anything under `.git/`,
/// or a source-extension file outside the artifact roots.
pub fn isProtectedSource(path: []const u8, platform: Platform) bool {
    if (isUnderGitDir(path)) return true;
    if (isUnderArtifactRoot(path, platform)) return false;
    return hasSourceExtension(path, platform);
}

/// Returns `abs_path` relative to `root` when it lies strictly below it, or
/// null otherwise. Both must be canonical absolute paths; either separator
/// after the root is accepted.
pub fn workspaceRelative(root: []const u8, abs_path: []const u8) ?[]const u8 {
    if (abs_path.len <= root.len + 1) return null;
    if (!std.mem.startsWith(u8, abs_path, root)) return null;
    if (!isSeparator(abs_path[root.len], .windows)) return null;
    return abs_path[root.len + 1 ..];
}

/// The path syntax of a canonical `abs_path` below `root`, read off the
/// separator that follows the root: the resolver writes `\` there only on
/// Windows and `/` everywhere else.
fn resolvedPlatform(root: []const u8, abs_path: []const u8) Platform {
    return if (abs_path.len > root.len and abs_path[root.len] == '\\') .windows else .posix;
}

/// True when the canonical absolute `abs_path` below `root` is protected
/// source (see `isProtectedSource`; the platform is read as in
/// `checkResolvedOutput`). A path that is not below the root is not.
pub fn isProtectedResolved(root: []const u8, abs_path: []const u8) bool {
    const rel = workspaceRelative(root, abs_path) orelse return false;
    return isProtectedSource(rel, resolvedPlatform(root, abs_path));
}

/// Checks the canonical absolute `abs_path` of a caller-chosen artifact
/// output against `root`. A path that is not below the root (the root itself)
/// is treated as needing apply=true. Both paths come from the workspace
/// resolver, so the separator after the root tells the host's path syntax.
pub fn checkResolvedOutput(root: []const u8, abs_path: []const u8, expected_extension: []const u8, apply: bool) OutputVerdict {
    const rel = workspaceRelative(root, abs_path) orelse return if (apply) .allowed else .requires_apply;
    return checkOutput(rel, expected_extension, apply, resolvedPlatform(root, abs_path));
}

/// Checks a caller-chosen artifact output. `expected_extension` includes the
/// leading dot (".svg"); pass "" for a directory output, which then only
/// needs to sit under an artifact root.
pub fn checkOutput(path: []const u8, expected_extension: []const u8, apply: bool, platform: Platform) OutputVerdict {
    if (isProtectedSource(path, platform)) return .protected_source;
    if (apply) return .allowed;
    if (!isUnderArtifactRoot(path, platform)) return .requires_apply;
    if (expected_extension.len > 0 and !hasExtension(path, expected_extension, platform)) return .requires_apply;
    return .allowed;
}

/// Next-action text for a write refused as protected source.
pub const protected_source_resolution = "Artifacts never overwrite source: Zig, ZON, and C-family files outside .zigars-cache/ and zig-out/, and anything under .git/, are only written by apply-gated source tools such as patch sessions. Choose an artifact path such as .zigars-cache/profile/flame.svg.";

/// Next-action text for an artifact output that needs apply=true.
pub fn requiresApplyResolution(expected_extension: []const u8) []const u8 {
    return if (expected_extension.len == 0)
        "Without apply=true this tool writes only under .zigars-cache/ or zig-out/. Choose such a directory, or pass apply=true to write elsewhere."
    else
        "Without apply=true this tool writes only under .zigars-cache/ or zig-out/ with its expected extension. Choose such a path, or pass apply=true to write elsewhere.";
}

/// Stable phase/code pair for a workspace path error, so every error shaper
/// reports a refused path the same way.
pub const PathErrorShape = struct {
    phase: []const u8,
    code: []const u8,
    resolution: []const u8,
};

/// Resolution shared by containment and empty-path errors.
const workspace_boundary_resolution = "Run zigars_workspace_info to confirm the active workspace, then retry with a workspace-relative path inside that root.";

/// Maps a path error name to its reported phase, code, and resolution.
pub fn pathErrorShape(err_name: []const u8) PathErrorShape {
    if (std.mem.eql(u8, err_name, "EmptyPath")) return .{ .phase = "validate_path", .code = "empty_path", .resolution = workspace_boundary_resolution };
    if (std.mem.eql(u8, err_name, "ProtectedSourcePath")) return .{ .phase = "artifact_output_policy", .code = "protected_source_path", .resolution = protected_source_resolution };
    if (std.mem.eql(u8, err_name, "UnsafeWindowsPath")) return .{ .phase = "validate_path", .code = "unsafe_windows_path", .resolution = "Pass a plain workspace-relative path: no ':' (NTFS alternate data streams), no reserved device names such as CON, NUL, COM1, or LPT1, with or without an extension, and no name that ends in a dot or a space." };
    if (std.mem.eql(u8, err_name, "PathTooLong")) return .{ .phase = "validate_path", .code = "path_too_long", .resolution = "Pass a shorter path: zigars refuses paths of 4096 bytes or more, counted as given and again once joined to the workspace root, and the file system refuses names longer than its limit (usually 255 bytes)." };
    return .{ .phase = "workspace_boundary", .code = "path_outside_workspace", .resolution = workspace_boundary_resolution };
}
