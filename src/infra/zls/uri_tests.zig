//! Tests for the URI helpers: path-to-URI encoding, URI-to-path decoding,
//! percent-encoding round-trips, error cases (non-file schemes, bad escapes),
//! Windows drive and UNC paths, and workspace-relative path resolution.
//! Both path styles are tested on every host through the `*Style` variants.
const std = @import("std");
const uri_mod = @import("uri.zig");

const PathStyle = uri_mod.PathStyle;
const resolvePath = uri_mod.resolvePath;

/// POSIX-style conversion, whatever the host.
fn pathToUri(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    return uri_mod.pathToUriStyle(allocator, path, .posix);
}

/// POSIX-style conversion, whatever the host.
fn uriToPath(allocator: std.mem.Allocator, uri: []const u8) ![]const u8 {
    return uri_mod.uriToPathStyle(allocator, uri, .posix);
}

/// Windows-style conversion, whatever the host.
fn windowsPathToUri(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    return uri_mod.pathToUriStyle(allocator, path, .windows);
}

/// Windows-style conversion, whatever the host.
fn windowsUriToPath(allocator: std.mem.Allocator, uri: []const u8) ![]const u8 {
    return uri_mod.uriToPathStyle(allocator, uri, .windows);
}

/// Asserts `path` encodes to `expected_uri` and decodes back to `expected_path`.
fn expectWindowsRoundTrip(path: []const u8, expected_uri: []const u8, expected_path: []const u8) !void {
    const allocator = std.testing.allocator;
    const uri = try windowsPathToUri(allocator, path);
    defer allocator.free(uri);
    try std.testing.expectEqualStrings(expected_uri, uri);
    const back = try windowsUriToPath(allocator, uri);
    defer allocator.free(back);
    try std.testing.expectEqualStrings(expected_path, back);
}

test "Windows drive paths map to RFC 8089 file URIs and back" {
    try expectWindowsRoundTrip("C:\\work\\proj\\src\\main.zig", "file:///C:/work/proj/src/main.zig", "C:\\work\\proj\\src\\main.zig");
    // Forward slashes are separators too; decoding writes backslashes.
    try expectWindowsRoundTrip("d:/work/a.zig", "file:///d:/work/a.zig", "d:\\work\\a.zig");
    // Characters outside the safe set are percent-encoded, as on POSIX.
    try expectWindowsRoundTrip("C:\\My Projects\\a#1.zig", "file:///C:/My%20Projects/a%231.zig", "C:\\My Projects\\a#1.zig");
    try expectWindowsRoundTrip("C:\\", "file:///C:/", "C:\\");
}

test "Windows UNC and verbatim paths map to file URIs and back" {
    try expectWindowsRoundTrip("\\\\server\\share\\dir\\a.zig", "file://server/share/dir/a.zig", "\\\\server\\share\\dir\\a.zig");
    // The verbatim prefix is not part of the URI.
    try expectWindowsRoundTrip("\\\\?\\C:\\work\\a.zig", "file:///C:/work/a.zig", "C:\\work\\a.zig");
    try expectWindowsRoundTrip("\\\\?\\UNC\\server\\share\\a.zig", "file://server/share/a.zig", "\\\\server\\share\\a.zig");
}

test "Windows URI decoding accepts encoded drive colons, localhost, and a bare drive" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { uri: []const u8, path: []const u8 }{
        .{ .uri = "file:///c%3A/work/a.zig", .path = "c:\\work\\a.zig" },
        .{ .uri = "file://localhost/C:/work/a.zig", .path = "C:\\work\\a.zig" },
        .{ .uri = "file://LOCALHOST/C:/a.zig", .path = "C:\\a.zig" },
        .{ .uri = "file:///C:", .path = "C:\\" },
        .{ .uri = "file://server/share/a%20b.zig", .path = "\\\\server\\share\\a b.zig" },
        // Not a drive: the leading slash stays (as a backslash).
        .{ .uri = "file:///tmp/a.zig", .path = "\\tmp\\a.zig" },
    };
    for (cases) |case| {
        const path = try windowsUriToPath(allocator, case.uri);
        defer allocator.free(path);
        try std.testing.expectEqualStrings(case.path, path);
    }
    try std.testing.expectError(error.InvalidUri, windowsUriToPath(allocator, "http://server/a.zig"));
    try std.testing.expectError(error.InvalidUri, windowsUriToPath(allocator, "file:///C:/a%ZZ.zig"));
}

test "the native wrappers follow the host's path style" {
    const allocator = std.testing.allocator;
    const path = if (PathStyle.native == .windows) "C:\\work\\a.zig" else "/work/a.zig";
    const uri = try uri_mod.pathToUri(allocator, path);
    defer allocator.free(uri);
    const styled = try uri_mod.pathToUriStyle(allocator, path, PathStyle.native);
    defer allocator.free(styled);
    try std.testing.expectEqualStrings(styled, uri);
    const back = try uri_mod.uriToPath(allocator, uri);
    defer allocator.free(back);
    try std.testing.expectEqualStrings(path, back);
}

test "POSIX conversion keeps backslashes and hosts as path bytes" {
    const allocator = std.testing.allocator;
    const uri = try pathToUri(allocator, "/tmp/a\\b.zig");
    defer allocator.free(uri);
    try std.testing.expectEqualStrings("file:///tmp/a%5Cb.zig", uri);
    const back = try uriToPath(allocator, "file://host/a.zig");
    defer allocator.free(back);
    try std.testing.expectEqualStrings("host/a.zig", back);
}

test "path to uri round trip" {
    const allocator = std.testing.allocator;
    const path = "/home/user/project/src/main.zig";
    const uri = try pathToUri(allocator, path);
    defer allocator.free(uri);
    try std.testing.expectEqualStrings("file:///home/user/project/src/main.zig", uri);

    const back = try uriToPath(allocator, uri);
    defer allocator.free(back);
    try std.testing.expectEqualStrings(path, back);
}

test "pathToUri encodes special characters" {
    const allocator = std.testing.allocator;
    const path = "/home/user/my file#1.zig";
    const uri = try pathToUri(allocator, path);
    defer allocator.free(uri);
    try std.testing.expect(std.mem.indexOf(u8, uri, "%20") != null);
    try std.testing.expect(std.mem.indexOf(u8, uri, "%23") != null);
    try std.testing.expect(std.mem.startsWith(u8, uri, "file:///"));
}

test "uriToPath rejects non-file URIs" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidUri, uriToPath(allocator, "http://example.com"));
    try std.testing.expectError(error.InvalidUri, uriToPath(allocator, "ftp://files/a.zig"));
    try std.testing.expectError(error.InvalidUri, uriToPath(allocator, ""));
}

test "uriToPath invalid percent encoding" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidUri, uriToPath(allocator, "file:///a%ZZb"));
    try std.testing.expectError(error.InvalidUri, uriToPath(allocator, "file:///a%GGb"));
}

test "uriToPath decodes lowercase percent escapes" {
    const allocator = std.testing.allocator;
    const path = try uriToPath(allocator, "file:///tmp/a%2fb.zig");
    defer allocator.free(path);
    try std.testing.expectEqualStrings("/tmp/a/b.zig", path);
}

test "pathToUri preserves allowed chars" {
    const allocator = std.testing.allocator;
    const path = "/usr/local/bin/zls-0.16.0";
    const uri = try pathToUri(allocator, path);
    defer allocator.free(uri);
    try std.testing.expectEqualStrings("file:///usr/local/bin/zls-0.16.0", uri);
}

test "round trip with all printable ASCII" {
    const allocator = std.testing.allocator;
    const path = "/test/hello world!@$&()+=[];,";
    const uri = try pathToUri(allocator, path);
    defer allocator.free(uri);
    const back = try uriToPath(allocator, uri);
    defer allocator.free(back);
    try std.testing.expectEqualStrings(path, back);
}

test "resolvePath absolute path returned as-is" {
    const allocator = std.testing.allocator;
    const result = try resolvePath(allocator, "/workspace", "/absolute/path.zig");
    defer allocator.free(result);
    try std.testing.expectEqualStrings("/absolute/path.zig", result);
}

test "resolvePath joins relative to workspace" {
    const allocator = std.testing.allocator;
    const result = try resolvePath(allocator, "/workspace", "src/main.zig");
    defer allocator.free(result);
    const expected = try std.fs.path.join(allocator, &.{ "/workspace", "src/main.zig" });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, result);
}

test "uri with spaces" {
    const allocator = std.testing.allocator;
    const path = "/home/user/my project/file.zig";
    const uri = try pathToUri(allocator, path);
    defer allocator.free(uri);
    try std.testing.expect(std.mem.indexOf(u8, uri, "%20") != null);

    const back = try uriToPath(allocator, uri);
    defer allocator.free(back);
    try std.testing.expectEqualStrings(path, back);
}
