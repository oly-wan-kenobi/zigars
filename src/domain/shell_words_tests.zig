//! Tests for shell_words.zig: plain words pass unchanged, everything a shell
//! would expand or split is single-quoted, and path operands never read as
//! flags. Command builders (path commands, argv joins, `zig build <step>`)
//! keep plain words byte-identical and refuse step names that read as options.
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

/// A path with a space, a single quote, and a command substitution.
const hostile_path = "src/my dir/it's $(touch pwned).zig";
const hostile_path_word = "'src/my dir/it'\\''s $(touch pwned).zig'";

test "path commands quote the operand and keep plain paths byte-identical" {
    const allocator = std.testing.allocator;
    const plain = try shell_words.pathCommand(allocator, "zig test", "src/main.zig");
    defer allocator.free(plain);
    try std.testing.expectEqualStrings("zig test src/main.zig", plain);
    const hostile = try shell_words.pathCommand(allocator, "zig ast-check", hostile_path);
    defer allocator.free(hostile);
    try std.testing.expectEqualStrings("zig ast-check " ++ hostile_path_word, hostile);
    const dashed = try shell_words.pathCommand(allocator, "zig fmt --check", "-femit-bin=x.zig");
    defer allocator.free(dashed);
    try std.testing.expectEqualStrings("zig fmt --check ./-femit-bin=x.zig", dashed);
}

test "tool path commands quote the tool and the path" {
    const allocator = std.testing.allocator;
    const plain = try shell_words.toolPathCommand(allocator, "zig", "ast-check", "src/main.zig");
    defer allocator.free(plain);
    try std.testing.expectEqualStrings("zig ast-check src/main.zig", plain);
    const hostile = try shell_words.toolPathCommand(allocator, "/opt/my zig/zig", "test", hostile_path);
    defer allocator.free(hostile);
    try std.testing.expectEqualStrings("'/opt/my zig/zig' test " ++ hostile_path_word, hostile);
}

test "command lines mix fixed text, words, and path operands" {
    const allocator = std.testing.allocator;
    var line: shell_words.CommandLine = try .init(allocator, "zig test");
    defer line.deinit();
    try line.path(hostile_path);
    try line.raw("--test-filter");
    try line.word("parse $(id) 'x'");
    try std.testing.expectEqualStrings("zig test " ++ hostile_path_word ++ " --test-filter 'parse $(id) '\\''x'\\'''", line.out.items);
    // A filter is a value, so a leading dash stays (zig reads the next argv
    // entry after --test-filter as the filter whatever it starts with).
    var dash: shell_words.CommandLine = try .init(allocator, "zig test src/a.zig --test-filter");
    defer dash.deinit();
    try dash.word("-x");
    try std.testing.expectEqualStrings("zig test src/a.zig --test-filter -x", dash.out.items);
}

test "argv joins quote each argument and keep plain ones unchanged" {
    const allocator = std.testing.allocator;
    const plain = try shell_words.joinArgv(allocator, &.{ "zig", "build", "test", "-Doptimize=ReleaseSafe", "--summary", "all" });
    defer allocator.free(plain);
    try std.testing.expectEqualStrings("zig build test -Doptimize=ReleaseSafe --summary all", plain);
    const hostile = try shell_words.joinArgv(allocator, &.{ "zig", "test", hostile_path, "--test-filter", "a b" });
    defer allocator.free(hostile);
    try std.testing.expectEqualStrings("zig test " ++ hostile_path_word ++ " --test-filter 'a b'", hostile);
    const empty = try shell_words.joinArgv(allocator, &.{});
    defer allocator.free(empty);
    try std.testing.expectEqualStrings("", empty);
}

test "zig build step commands quote the step and refuse option-like names" {
    const allocator = std.testing.allocator;
    const plain = (try shell_words.zigBuildStepCommand(allocator, "test", &.{})).?;
    defer allocator.free(plain);
    try std.testing.expectEqualStrings("zig build test", plain);
    const spaced = (try shell_words.zigBuildStepCommand(allocator, "run it's $(id)", &.{"-Dtarget=x86_64-linux"})).?;
    defer allocator.free(spaced);
    try std.testing.expectEqualStrings("zig build 'run it'\\''s $(id)' -Dtarget=x86_64-linux", spaced);
    const target = (try shell_words.zigBuildStepCommand(allocator, "install", &.{"-Dtarget=$(id)"})).?;
    defer allocator.free(target);
    try std.testing.expectEqualStrings("zig build install '-Dtarget=$(id)'", target);
    // The build runner would read these as options (`--prefix=/` installs).
    try std.testing.expect(try shell_words.zigBuildStepCommand(allocator, "--prefix=/", &.{}) == null);
    try std.testing.expect(try shell_words.zigBuildStepCommand(allocator, "-Dx", &.{}) == null);
    try std.testing.expect(try shell_words.zigBuildStepCommand(allocator, "", &.{}) == null);
    try std.testing.expect(shell_words.isBuildStepName("docs"));
    try std.testing.expect(!shell_words.isBuildStepName("-h"));
}

test "single quoting always quotes" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try shell_words.appendSingleQuoted(std.testing.allocator, &out, "zig-out/bin/app");
    try std.testing.expectEqualStrings("'zig-out/bin/app'", out.items);
}

test "command helpers free partial output on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, buildEveryCommand, .{});
}

fn buildEveryCommand(allocator: std.mem.Allocator) !void {
    allocator.free(try shell_words.pathCommand(allocator, "zig test", "-" ++ hostile_path));
    allocator.free(try shell_words.joinArgv(allocator, &.{ "zig", hostile_path }));
    allocator.free(try shell_words.toolPathCommand(allocator, "my zig", "test", "-a b"));
    if (try shell_words.zigBuildStepCommand(allocator, "a b", &.{"c d"})) |line| allocator.free(line);
}
