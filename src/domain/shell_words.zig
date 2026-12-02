//! POSIX shell quoting for the command lines zigars suggests in results
//! (`verification_command`, `zig build <step>` commands, ...). zigars never
//! runs these strings through a shell, but people and agents paste them into
//! one, and the file and step names inside them come from the checkout, which
//! may be untrusted: a file named `x$(touch pwned).zig` must not become a
//! command substitution, and a name starting with `-` must not become a flag.
//! Every suggested command that carries a path, file, step name, test filter,
//! or other caller- or checkout-derived text goes through this module;
//! words that need no quoting are written unchanged. Pure and allocation-only.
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
    try appendSingleQuoted(allocator, out, word);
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
    try appendPathOperand(allocator, &out, path);
    return out.toOwnedSlice(allocator);
}

/// Appends `word` single-quoted whatever it holds, each `'` written as `'\''`.
pub fn appendSingleQuoted(allocator: std.mem.Allocator, out: *std.ArrayList(u8), word: []const u8) std.mem.Allocator.Error!void {
    try out.append(allocator, '\'');
    for (word) |c| {
        if (c == '\'') try out.appendSlice(allocator, "'\\''") else try out.append(allocator, c);
    }
    try out.append(allocator, '\'');
}

/// Appends `path` as one file operand (see `quotePathOperand`).
pub fn appendPathOperand(allocator: std.mem.Allocator, out: *std.ArrayList(u8), path: []const u8) std.mem.Allocator.Error!void {
    if (path.len == 0 or path[0] != '-') return appendQuoted(allocator, out, path);
    const prefixed = try std.mem.concat(allocator, u8, &.{ "./", path });
    defer allocator.free(prefixed);
    try appendQuoted(allocator, out, prefixed);
}

/// Returns `prefix`, a space, and `path` as one file operand: `zig test
/// 'my tests.zig'`. `prefix` is a fixed command zigars writes (no quoting).
pub fn pathCommand(allocator: std.mem.Allocator, prefix: []const u8, path: []const u8) std.mem.Allocator.Error![]u8 {
    var line: CommandLine = try .init(allocator, prefix);
    errdefer line.deinit();
    try line.path(path);
    return line.toOwnedSlice();
}

/// Returns `tool subcommand path` with `tool` (an executable path, such as the
/// configured zig) as one shell word, `subcommand` as written, and `path` as
/// one file operand: `zig ast-check 'src/my file.zig'`.
pub fn toolPathCommand(allocator: std.mem.Allocator, tool: []const u8, subcommand: []const u8, path: []const u8) std.mem.Allocator.Error![]u8 {
    var line: CommandLine = try .init(allocator, "");
    errdefer line.deinit();
    try appendQuoted(allocator, &line.out, tool);
    try line.raw(subcommand);
    try line.path(path);
    return line.toOwnedSlice();
}

/// Joins an argv into one caller-owned display command line, each argument
/// one shell word (see `appendQuoted`), so pasting it runs the same argv.
/// Arguments are kept as given: one that starts with `-` was passed as such.
pub fn joinArgv(allocator: std.mem.Allocator, argv: []const []const u8) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (argv, 0..) |arg, index| {
        if (index > 0) try out.append(allocator, ' ');
        try appendQuoted(allocator, &out, arg);
    }
    return out.toOwnedSlice(allocator);
}

/// True when `step` can be named on a `zig build` command line: not empty and
/// not starting with `-`, which the build runner parses as an option (a step
/// named `--prefix=/` would change the install prefix instead).
pub fn isBuildStepName(step: []const u8) bool {
    return step.len > 0 and step[0] != '-';
}

/// Returns `zig build <step>` followed by `extra` words (each quoted when
/// needed), or null when `step` cannot be named on the command line (see
/// `isBuildStepName`).
pub fn zigBuildStepCommand(allocator: std.mem.Allocator, step: []const u8, extra: []const []const u8) std.mem.Allocator.Error!?[]u8 {
    if (!isBuildStepName(step)) return null;
    var line: CommandLine = try .init(allocator, "zig build");
    errdefer line.deinit();
    try line.word(step);
    for (extra) |value| try line.word(value);
    return try line.toOwnedSlice();
}

/// Builds one suggested command line from fixed text zigars writes and words
/// that come from callers or the checkout, which are quoted as needed.
pub const CommandLine = struct {
    allocator: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,

    /// Starts the line with `text`, written as is.
    pub fn init(allocator: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!CommandLine {
        var line: CommandLine = .{ .allocator = allocator };
        try line.out.appendSlice(allocator, text);
        return line;
    }

    /// Frees the line; not needed after `toOwnedSlice`.
    pub fn deinit(self: *CommandLine) void {
        self.out.deinit(self.allocator);
    }

    /// Appends a space and `text` as is (fixed flags and words zigars controls).
    pub fn raw(self: *CommandLine, text: []const u8) std.mem.Allocator.Error!void {
        try self.out.append(self.allocator, ' ');
        try self.out.appendSlice(self.allocator, text);
    }

    /// Appends a space and `value` as one shell word.
    pub fn word(self: *CommandLine, value: []const u8) std.mem.Allocator.Error!void {
        try self.out.append(self.allocator, ' ');
        try appendQuoted(self.allocator, &self.out, value);
    }

    /// Appends a space and `value` as one file operand (see `quotePathOperand`).
    pub fn path(self: *CommandLine, value: []const u8) std.mem.Allocator.Error!void {
        try self.out.append(self.allocator, ' ');
        try appendPathOperand(self.allocator, &self.out, value);
    }

    /// Returns the caller-owned line and resets the builder.
    pub fn toOwnedSlice(self: *CommandLine) std.mem.Allocator.Error![]u8 {
        return self.out.toOwnedSlice(self.allocator);
    }
};
