//! Pins identity hashing, preimage matching, artifact path generation, and
//! unified diff output for the patch-session domain.

const std = @import("std");

const patch_session = @import("patch_session.zig");

test "file identity hashes existing bytes and matches expected preimages" {
    var identity = try patch_session.identityFromBytes(std.testing.allocator, true, "abc");
    defer identity.deinit(std.testing.allocator);
    try std.testing.expect(identity.exists);
    try std.testing.expectEqual(@as(usize, 3), identity.bytes);
    try std.testing.expect(identity.sha256 != null);

    const expected = [_]patch_session.ExpectedPreimage{.{ .file = "src/main.zig", .identity = identity }};
    try std.testing.expect(patch_session.expectedMatches(&expected, "src/main.zig", identity));
    try std.testing.expect(!patch_session.expectedMatches(&expected, "src/other.zig", identity));
}

test "missing identity only matches missing expected identity" {
    const missing = try patch_session.identityFromBytes(std.testing.allocator, false, "");
    var existing = try patch_session.identityFromBytes(std.testing.allocator, true, "");
    defer existing.deinit(std.testing.allocator);

    const expected = [_]patch_session.ExpectedPreimage{.{ .file = "new.zig", .identity = missing }};
    try std.testing.expect(patch_session.expectedMatches(&expected, "new.zig", missing));
    try std.testing.expect(!patch_session.expectedMatches(&expected, "new.zig", existing));
}

test "session artifact paths are stable and sanitized" {
    const path = try patch_session.preimageArtifactPath(std.testing.allocator, "session-1234", 1, "src/main file.zig");
    defer std.testing.allocator.free(path);
    try std.testing.expectEqualStrings(".zigars-cache/patch-sessions/session-1234/1-src_main_file.zig.preimage", path);
}

test "numbered applies archive preimages in their own directory" {
    const allocator = std.testing.allocator;
    // The directory is the id in lower case plus a hash of the exact id.
    const dir_name = try patch_session.archiveDirName(allocator, "s8");
    defer allocator.free(dir_name);
    try std.testing.expectEqualStrings("s8+1cb7637b6957ac5d", dir_name);
    const dir = try patch_session.applyArchiveDir(allocator, "s8", 1);
    defer allocator.free(dir);
    try std.testing.expectEqualStrings(".zigars-cache/patch-sessions/s8+1cb7637b6957ac5d/apply-1", dir);

    const first = try patch_session.preimageArchivePath(allocator, "s8", 1, 0, "src/a.zig");
    defer allocator.free(first);
    try std.testing.expectEqualStrings(".zigars-cache/patch-sessions/s8+1cb7637b6957ac5d/apply-1/0-src_a.zig.preimage", first);
    const second = try patch_session.preimageArchivePath(allocator, "s8", 2, 0, "src/a.zig");
    defer allocator.free(second);
    try std.testing.expectEqualStrings(".zigars-cache/patch-sessions/s8+1cb7637b6957ac5d/apply-2/0-src_a.zig.preimage", second);

    // Records written before the hashed layout name `<id>/apply-<n>/`.
    const old = try patch_session.unhashedPreimageArchivePath(allocator, "s8", 1, 0, "src/a.zig");
    defer allocator.free(old);
    try std.testing.expectEqualStrings(".zigars-cache/patch-sessions/s8/apply-1/0-src_a.zig.preimage", old);

    // Sequence 0 is a record from before applies were numbered.
    const legacy = try patch_session.preimageArchivePath(allocator, "s8", 0, 0, "src/a.zig");
    defer allocator.free(legacy);
    try std.testing.expectEqualStrings(".zigars-cache/patch-sessions/s8/0-src_a.zig.preimage", legacy);

    // Long paths are shortened so the archive name stays a valid file name.
    var long_file = std.ArrayList(u8).empty;
    defer long_file.deinit(allocator);
    try long_file.appendSlice(allocator, "src/");
    for (0..200) |_| try long_file.appendSlice(allocator, "d/");
    try long_file.appendSlice(allocator, "deep.zig");
    const long = try patch_session.preimageArchivePath(allocator, "s8", 3, 7, long_file.items);
    defer allocator.free(long);
    try std.testing.expect(std.fs.path.basename(long).len < 128);
    try std.testing.expect(std.mem.startsWith(u8, std.fs.path.basename(long), "7-"));
    try std.testing.expect(std.mem.endsWith(u8, long, "deep.zig.preimage"));
}

test "session ids that differ only in case get distinct archive directories" {
    const allocator = std.testing.allocator;
    const ids = [_][]const u8{ "Fix", "fix", "FIX", "fIx" };
    var names: [ids.len][]const u8 = undefined;
    var made: usize = 0;
    defer for (names[0..made]) |name| allocator.free(name);
    for (ids, &names) |id, *name| {
        name.* = try patch_session.archiveDirName(allocator, id);
        made += 1;
    }
    for (names, 0..) |name, index| {
        // Every name is already lower case, so a filesystem that folds case
        // cannot merge two of them, and each is a plain path component.
        for (name) |ch| try std.testing.expect(!std.ascii.isUpper(ch));
        try std.testing.expect(std.mem.indexOfAny(u8, name, "/\\") == null);
        try std.testing.expect(std.mem.startsWith(u8, name, "fix+"));
        for (names[index + 1 ..]) |other| try std.testing.expect(!std.ascii.eqlIgnoreCase(name, other));
    }
    // The name is a function of the exact id alone.
    const again = try patch_session.archiveDirName(allocator, "Fix");
    defer allocator.free(again);
    try std.testing.expectEqualStrings(names[0], again);
}

test "session ids are a single safe path component" {
    const longest: [patch_session.max_session_id_len]u8 = @splat('a');
    const too_long: [patch_session.max_session_id_len + 1]u8 = @splat('a');
    const valid = [_][]const u8{ "s8", "session-0123456789abcdef", "fix_1.v2", "A", &longest };
    for (valid) |id| try std.testing.expect(patch_session.isValidSessionId(id));

    const invalid = [_][]const u8{
        "",
        ".",
        "..",
        "../../src/planted",
        "a/b",
        "a\\b",
        "a..b",
        ".hidden",
        "trailing.",
        "has space",
        "nul\x00byte",
        "colon:stream",
        "history.jsonl",
        "History.JSONL",
        &too_long,
    };
    for (invalid) |id| try std.testing.expect(!patch_session.isValidSessionId(id));
}

test "unified diff preserves existing public line markers" {
    const diff = try patch_session.unifiedDiff(std.testing.allocator, "src/main.zig", "const a = 1;\n", "const a = 2;\n");
    defer std.testing.allocator.free(diff);
    try std.testing.expect(std.mem.indexOf(u8, diff, "-const a = 1;") != null);
    try std.testing.expect(std.mem.indexOf(u8, diff, "+const a = 2;") != null);
}
