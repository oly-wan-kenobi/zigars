//! Patch-session domain: identity snapshots, preimage matching, stable session IDs,
//! artifact path helpers, and unified diff generation for edit transactions.
//! Apply-gated callers use these to verify file state before and after a patch write.

const std = @import("std");

/// File identity snapshot used to verify preimage and post-apply integrity.
/// `sha256` is an owned, heap-allocated hex string when present; free via deinit.
pub const Identity = struct {
    exists: bool,
    bytes: usize,
    /// Lowercase hex SHA-256 of file contents; null for non-existent files.
    sha256: ?[]const u8 = null,

    /// Frees owned hash memory and invalidates the snapshot.
    pub fn deinit(self: *Identity, allocator: std.mem.Allocator) void {
        if (self.sha256) |hash| allocator.free(hash);
        self.* = undefined;
    }

    /// Deep-copies optional hash data so caller ownership is independent.
    pub fn clone(self: Identity, allocator: std.mem.Allocator) !Identity {
        return .{
            .exists = self.exists,
            .bytes = self.bytes,
            .sha256 = if (self.sha256) |hash| try allocator.dupe(u8, hash) else null,
        };
    }

    /// Compares semantic identity: two missing files match; two existing files
    /// match when byte count and (if both have it) SHA-256 agree.
    /// Returns false when existence states differ or digests conflict.
    pub fn matches(self: Identity, other: Identity) bool {
        if (self.exists != other.exists) return false;
        if (!self.exists) return true;
        if (self.bytes != other.bytes) return false;
        if (self.sha256 == null and other.sha256 == null) return true;
        if (self.sha256 == null or other.sha256 == null) return false;
        return std.mem.eql(u8, self.sha256.?, other.sha256.?);
    }
};

/// Expected preimage for one file in a patch session.
pub const ExpectedPreimage = struct {
    file: []const u8,
    identity: Identity,
};

/// Builds a file identity from existence state and raw file bytes.
/// Allocates an owned SHA-256 hex digest when `exists` is true; caller must call Identity.deinit.
/// When `exists` is false, `bytes` is ignored and sha256 is null.
pub fn identityFromBytes(allocator: std.mem.Allocator, exists: bool, bytes: []const u8) !Identity {
    if (!exists) return .{ .exists = false, .bytes = 0, .sha256 = null };
    return .{
        .exists = true,
        .bytes = bytes.len,
        .sha256 = try sha256Hex(allocator, bytes),
    };
}

/// Returns a lowercase hex-encoded SHA-256 digest owned by the allocator.
pub fn sha256Hex(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return allocator.dupe(u8, &hex);
}

/// Returns whether a file identity matches the expected preimage set.
pub fn expectedMatches(expected: []const ExpectedPreimage, file: []const u8, actual: Identity) bool {
    for (expected) |item| {
        if (std.mem.eql(u8, item.file, file)) return item.identity.matches(actual);
    }
    return false;
}

/// Builds a stable session ID by hashing prefix, goal, and up to three path
/// seeds together, then returning "session-<first-16-hex-chars>".
/// Caller owns the returned string and must free it with the same allocator.
pub fn sessionId(allocator: std.mem.Allocator, prefix: []const u8, goal: ?[]const u8, a: ?[]const u8, b: ?[]const u8, c: ?[]const u8) ![]const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var seed = std.ArrayList(u8).empty;
    defer seed.deinit(allocator);
    try seed.appendSlice(allocator, prefix);
    if (goal) |value| try seed.appendSlice(allocator, value);
    if (a) |value| try seed.appendSlice(allocator, value);
    if (b) |value| try seed.appendSlice(allocator, value);
    if (c) |value| try seed.appendSlice(allocator, value);
    const hash = try sha256Hex(allocator, seed.items);
    defer allocator.free(hash);
    return std.fmt.allocPrint(allocator, "session-{s}", .{hash[0..16]});
}

/// Longest accepted patch-session id.
pub const max_session_id_len: usize = 128;

/// Longest accepted session goal, in bytes. The goal is stored in the
/// session's history record, and history space is bounded.
pub const max_goal_len: usize = 4096;

/// Directory, relative to the workspace, that holds patch-session history and
/// preimage archives. Session ids become path components below it.
pub const sessions_dir = ".zigars-cache/patch-sessions";

/// Reports whether `id` is safe to use as a patch-session id and as a single
/// directory name under `sessions_dir`: 1 to `max_session_id_len` characters
/// from letters, digits, `.`, `_`, and `-`; no `..`, no leading or trailing
/// `.`, so no separators or traversal; and not the history file's own name.
pub fn isValidSessionId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_session_id_len) return false;
    if (id[0] == '.' or id[id.len - 1] == '.') return false;
    for (id, 0..) |ch, index| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '.' and ch != '_' and ch != '-') return false;
        if (ch == '.' and id[index + 1] == '.') return false;
    }
    return !std.ascii.eqlIgnoreCase(id, "history.jsonl");
}

/// Produces the cache artifact path for a persisted file preimage.
/// Path format: `.zigars-cache/patch-sessions/<session_id>/<index>-<sanitized_file>.preimage`.
/// This is the layout of history records written before applies were
/// numbered; `preimageArchivePath` is the current layout.
/// Caller owns the returned string and must free it.
pub fn preimageArtifactPath(allocator: std.mem.Allocator, session_id: []const u8, index: usize, file: []const u8) ![]const u8 {
    const safe = try sanitizePath(allocator, file);
    defer allocator.free(safe);
    return std.fmt.allocPrint(allocator, sessions_dir ++ "/{s}/{d}-{s}.preimage", .{ session_id, index, safe });
}

/// Longest sanitized file name kept in an archive file name; the index in
/// front already makes the name unique within one apply.
const max_archive_name_len: usize = 96;

/// Hex digits of the exact-id hash in an archive directory name.
const archive_dir_hash_len: usize = 16;

/// Returns the name of the directory below `sessions_dir` that holds a
/// session's numbered preimage archives: the id in lower case, `+`, and the
/// first 16 hex digits of the SHA-256 of the exact id. Ids that differ only
/// in letter case (`Fix`, `fix`) get different names even on a filesystem
/// that ignores case, and `+` never occurs in an id, so no session's
/// directory is another session's directory. Caller owns the returned string.
pub fn archiveDirName(allocator: std.mem.Allocator, session_id: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(session_id, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    const name = try std.fmt.allocPrint(allocator, "{s}+{s}", .{ session_id, hex[0..archive_dir_hash_len] });
    _ = std.ascii.lowerString(name[0..session_id.len], name[0..session_id.len]);
    return name;
}

/// Returns the directory that holds the preimages of apply number
/// `apply_seq` (at least 1) of a session: `<archiveDirName>/apply-<seq>`.
/// Caller owns the returned string.
pub fn applyArchiveDir(allocator: std.mem.Allocator, session_id: []const u8, apply_seq: u64) ![]const u8 {
    const dir = try archiveDirName(allocator, session_id);
    defer allocator.free(dir);
    return std.fmt.allocPrint(allocator, sessions_dir ++ "/{s}/apply-{d}", .{ dir, apply_seq });
}

/// Produces the archive path for the preimage of file `index` in apply number
/// `apply_seq` of a session. Every apply gets its own directory
/// (`applyArchiveDir`), so a later apply under the same session id never
/// overwrites the preimages an earlier one needs for revert. An `apply_seq`
/// of 0 denotes a record written before applies were numbered and maps to the
/// old layout. Caller owns the returned string and must free it.
pub fn preimageArchivePath(allocator: std.mem.Allocator, session_id: []const u8, apply_seq: u64, index: usize, file: []const u8) ![]const u8 {
    if (apply_seq == 0) return preimageArtifactPath(allocator, session_id, index, file);
    const dir = try applyArchiveDir(allocator, session_id, apply_seq);
    defer allocator.free(dir);
    return archiveFilePath(allocator, dir, index, file);
}

/// Archive path that numbered applies used before archive directories were
/// keyed by the exact id: `<session_id>/apply-<seq>/<index>-<name>.preimage`.
/// Revert still accepts it for history records that name it. Caller owns the
/// returned string.
pub fn unhashedPreimageArchivePath(allocator: std.mem.Allocator, session_id: []const u8, apply_seq: u64, index: usize, file: []const u8) ![]const u8 {
    if (apply_seq == 0) return preimageArtifactPath(allocator, session_id, index, file);
    const dir = try std.fmt.allocPrint(allocator, sessions_dir ++ "/{s}/apply-{d}", .{ session_id, apply_seq });
    defer allocator.free(dir);
    return archiveFilePath(allocator, dir, index, file);
}

/// `<dir>/<index>-<sanitized file>.preimage`, the name shortened from the front.
fn archiveFilePath(allocator: std.mem.Allocator, dir: []const u8, index: usize, file: []const u8) ![]const u8 {
    const safe = try sanitizePath(allocator, file);
    defer allocator.free(safe);
    const name = if (safe.len > max_archive_name_len) safe[safe.len - max_archive_name_len ..] else safe;
    return std.fmt.allocPrint(allocator, "{s}/{d}-{s}.preimage", .{ dir, index, name });
}

/// Replaces path separators and shell-hostile characters for cache filenames.
pub fn sanitizePath(allocator: std.mem.Allocator, file: []const u8) ![]const u8 {
    const out = try allocator.dupe(u8, file);
    for (out) |*ch| {
        if (ch.* == '/' or ch.* == '\\' or ch.* == ':' or ch.* == ' ') ch.* = '_';
    }
    return out;
}

/// Splits by newline without retaining separator bytes.
fn collectLines(allocator: std.mem.Allocator, text: []const u8) ![][]const u8 {
    var lines = std.ArrayList([]const u8).empty;
    errdefer lines.deinit(allocator);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| try lines.append(allocator, line);
    return lines.toOwnedSlice(allocator);
}

/// Emits a single-hunk unified diff for `path` between `before` and `after`.
/// Returns an empty string when the inputs are identical (no allocation beyond the dupe).
/// The hunk includes up to 3 lines of context on each side of the change.
/// Caller owns the returned bytes and must free them.
pub fn unifiedDiff(allocator: std.mem.Allocator, path: []const u8, before: []const u8, after: []const u8) ![]u8 {
    if (std.mem.eql(u8, before, after)) return allocator.dupe(u8, "");

    const before_lines = try collectLines(allocator, before);
    defer allocator.free(before_lines);
    const after_lines = try collectLines(allocator, after);
    defer allocator.free(after_lines);

    // Walk matching lines from front and back to isolate the changed span.
    var prefix: usize = 0;
    while (prefix < before_lines.len and prefix < after_lines.len and std.mem.eql(u8, before_lines[prefix], after_lines[prefix])) : (prefix += 1) {}

    var suffix: usize = 0;
    while (suffix < before_lines.len - prefix and suffix < after_lines.len - prefix) : (suffix += 1) {
        const old_idx = before_lines.len - suffix - 1;
        const new_idx = after_lines.len - suffix - 1;
        if (!std.mem.eql(u8, before_lines[old_idx], after_lines[new_idx])) break;
    }

    const old_change_end = before_lines.len - suffix;
    const new_change_end = after_lines.len - suffix;
    const context_before = @min(prefix, 3);
    const context_after = @min(suffix, 3);
    const old_hunk_start = prefix - context_before;
    const new_hunk_start = prefix - context_before;
    const old_hunk_end = @min(before_lines.len, old_change_end + context_after);
    const new_hunk_end = @min(after_lines.len, new_change_end + context_after);
    const old_count = old_hunk_end - old_hunk_start;
    const new_count = new_hunk_end - new_hunk_start;

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.print("--- a/{s}\n+++ b/{s}\n@@ -{d},{d} +{d},{d} @@\n", .{
        path,
        path,
        old_hunk_start + 1,
        old_count,
        new_hunk_start + 1,
        new_count,
    });
    var i: usize = old_hunk_start;
    while (i < prefix) : (i += 1) {
        try out.writer.print(" {s}\n", .{before_lines[i]});
    }
    i = prefix;
    while (i < old_change_end) : (i += 1) {
        try out.writer.print("-{s}\n", .{before_lines[i]});
    }
    i = prefix;
    while (i < new_change_end) : (i += 1) {
        try out.writer.print("+{s}\n", .{after_lines[i]});
    }
    i = old_change_end;
    while (i < old_hunk_end) : (i += 1) {
        try out.writer.print(" {s}\n", .{before_lines[i]});
    }
    return try out.toOwnedSlice();
}
