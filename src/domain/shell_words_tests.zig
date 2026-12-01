//! Tests for shell_words.zig: plain words pass unchanged, everything a shell
//! would expand or split is single-quoted, and path operands never read as
//! flags.
const std = @import("std");

const shell_words = @import("shell_words.zig");

fn expectQuoted(expected: []const u8, word: []const u8) !void {
    const quoted = try shell_words.quote(std.testing.allocator, word);
    defer std.testing.allocator.free(quoted);
    try std.testing.expectEqualStrings(expected, quoted);
}

fn expectPathOperand(expected: []const u8, path: []const u8) !void {
    const quoted = try shell_words.quotePathOperand(std.testing.allocator, path);
    defer std.testing.allocator.free(quoted);
    try std.testing.expectEqualStrings(expected, quoted);
}

test "plain words pass through unchanged" {
    try expectQuoted("src/main.zig", "src/main.zig");
    try expectQuoted("run-tests_1.2", "run-tests_1.2");
    try expectQuoted("a:b/c+d=e@f%g,h", "a:b/c+d=e@f%g,h");
}

test "shell metacharacters, spaces, and quotes are single-quoted" {
    try expectQuoted("'x$(touch pwned).zig'", "x$(touch pwned).zig");
    try expectQuoted("'my file.zig'", "my file.zig");
    try expectQuoted("'a`id`b'", "a`id`b");
    try expectQuoted("'a;rm -rf b'", "a;rm -rf b");
    try expectQuoted("'*.zig'", "*.zig");
    try expectQuoted("'~/x'", "~/x");
    try expectQuoted("'#comment'", "#comment");
    try expectQuoted("'it'\\''s.zig'", "it's.zig");
    try expectQuoted("'line\nbreak'", "line\nbreak");
    // zsh expands a leading `=word` to a command path.
    try expectQuoted("'=ls'", "=ls");
    try expectQuoted("''", "");
}

test "path operands never start with a dash" {
    try expectPathOperand("src/legacy.zig", "src/legacy.zig");
    try expectPathOperand("./-femit-bin=x.zig", "-femit-bin=x.zig");
    try expectPathOperand("'./-x $(id).zig'", "-x $(id).zig");
    try expectPathOperand("'src/a b/it'\\''s $(touch pwned).zig'", "src/a b/it's $(touch pwned).zig");
}
