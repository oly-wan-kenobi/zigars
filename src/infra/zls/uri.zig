//! URI helpers for the ZLS LSP layer.
//! Provides percent-encoding/decoding between file-system paths and file:// URIs,
//! and workspace-relative path resolution. Caller owns all returned slices.
//!
//! Paths follow the host's conventions (`PathStyle.native`). POSIX paths map
//! to `file://` followed by the encoded absolute path. Windows paths follow
//! RFC 8089: `C:\dir\a.zig` is `file:///C:/dir/a.zig`, a UNC path
//! `\\server\share\a.zig` is `file://server/share/a.zig`, and a verbatim
//! `\\?\` prefix is dropped; decoding reverses both forms. The `*Style`
//! variants take the style as a parameter, so either convention can be
//! exercised (and tested) on any host.
const builtin = @import("builtin");
const std = @import("std");

/// Which file-system path convention a path or URI conversion follows.
pub const PathStyle = enum {
    posix,
    windows,

    /// The convention of the host the server runs on.
    pub const native: PathStyle = if (builtin.os.tag == .windows) .windows else .posix;
};

const file_scheme = "file://";

/// Converts a host file-system path to a percent-encoded file:// URI.
/// Caller owns the returned slice. See `pathToUriStyle`.
pub fn pathToUri(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    return pathToUriStyle(allocator, path, PathStyle.native);
}

/// Converts a file-system path written in `style` to a percent-encoded
/// file:// URI. Caller owns the returned slice.
/// POSIX: absolute paths produce file:///absolute/path; the slash directly
/// following the authority prefix is part of the path encoding.
/// Windows: `C:\a\b` produces file:///C:/a/b and `\\server\share\a`
/// produces file://server/share/a; `/` and `\` are both separators.
pub fn pathToUriStyle(allocator: std.mem.Allocator, path: []const u8, style: PathStyle) ![]const u8 {
    switch (style) {
        .posix => return encodeUri(allocator, "", "", path, false),
        .windows => {
            const unc_body = windowsUncBody(path);
            if (unc_body) |body| {
                // \\server\share\rest -> file://server/share/rest
                const end = std.mem.indexOfAny(u8, body, "\\/") orelse body.len;
                return encodeUri(allocator, body[0..end], "", body[end..], true);
            }
            const local = if (std.mem.startsWith(u8, path, verbatim_prefix)) path[verbatim_prefix.len..] else path;
            // Drive paths (and anything not already rooted) gain the slash
            // that separates the empty authority from the path.
            const rooted = local.len > 0 and isWindowsSeparator(local[0]);
            return encodeUri(allocator, "", if (rooted) "" else "/", local, true);
        },
    }
}

/// Decodes a file:// URI back to a host file-system path.
/// Returns InvalidUri if the prefix is absent or a percent sequence is malformed.
/// Caller owns the returned slice. See `uriToPathStyle`.
pub fn uriToPath(allocator: std.mem.Allocator, uri: []const u8) ![]const u8 {
    return uriToPathStyle(allocator, uri, PathStyle.native);
}

/// Decodes a file:// URI to a file-system path written in `style`.
/// Returns InvalidUri if the prefix is absent or a percent sequence is malformed.
/// Caller owns the returned slice.
/// POSIX: everything after `file://` is percent-decoded.
/// Windows: file:///C:/a/b decodes to `C:\a\b`; a host other than empty or
/// `localhost` (file://server/share/a) decodes to the UNC path
/// `\\server\share\a`.
pub fn uriToPathStyle(allocator: std.mem.Allocator, uri: []const u8, style: PathStyle) ![]const u8 {
    if (!std.mem.startsWith(u8, uri, file_scheme)) {
        return error.InvalidUri;
    }
    const encoded = uri[file_scheme.len..];

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    switch (style) {
        .posix => try appendDecoded(allocator, &out, encoded),
        .windows => {
            const authority_end = std.mem.indexOfScalar(u8, encoded, '/') orelse encoded.len;
            const authority = encoded[0..authority_end];
            const remote = authority.len > 0 and !std.ascii.eqlIgnoreCase(authority, "localhost");
            if (remote) {
                try out.appendSlice(allocator, "\\\\");
                try appendDecoded(allocator, &out, authority);
            }
            const path_start = out.items.len;
            try appendDecoded(allocator, &out, encoded[authority_end..]);
            if (!remote) dropSlashBeforeDrive(&out);
            for (out.items[path_start..]) |*c| {
                if (c.* == '/') c.* = '\\';
            }
            // `file:///C:` names the drive's root.
            if (!remote and out.items.len == 2 and out.items[1] == ':') try out.append(allocator, '\\');
        },
    }
    return out.toOwnedSlice(allocator);
}

/// The `\\?\` prefix of a Windows verbatim path.
const verbatim_prefix = "\\\\?\\";
/// The `\\?\UNC\` prefix of a Windows verbatim UNC path.
const verbatim_unc_prefix = "\\\\?\\UNC\\";

/// For a Windows UNC path (`\\server\share\...`, also in its verbatim
/// `\\?\UNC\` form) returns the part after the leading separators, which
/// starts with the server name. Null for any other path.
fn windowsUncBody(path: []const u8) ?[]const u8 {
    if (std.ascii.startsWithIgnoreCase(path, verbatim_unc_prefix)) return path[verbatim_unc_prefix.len..];
    if (std.mem.startsWith(u8, path, verbatim_prefix)) return null;
    if (path.len > 2 and isWindowsSeparator(path[0]) and isWindowsSeparator(path[1])) return path[2..];
    return null;
}

/// Reports whether `c` separates components of a Windows path.
fn isWindowsSeparator(c: u8) bool {
    return c == '\\' or c == '/';
}

/// Turns a decoded `/C:/...` (or `/C:`) URI path into `C:/...`.
fn dropSlashBeforeDrive(out: *std.ArrayList(u8)) void {
    const p = out.items;
    if (p.len < 3 or p[0] != '/' or !std.ascii.isAlphabetic(p[1]) or p[2] != ':') return;
    if (p.len > 3 and p[3] != '/') return;
    std.mem.copyForwards(u8, p[0 .. p.len - 1], p[1..]);
    out.items.len -= 1;
}

/// Builds `file://` + authority + `lead` + path, percent-encoding the
/// authority and the path. With `backslash_separators`, `\` in the path is
/// written as `/`.
fn encodeUri(allocator: std.mem.Allocator, authority: []const u8, lead: []const u8, path: []const u8, backslash_separators: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, file_scheme);
    try appendEncoded(allocator, &out, authority, false);
    try out.appendSlice(allocator, lead);
    try appendEncoded(allocator, &out, path, backslash_separators);
    return out.toOwnedSlice(allocator);
}

/// Appends `bytes` percent-encoded (see `needsEncoding`).
fn appendEncoded(allocator: std.mem.Allocator, out: *std.ArrayList(u8), bytes: []const u8, backslash_separators: bool) !void {
    for (bytes) |c| {
        if (backslash_separators and c == '\\') {
            try out.append(allocator, '/');
        } else if (needsEncoding(c)) {
            try out.appendSlice(allocator, &.{ '%', hexDigit(c >> 4), hexDigit(c & 0xf) });
        } else {
            try out.append(allocator, c);
        }
    }
}

/// Appends `encoded` with its percent escapes decoded. A `%` without two
/// following characters is kept literally; one followed by non-hex digits is
/// InvalidUri.
fn appendDecoded(allocator: std.mem.Allocator, out: *std.ArrayList(u8), encoded: []const u8) !void {
    var i: usize = 0;
    while (i < encoded.len) {
        if (encoded[i] == '%' and i + 2 < encoded.len) {
            const hi = unhex(encoded[i + 1]) orelse return error.InvalidUri;
            const lo = unhex(encoded[i + 2]) orelse return error.InvalidUri;
            try out.append(allocator, (@as(u8, hi) << 4) | @as(u8, lo));
            i += 3;
        } else {
            try out.append(allocator, encoded[i]);
            i += 1;
        }
    }
}

/// Resolves a path against the workspace root.
/// If `relative` is already absolute it is duped and returned unchanged;
/// otherwise it is joined to `workspace`. Caller owns the returned slice.
pub fn resolvePath(allocator: std.mem.Allocator, workspace: []const u8, relative: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(relative)) {
        return allocator.dupe(u8, relative);
    }
    return std.fs.path.join(allocator, &.{ workspace, relative });
}

/// Strips the file:// prefix from a URI for display purposes. Does not percent-decode.
/// Returns the input unchanged when the prefix is absent.
pub fn stripFilePrefix(uri: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, uri, "file://")) uri[7..] else uri;
}

/// Reports whether a byte must be percent-encoded in a file:// URI.
/// Unreserved characters (RFC 3986 §2.3) plus '/' and ':' are safe unencoded.
fn needsEncoding(c: u8) bool {
    return switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~', '/', ':' => false,
        else => true,
    };
}

/// Returns the uppercase hexadecimal digit for a four-bit nibble (RFC 3986 §2.1 recommends uppercase).
fn hexDigit(v: u8) u8 {
    return "0123456789ABCDEF"[v & 0xf];
}

/// Decodes one ASCII hexadecimal digit.
fn unhex(c: u8) ?u4 {
    return switch (c) {
        '0'...'9' => @intCast(c - '0'),
        'a'...'f' => @intCast(c - 'a' + 10),
        'A'...'F' => @intCast(c - 'A' + 10),
        else => null,
    };
}
