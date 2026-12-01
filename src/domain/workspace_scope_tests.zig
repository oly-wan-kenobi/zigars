//! Tests for workspace_scope.zig: filesystem-root detection on POSIX and
//! Windows, and home-directory classification (equal, ancestor, descendant).
const std = @import("std");

const scope = @import("workspace_scope.zig");
const BroadWorkspace = scope.BroadWorkspace;

test "isFilesystemRoot recognizes POSIX roots only" {
    try std.testing.expect(scope.isFilesystemRoot("/", .posix));
    try std.testing.expect(scope.isFilesystemRoot("//", .posix));
    try std.testing.expect(!scope.isFilesystemRoot("", .posix));
    try std.testing.expect(!scope.isFilesystemRoot("/home", .posix));
    try std.testing.expect(!scope.isFilesystemRoot("/home/user/proj", .posix));
    // A Windows drive root is an ordinary relative name on POSIX.
    try std.testing.expect(!scope.isFilesystemRoot("C:\\", .posix));
}

test "isFilesystemRoot recognizes Windows drive, verbatim, and UNC share roots" {
    const roots = [_][]const u8{
        "C:\\",                   "c:/",                 "C:",
        "D:\\\\",                 "\\",                  "/",
        "\\\\?\\C:\\",            "\\\\.\\C:\\",         "\\\\?\\Volume{0b1c2d3e}\\",
        "\\\\server\\share",      "\\\\server\\share\\", "//server/share",
        "\\\\?\\UNC\\srv\\share", "\\\\server",
    };
    for (roots) |root| {
        if (!scope.isFilesystemRoot(root, .windows)) {
            std.debug.print("expected a Windows filesystem root: {s}\n", .{root});
            return error.TestExpectedRoot;
        }
    }
    const not_roots = [_][]const u8{
        "",                           "C:\\Users",        "C:\\Users\\me\\proj",
        "\\\\server\\share\\project", "\\\\?\\C:\\Users", "\\\\?\\UNC\\srv\\share\\dir",
        "\\\\?\\Volume{0b1c2d3e}\\w", "CC:\\",            "1:\\",
    };
    for (not_roots) |path| {
        if (scope.isFilesystemRoot(path, .windows)) {
            std.debug.print("unexpected Windows filesystem root: {s}\n", .{path});
            return error.TestUnexpectedRoot;
        }
    }
}

test "classify refuses filesystem roots even without a home directory" {
    try std.testing.expectEqual(@as(?BroadWorkspace, .filesystem_root), scope.classify("/", null, .posix));
    try std.testing.expectEqual(@as(?BroadWorkspace, .filesystem_root), scope.classify("/", "/home/me", .posix));
    try std.testing.expectEqual(@as(?BroadWorkspace, .filesystem_root), scope.classify("C:\\", null, .windows));
    try std.testing.expectEqual(@as(?BroadWorkspace, .filesystem_root), scope.classify("\\\\server\\share", "C:\\Users\\me", .windows));
}

test "classify refuses the home directory and directories that contain it" {
    try std.testing.expectEqual(@as(?BroadWorkspace, .home_directory), scope.classify("/home/me", "/home/me", .posix));
    try std.testing.expectEqual(@as(?BroadWorkspace, .home_directory), scope.classify("/home/me", "/home/me/", .posix));
    try std.testing.expectEqual(@as(?BroadWorkspace, .contains_home_directory), scope.classify("/home", "/home/me", .posix));
    try std.testing.expectEqual(@as(?BroadWorkspace, .contains_home_directory), scope.classify("/Users", "/Users/me", .posix));

    try std.testing.expectEqual(@as(?BroadWorkspace, .home_directory), scope.classify("C:\\Users\\Me", "c:\\users\\me", .windows));
    try std.testing.expectEqual(@as(?BroadWorkspace, .home_directory), scope.classify("\\\\?\\C:\\Users\\me", "C:/Users/me", .windows));
    try std.testing.expectEqual(@as(?BroadWorkspace, .contains_home_directory), scope.classify("C:\\Users", "C:\\Users\\me", .windows));
}

test "classify serves project directories inside or beside the home directory" {
    try std.testing.expectEqual(@as(?BroadWorkspace, null), scope.classify("/home/me/src/proj", "/home/me", .posix));
    try std.testing.expectEqual(@as(?BroadWorkspace, null), scope.classify("/home/me2", "/home/me", .posix));
    try std.testing.expectEqual(@as(?BroadWorkspace, null), scope.classify("/home/m", "/home/me", .posix));
    try std.testing.expectEqual(@as(?BroadWorkspace, null), scope.classify("/srv/proj", "/home/me", .posix));
    // POSIX paths compare case-sensitively.
    try std.testing.expectEqual(@as(?BroadWorkspace, null), scope.classify("/Home/Me", "/home/me", .posix));
    try std.testing.expectEqual(@as(?BroadWorkspace, null), scope.classify("C:\\Users\\me\\proj", "C:\\Users\\me", .windows));
    try std.testing.expectEqual(@as(?BroadWorkspace, null), scope.classify("D:\\work", "C:\\Users\\me", .windows));
}

test "classify ignores unknown, relative, and root home directories" {
    try std.testing.expectEqual(@as(?BroadWorkspace, null), scope.classify("/home/me", null, .posix));
    try std.testing.expectEqual(@as(?BroadWorkspace, null), scope.classify("/home/me", "", .posix));
    try std.testing.expectEqual(@as(?BroadWorkspace, null), scope.classify("/home/me", "home/me", .posix));
    // A service account with HOME=/ must not make every workspace "contain" it.
    try std.testing.expectEqual(@as(?BroadWorkspace, null), scope.classify("/srv/proj", "/", .posix));
    try std.testing.expectEqual(@as(?BroadWorkspace, null), scope.classify("C:\\work", "Users\\me", .windows));
}

test "only home-directory refusals can be overridden" {
    try std.testing.expect(!BroadWorkspace.filesystem_root.overridable());
    try std.testing.expect(BroadWorkspace.home_directory.overridable());
    try std.testing.expect(BroadWorkspace.contains_home_directory.overridable());
    try std.testing.expectEqualStrings("contains_home_directory", BroadWorkspace.contains_home_directory.code());
}
