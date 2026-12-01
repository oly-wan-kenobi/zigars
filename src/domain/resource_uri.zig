//! Parsing policy for zigars file-resource URIs.
//!
//! File resources are advertised as RFC 6570 templates of the form
//! `zigars://file/{+path}/{kind}`. Reserved expansion (`{+path}`) keeps `/`
//! literal, but clients that expand a simple `{path}` variable percent-encode
//! it (`src/main.zig` becomes `src%2Fmain.zig`), and any client must encode
//! characters outside the reserved/unreserved sets. This module accepts both
//! spellings: it splits the selector off at the last literal `/`, then
//! percent-decodes the path segment exactly once. Pure string policy only: the
//! decoded path is untrusted input that callers must still resolve under the
//! workspace sandbox before any filesystem access.
const std = @import("std");

/// URI prefix shared by every file-scoped zigars resource.
pub const file_prefix = "zigars://file/";

/// Errors returned while parsing a file-resource URI.
pub const ParseError = error{
    /// The URI does not use the `zigars://file/` scheme prefix.
    NotFileResource,
    /// The URI is missing a path or selector, or carries a malformed or
    /// NUL-producing percent escape.
    InvalidResourceUri,
} || std.mem.Allocator.Error;

/// Errors returned by `percentDecode`.
pub const DecodeError = error{
    /// A `%` was not followed by two hex digits, or the input decodes to a NUL byte.
    InvalidPercentEncoding,
} || std.mem.Allocator.Error;

/// A parsed `zigars://file/{+path}/{kind}` reference.
pub const FileResourceRef = struct {
    /// Percent-decoded workspace-relative (or absolute) path, owned by the
    /// allocator passed to `parseFileResourceUri`. Still untrusted: resolve it
    /// through the workspace sandbox before reading.
    path: []u8,
    /// Resource view selector (for example `symbols`, `diagnostics`,
    /// `imports`), borrowed from the input URI.
    kind: []const u8,

    /// Frees the decoded path.
    pub fn deinit(self: FileResourceRef, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
    }
};

/// Splits a file-resource URI into its decoded path and selector. The selector
/// is everything after the last literal `/`, so an encoded `%2F` inside the
/// path never acts as a separator. Both the raw (`src/main.zig`) and the
/// percent-encoded (`src%2Fmain.zig`) path spellings decode to the same path.
pub fn parseFileResourceUri(allocator: std.mem.Allocator, uri: []const u8) ParseError!FileResourceRef {
    if (!std.mem.startsWith(u8, uri, file_prefix)) return error.NotFileResource;
    const rest = uri[file_prefix.len..];
    const slash = std.mem.lastIndexOfScalar(u8, rest, '/') orelse return error.InvalidResourceUri;
    const raw_path = rest[0..slash];
    const kind = rest[slash + 1 ..];
    if (raw_path.len == 0 or kind.len == 0) return error.InvalidResourceUri;
    const path = percentDecode(allocator, raw_path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPercentEncoding => return error.InvalidResourceUri,
    };
    return .{ .path = path, .kind = kind };
}

/// Decodes RFC 3986 percent-escapes (`%XX`, either hex case) exactly once and
/// returns a caller-owned copy. Bytes other than `%` pass through unchanged.
/// Rejects a `%` that is not followed by two hex digits and any NUL byte,
/// whether literal or decoded from `%00`, since NUL truncates paths at the OS
/// boundary.
pub fn percentDecode(allocator: std.mem.Allocator, raw: []const u8) DecodeError![]u8 {
    // First pass validates and sizes the output so the result is allocated once
    // at its exact length (and can be freed with a plain `free`).
    var decoded_len: usize = 0;
    var i: usize = 0;
    while (i < raw.len) : (decoded_len += 1) {
        const byte, const width = try decodeAt(raw, i);
        if (byte == 0) return error.InvalidPercentEncoding;
        i += width;
    }

    const out = try allocator.alloc(u8, decoded_len);
    i = 0;
    var n: usize = 0;
    while (i < raw.len) : (n += 1) {
        const byte, const width = decodeAt(raw, i) catch unreachable;
        out[n] = byte;
        i += width;
    }
    return out;
}

/// Returns the byte encoded at `raw[index]` and how many input bytes it spans.
fn decodeAt(raw: []const u8, index: usize) error{InvalidPercentEncoding}!struct { u8, usize } {
    const c = raw[index];
    if (c != '%') return .{ c, 1 };
    if (index + 2 >= raw.len) return error.InvalidPercentEncoding;
    const hi = hexValue(raw[index + 1]) orelse return error.InvalidPercentEncoding;
    const lo = hexValue(raw[index + 2]) orelse return error.InvalidPercentEncoding;
    return .{ (hi << 4) | lo, 3 };
}

/// Maps one ASCII hex digit to its value, or null for any other byte.
fn hexValue(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}
