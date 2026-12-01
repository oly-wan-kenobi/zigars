//! Pure policy for workspace roots that are too broad to serve.
//!
//! Every path a tool reads or writes must resolve under the workspace root, so
//! the root is the whole sandbox. A filesystem root (`/`, `C:\`, a UNC share
//! root) or the user's home directory would put SSH keys, shell history,
//! credentials, and dotfiles inside it, as would any directory that contains
//! the home directory (`/home`, `/Users`, `C:\Users`). The server refuses to
//! start on such a root; `--allow-broad-workspace` lifts the refusal for the
//! home-directory cases only.
//!
//! The functions here classify already-canonical absolute paths and never
//! touch the file system; src/infra/workspace/workspace.zig canonicalizes the
//! root and the home directory before calling them.
const std = @import("std");

/// Path syntax the classifier applies.
pub const Platform = enum {
    /// `/`-separated, case-sensitive paths.
    posix,
    /// `\`-separated (`/` also accepted), ASCII case-insensitive paths with
    /// drive letters, `\\?\` verbatim prefixes, and UNC shares.
    windows,
};

/// Why a workspace root is too broad to serve.
pub const BroadWorkspace = enum {
    /// The root of a file system: `/`, a drive root such as `C:\`, or a UNC
    /// share root such as `\\server\share`.
    filesystem_root,
    /// The user's home directory itself.
    home_directory,
    /// A directory that contains the user's home directory, such as `/home`.
    contains_home_directory,

    /// Stable snake_case code for diagnostics.
    pub fn code(self: BroadWorkspace) []const u8 {
        return @tagName(self);
    }

    /// Whether `--allow-broad-workspace` may lift the refusal. A filesystem
    /// root never can: paths below it cannot be contained by the sandbox,
    /// which compares children against `<root><separator>`.
    pub fn overridable(self: BroadWorkspace) bool {
        return self != .filesystem_root;
    }
};

/// Classifies a canonical absolute workspace `root`. `home` is the canonical
/// absolute home directory, or null when it is unknown; a relative or empty
/// `home` is ignored. Returns null when the root is narrow enough to serve.
pub fn classify(root: []const u8, home: ?[]const u8, platform: Platform) ?BroadWorkspace {
    if (isFilesystemRoot(root, platform)) return .filesystem_root;
    const home_path = home orelse return null;
    if (!isAbsolute(home_path, platform) or isFilesystemRoot(home_path, platform)) return null;

    const trimmed_root = trimTrailingSeparators(stripVerbatimPrefix(root, platform), platform);
    const trimmed_home = trimTrailingSeparators(stripVerbatimPrefix(home_path, platform), platform);
    if (!isSameOrBelow(trimmed_root, trimmed_home, platform)) return null;
    return if (trimmed_home.len == trimmed_root.len) .home_directory else .contains_home_directory;
}

/// True when `path` equals `root` or lies below it at a separator boundary.
/// On Windows `/` and `\` are interchangeable and ASCII case is folded.
fn isSameOrBelow(root: []const u8, path: []const u8, platform: Platform) bool {
    if (path.len < root.len) return false;
    for (root, path[0..root.len]) |a, b| {
        if (!sameByte(a, b, platform)) return false;
    }
    return path.len == root.len or isSeparator(path[root.len], platform);
}

fn sameByte(a: u8, b: u8, platform: Platform) bool {
    if (platform == .posix) return a == b;
    if (isSeparator(a, .windows) and isSeparator(b, .windows)) return true;
    return std.ascii.toLower(a) == std.ascii.toLower(b);
}

/// True when `path` names the root of a file system: `/` (or only slashes) on
/// POSIX; on Windows a drive root (`C:\`, `C:/`, `C:`), the current-drive root
/// `\`, or a UNC share root (`\\server\share`), with or without a `\\?\`
/// verbatim prefix.
pub fn isFilesystemRoot(path: []const u8, platform: Platform) bool {
    return switch (platform) {
        .posix => path.len > 0 and std.mem.trimEnd(u8, path, "/").len == 0,
        .windows => isWindowsFilesystemRoot(path),
    };
}

fn isWindowsFilesystemRoot(path: []const u8) bool {
    if (path.len == 0) return false;
    // `\` (or `/`) alone is the root of the current drive.
    if (std.mem.trimEnd(u8, path, "\\/").len == 0) return true;
    // `\\?\UNC\server\share` is the verbatim spelling of `\\server\share`.
    if (startsWithIgnoreCase(path, "\\\\?\\UNC\\")) return isUncShareRoot(path["\\\\?\\UNC\\".len..]);
    const body = stripVerbatimPrefix(path, .windows);
    if (body.len != path.len) {
        // A verbatim path is `\\?\C:\...` or `\\?\Volume{...}\...`.
        return isDriveRoot(trimTrailingSeparators(body, .windows)) or isVolumeRoot(body);
    }
    if (isSeparator(path[0], .windows) and path.len >= 2 and isSeparator(path[1], .windows)) {
        return isUncShareRoot(path[2..]);
    }
    return isDriveRoot(trimTrailingSeparators(path, .windows));
}

/// `X:` with an ASCII drive letter.
fn isDriveRoot(path: []const u8) bool {
    return path.len == 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':';
}

/// `Volume{GUID}` with nothing below it.
fn isVolumeRoot(path: []const u8) bool {
    const trimmed = trimTrailingSeparators(path, .windows);
    return startsWithIgnoreCase(trimmed, "Volume{") and std.mem.indexOfAny(u8, trimmed, "\\/") == null;
}

/// True when `rest` (the part after the leading `\\`) has at most a server and
/// a share component.
fn isUncShareRoot(rest: []const u8) bool {
    var components: usize = 0;
    var it = std.mem.tokenizeAny(u8, rest, "\\/");
    while (it.next()) |_| components += 1;
    return components <= 2;
}

fn isAbsolute(path: []const u8, platform: Platform) bool {
    return switch (platform) {
        .posix => path.len > 0 and path[0] == '/',
        .windows => (path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and isSeparator(path[2], .windows)) or
            (path.len >= 2 and isSeparator(path[0], .windows) and isSeparator(path[1], .windows)),
    };
}

/// Drops a Windows `\\?\` or `\\.\` prefix so `\\?\C:\Users\me` compares
/// equal to `C:\Users\me`. POSIX paths are returned unchanged.
fn stripVerbatimPrefix(path: []const u8, platform: Platform) []const u8 {
    if (platform != .windows) return path;
    if (std.mem.startsWith(u8, path, "\\\\?\\") or std.mem.startsWith(u8, path, "\\\\.\\")) return path[4..];
    return path;
}

/// Removes trailing separators, keeping at least one byte.
fn trimTrailingSeparators(path: []const u8, platform: Platform) []const u8 {
    var end = path.len;
    while (end > 1 and isSeparator(path[end - 1], platform)) end -= 1;
    return path[0..end];
}

fn isSeparator(byte: u8, platform: Platform) bool {
    return byte == '/' or (platform == .windows and byte == '\\');
}

fn startsWithIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return haystack.len >= needle.len and std.ascii.eqlIgnoreCase(haystack[0..needle.len], needle);
}
