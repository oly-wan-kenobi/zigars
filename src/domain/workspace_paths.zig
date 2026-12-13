//! Pure path rules for the workspace sandbox that do not touch the file
//! system: root containment, the length cap, the NUL-byte ban, and the
//! Windows-only names a workspace path may not use.
//!
//! On Windows a path component can address something other than a plain file:
//!
//! - `name:stream` (or `name::$DATA`) opens an NTFS alternate data stream, so a
//!   `:` anywhere below the root lets a caller read or write hidden streams;
//! - reserved device names (`CON`, `PRN`, `AUX`, `NUL`, `COM1`-`COM9`,
//!   `LPT1`-`LPT9`, the superscript `COM¹`-`COM³` and `LPT¹`-`LPT³`, `CONIN$`,
//!   `CONOUT$`) open a device in every directory, with or without an extension
//!   and regardless of trailing dots or spaces;
//! - a trailing `.` or space is stripped from every component, so a name that
//!   looks like `new.zig.` to every check is created as `new.zig`.
//!
//! Containment compares ASCII case-insensitively on Windows, where the file
//! system is case-insensitive, and exactly elsewhere.
const std = @import("std");

/// Device names Windows reserves in every directory (compared without case).
const reserved_device_names = [_][]const u8{
    "CON",       "PRN",       "AUX",       "NUL",
    "COM1",      "COM2",      "COM3",      "COM4",
    "COM5",      "COM6",      "COM7",      "COM8",
    "COM9",      "LPT1",      "LPT2",      "LPT3",
    "LPT4",      "LPT5",      "LPT6",      "LPT7",
    "LPT8",      "LPT9",      "COM\u{b9}", "COM\u{b2}",
    "COM\u{b3}", "LPT\u{b9}", "LPT\u{b2}", "LPT\u{b3}",
    "CONIN$",    "CONOUT$",
};

/// True for `/` and `\`.
fn isSeparator(byte: u8) bool {
    return byte == '/' or byte == '\\';
}

/// True when one path component names a reserved Windows device, with or
/// without an extension: `NUL`, `nul.txt`, `Com1.tar.gz`, and `CON ` all match.
pub fn isWindowsDeviceName(component: []const u8) bool {
    // Windows ignores everything from the first dot, then trailing spaces.
    const stem_end = std.mem.indexOfScalar(u8, component, '.') orelse component.len;
    const stem = std.mem.trimEnd(u8, component[0..stem_end], " ");
    for (reserved_device_names) |name| {
        if (std.ascii.eqlIgnoreCase(stem, name)) return true;
    }
    return false;
}

/// Why a workspace-relative path is unsafe on Windows.
pub const WindowsPathProblem = enum {
    /// A `:` selects an alternate data stream (or a drive) below the root.
    alternate_data_stream,
    /// A component is a reserved device name.
    reserved_device_name,
    /// A component ends in `.` or a space. Win32 path normalization strips
    /// those, so `src\new.zig.` opens or creates `src\new.zig` while every
    /// check before the open read a name without a source extension.
    trailing_dot_or_space,

    /// Stable snake_case code for structured results.
    pub fn code(self: WindowsPathProblem) []const u8 {
        return @tagName(self);
    }
};

/// Checks a workspace-relative path (the part below the root) against the
/// Windows rules. Returns null when the path is safe.
pub fn checkWindowsRelative(rel: []const u8) ?WindowsPathProblem {
    if (std.mem.indexOfScalar(u8, rel, ':') != null) return .alternate_data_stream;
    var index: usize = 0;
    while (index < rel.len) {
        while (index < rel.len and isSeparator(rel[index])) index += 1;
        const start = index;
        while (index < rel.len and !isSeparator(rel[index])) index += 1;
        const component = rel[start..index];
        if (component.len > 0 and isWindowsDeviceName(component)) return .reserved_device_name;
        if (endsInDotOrSpace(component)) return .trailing_dot_or_space;
    }
    return null;
}

/// True for a component Windows would rename by stripping a trailing `.` or
/// space. The `.` and `..` components are left alone: callers pass
/// normalized paths, which hold neither, and they strip to nothing anyway.
fn endsInDotOrSpace(component: []const u8) bool {
    if (component.len == 0) return false;
    if (std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) return false;
    const last = component[component.len - 1];
    return last == '.' or last == ' ';
}

/// Length cap, in bytes, on a path the sandbox resolves: a path must be shorter
/// than this both as given and after lexical normalization. It equals Linux's
/// PATH_MAX, beyond which no system call can address a path, and it bounds the
/// resolver's work: a path this long has fewer than `max_path_bytes / 2`
/// components, so resolving one takes a bounded number of steps.
pub const max_path_bytes: usize = 4096;

/// True when `path` is short enough for the sandbox to resolve.
pub fn withinLengthLimit(path: []const u8) bool {
    return path.len < max_path_bytes;
}

/// True when `path` holds a NUL byte. No file system can store such a name,
/// and every system call and `exec` reads a path up to its first NUL: a
/// backend handed `src/main.zig\x00.svg` would write `src/main.zig`, while the
/// checks before it saw an `.svg` artifact. The sandbox resolves no such path.
pub fn containsNul(path: []const u8) bool {
    return std.mem.indexOfScalar(u8, path, 0) != null;
}

/// True when `path` is exactly `root` or a descendant separated by `separator`.
/// `case_insensitive` folds ASCII case, as Windows file systems do.
pub fn isInside(root: []const u8, path: []const u8, separator: u8, case_insensitive: bool) bool {
    if (path.len < root.len) return false;
    const prefix = path[0..root.len];
    const same = if (case_insensitive) std.ascii.eqlIgnoreCase(prefix, root) else std.mem.eql(u8, prefix, root);
    if (!same) return false;
    if (path.len == root.len) return true;
    return path[root.len] == separator;
}
