//! POSIX shell quoting for the command lines zigars suggests in results
//! (`verification_command`, `zig build <step>` commands, ...). zigars never
//! runs these strings through a shell, but people and agents paste them into
//! one, and the file and step names inside them come from the checkout, which
//! may be untrusted: a file named `x$(touch pwned).zig` must not become a
//! command substitution. Pure and allocation-only.
const std = @import("std");

/// True for a non-empty word that a POSIX shell (and zsh) passes through
/// unchanged: ASCII letters, digits, and `_-.:/+=@%,`, not starting with `=`
/// (zsh expands a leading `=word` to a command path).
pub fn isPlainWord(word: []const u8) bool {
    if (word.len == 0 or word[0] == '=') return false;
    for (word) |c| {
        if (!(std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "_-.:/+=@%,", c) != null)) return false;
    }
    return true;
}

/// Appends `word` as exactly one shell word: unchanged when plain, otherwise
/// single-quoted with each `'` written as `'\''`.
pub fn appendQuoted(allocator: std.mem.Allocator, out: *std.ArrayList(u8), word: []const u8) std.mem.Allocator.Error!void {
    if (isPlainWord(word)) return out.appendSlice(allocator, word);
    try out.append(allocator, '\'');
    for (word) |c| {
        if (c == '\'') try out.appendSlice(allocator, "'\\''") else try out.append(allocator, c);
    }
    try out.append(allocator, '\'');
}

/// Returns `word` as one caller-owned shell word (see `appendQuoted`).
pub fn quote(allocator: std.mem.Allocator, word: []const u8) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try appendQuoted(allocator, &out, word);
    return out.toOwnedSlice(allocator);
}

/// Returns a relative path as one caller-owned shell word that a command
/// reads as a file operand: a leading `-` gets a `./` prefix so the path is
/// not parsed as a flag, then the result is quoted.
pub fn quotePathOperand(allocator: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    if (path.len > 0 and path[0] == '-') {
        const prefixed = try std.mem.concat(allocator, u8, &.{ "./", path });
        defer allocator.free(prefixed);
        try appendQuoted(allocator, &out, prefixed);
    } else {
        try appendQuoted(allocator, &out, path);
    }
    return out.toOwnedSlice(allocator);
}
