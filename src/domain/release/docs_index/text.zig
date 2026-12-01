//! Text helpers shared by the docs indexing domain: JSON string fields,
//! doc-comment and declaration parsing for stdlib source scans, qualified
//! std names and path hints, line lookup, and bounded or lowercased copies.
//! Leaf layer: it never imports the other docs_index modules.
const std = @import("std");

/// Reads a string field from a JSON object without taking ownership.
pub fn stringField(obj: std.json.ObjectMap, field: []const u8) ?[]const u8 {
    return switch (obj.get(field) orelse .null) {
        .string => |value| value,
        else => null,
    };
}

/// Extracts text from a Zig doc-comment line and ignores quadruple-slash comments.
pub fn docCommentText(trimmed_line: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, trimmed_line, "///")) return null;
    if (std.mem.startsWith(u8, trimmed_line, "////")) return null;
    return std.mem.trim(u8, trimmed_line[3..], " \t\r\n");
}

/// Returns the final dotted name segment after trimming whitespace.
pub fn lastNameSegment(name: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, name, " \t\r\n");
    if (std.mem.lastIndexOfScalar(u8, trimmed, '.')) |dot| return std.mem.trim(u8, trimmed[dot + 1 ..], " \t\r\n");
    return trimmed;
}

/// Converts a qualified std name into an owned relative stdlib path hint when possible.
pub fn qualifiedStdPathHint(allocator: std.mem.Allocator, name: []const u8) !?[]const u8 {
    // Normalize and constrain path handling here before any downstream filesystem action.
    const trimmed = std.mem.trim(u8, name, " \t\r\n");
    if (!std.mem.startsWith(u8, trimmed, "std.")) return null;
    const last_dot = std.mem.lastIndexOfScalar(u8, trimmed, '.') orelse return null;
    if (last_dot <= "std.".len) return null;
    const qualifier = trimmed["std.".len..last_dot];
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (qualifier) |c| {
        try out.append(allocator, if (c == '.') '/' else c);
    }
    try out.appendSlice(allocator, ".zig");
    return try out.toOwnedSlice(allocator);
}

/// Returns whether a stdlib path equals or ends with a path hint.
pub fn pathMatchesHint(path: []const u8, hint: []const u8) bool {
    return std.mem.eql(u8, path, hint) or std.mem.endsWith(u8, path, hint);
}

/// Borrowed declaration name and kind parsed from a source line.
pub const ParsedDecl = struct { name: []const u8, kind: []const u8 };

/// Returns the declaration kind for a matching declaration line.
pub fn declarationKind(line: []const u8, name: []const u8) ?[]const u8 {
    const decl = parseDeclaration(line) orelse return null;
    return if (std.mem.eql(u8, decl.name, name)) decl.kind else null;
}

/// Parses a declaration line into borrowed declaration name and kind slices.
pub fn parseDeclaration(line: []const u8) ?ParsedDecl {
    // Normalize input here so downstream paths can rely on validated shape.
    var rest = std.mem.trim(u8, line, " \t");
    if (std.mem.startsWith(u8, rest, "pub ")) rest = rest[4..];
    while (true) {
        if (std.mem.startsWith(u8, rest, "inline ")) rest = rest[7..] else if (std.mem.startsWith(u8, rest, "extern ")) rest = rest[7..] else break;
    }
    const kinds = [_]struct { prefix: []const u8, kind: []const u8 }{
        .{ .prefix = "const ", .kind = "const" },
        .{ .prefix = "fn ", .kind = "fn" },
        .{ .prefix = "var ", .kind = "var" },
    };
    for (kinds) |entry| {
        if (!std.mem.startsWith(u8, rest, entry.prefix)) continue;
        const name_start = entry.prefix.len;
        var name_end = name_start;
        while (name_end < rest.len and isIdentChar(rest[name_end])) name_end += 1;
        if (name_end > name_start) return .{ .name = rest[name_start..name_end], .kind = entry.kind };
    }
    return null;
}

/// Returns whether a byte is accepted in a Zig identifier name.
pub fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// Builds an owned dotted documentation name from path and declaration name.
pub fn qualifiedNameForDecl(allocator: std.mem.Allocator, path: []const u8, decl_name: []const u8) ![]const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const stem = if (std.mem.endsWith(u8, path, ".zig")) path[0 .. path.len - 4] else path;
    var module: std.ArrayList(u8) = .empty;
    defer module.deinit(allocator);
    try module.appendSlice(allocator, "std");
    if (!std.mem.eql(u8, stem, "std")) {
        try module.append(allocator, '.');
        for (stem) |c| try module.append(allocator, if (c == '/') '.' else c);
    }
    return std.fmt.allocPrint(allocator, "{s}.{s}", .{ module.items, decl_name });
}

/// Collects adjacent preceding doc comments into owned text.
pub fn docCommentsBefore(allocator: std.mem.Allocator, text: []const u8, index: usize) ![]const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const start = lineStart(text, index);
    var first = start;
    while (first > 0) {
        const prev_end = first - 1;
        const prev_start = lineStart(text, prev_end);
        const trimmed = std.mem.trim(u8, text[prev_start..prev_end], " \t\r\n");
        if (docCommentText(trimmed) == null) break;
        first = prev_start;
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    while (first < start) {
        const end = std.mem.indexOfScalarPos(u8, text, first, '\n') orelse start;
        if (docCommentText(std.mem.trim(u8, text[first..end], " \t\r\n"))) |comment| {
            if (out.items.len > 0) try out.append(allocator, '\n');
            try out.appendSlice(allocator, comment);
        }
        first = @min(end + 1, start);
    }
    return out.toOwnedSlice(allocator);
}

/// Counts newline-separated doc comment lines in an extracted comment block.
pub fn countDocCommentLines(comments: []const u8) usize {
    if (comments.len == 0) return 0;
    var count: usize = 1;
    for (comments) |c| {
        if (c == '\n') count += 1;
    }
    return count;
}

/// Returns the byte index where the containing line begins.
pub fn lineStart(text: []const u8, index: usize) usize {
    var start = @min(index, text.len);
    while (start > 0 and text[start - 1] != '\n') start -= 1;
    return start;
}

/// Converts a byte offset into a 1-based line number.
pub fn lineNumber(text: []const u8, index: usize) usize {
    var line: usize = 1;
    for (text[0..@min(index, text.len)]) |c| {
        if (c == '\n') line += 1;
    }
    return line;
}

/// Returns the trimmed line containing a byte offset.
pub fn lineAt(text: []const u8, index: usize) []const u8 {
    var start = @min(index, text.len);
    while (start > 0 and text[start - 1] != '\n') start -= 1;
    var end = @min(index, text.len);
    while (end < text.len and text[end] != '\n') end += 1;
    return std.mem.trim(u8, text[start..end], " \t\r\n");
}

/// Returns an owned trimmed string, truncating with an ellipsis when needed.
pub fn shortString(allocator: std.mem.Allocator, input: []const u8, limit: usize) ![]const u8 {
    const trimmed = std.mem.trim(u8, input, " \t\r\n");
    if (trimmed.len <= limit) return allocator.dupe(u8, trimmed);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(allocator, trimmed[0..limit]);
    try out.appendSlice(allocator, "...");
    return out.toOwnedSlice(allocator);
}

/// Returns an allocator-owned ASCII-lowercase copy of input text.
pub fn asciiLowerAlloc(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, input.len);
    for (input, 0..) |c, i| out[i] = std.ascii.toLower(c);
    return out;
}
