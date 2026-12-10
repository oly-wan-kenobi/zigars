//! AST-backed text edits for the refactor tools: locating a top-level
//! declaration together with its own doc comments, and reordering top-level
//! `@import` declarations. Both take declaration boundaries from a
//! `std.zig.Ast` parse (behind the nesting guard) so an edit never splits a
//! statement or separates a declaration from its doc comments.
//!
//! A source with parse errors is still accepted: the parser only yields nodes
//! for the declarations it parsed, so those keep exact token boundaries, and a
//! project on an older supported Zig may use syntax this parser reports.
//! Callers run `syntax_guard.checkRewrite` on the result, which refuses any
//! edit that adds parse errors.

const std = @import("std");

const syntax_guard = @import("syntax_guard.zig");

const Ast = std.zig.Ast;

/// Failures shared by the AST-backed edits.
pub const Error = error{
    /// The source is nested too deeply to parse safely.
    SourceTooDeeplyNested,
} || std.mem.Allocator.Error;

/// Half-open byte range into a source buffer.
pub const Span = struct {
    start: usize,
    end: usize,
};

/// Parses `source` behind the nesting guard.
fn parseSource(allocator: std.mem.Allocator, source: []const u8) Error!syntax_guard.ParsedSource {
    return try syntax_guard.parseGuarded(allocator, .zig, source) orelse error.SourceTooDeeplyNested;
}

/// Finds the top-level `const`, `var`, or `fn` declaration named `name` and
/// returns the span to move: its own leading doc comments, its modifiers
/// (`pub`, `export`, `extern`, `inline`, ...), the declaration through its
/// closing `;` or `}`, and the rest of that line. Nothing of a neighbouring
/// declaration is included. Returns null when no such declaration exists.
pub fn declarationSpan(allocator: std.mem.Allocator, source: []const u8, name: []const u8) Error!?Span {
    var parsed = try parseSource(allocator, source);
    defer parsed.deinit(allocator);
    const tree = &parsed.tree;
    for (tree.rootDecls()) |node| {
        const name_token = declarationNameToken(tree, node) orelse continue;
        if (!identifierMatches(tree.tokenSlice(name_token), name)) continue;
        return memberSpan(tree, node);
    }
    return null;
}

/// Name token of a top-level variable or function declaration, else null.
fn declarationNameToken(tree: *const Ast, node: Ast.Node.Index) ?Ast.TokenIndex {
    if (tree.fullVarDecl(node)) |var_decl| return var_decl.ast.mut_token + 1;
    var buffer: [1]Ast.Node.Index = undefined;
    if (tree.fullFnProto(&buffer, node)) |proto| return proto.name_token;
    return null;
}

/// Compares an identifier token with the requested name; `@"name"` matches
/// both its quoted spelling and its plain content.
fn identifierMatches(token: []const u8, name: []const u8) bool {
    if (std.mem.eql(u8, token, name)) return true;
    if (token.len >= 3 and std.mem.startsWith(u8, token, "@\"") and token[token.len - 1] == '"') {
        return std.mem.eql(u8, token[2 .. token.len - 1], name);
    }
    return false;
}

/// Span of one container member including its leading doc comments and the
/// remainder of its last line.
fn memberSpan(tree: *const Ast, node: Ast.Node.Index) Span {
    const source = tree.source;
    var first = tree.firstToken(node);
    while (first > 0 and tree.tokenTag(first - 1) == .doc_comment) first -= 1;
    var last = tree.lastToken(node);
    if (last + 1 < tree.tokens.len and tree.tokenTag(last + 1) == .semicolon) last += 1;

    var start: usize = tree.tokenStart(first);
    const line_start = lineStart(source, start);
    if (isBlank(source[line_start..start])) start = line_start;
    const token_end = tree.tokenStart(last) + tree.tokenSlice(last).len;
    return .{ .start = start, .end = lineRemainderEnd(source, token_end) orelse token_end };
}

/// Offset of the first byte of the line containing `offset`.
fn lineStart(source: []const u8, offset: usize) usize {
    if (std.mem.lastIndexOfScalar(u8, source[0..offset], '\n')) |newline| return newline + 1;
    return 0;
}

/// True when `text` holds only spaces, tabs, and carriage returns.
fn isBlank(text: []const u8) bool {
    return std.mem.indexOfNone(u8, text, " \t\r") == null;
}

/// When the rest of the line after `offset` is blank or a `//` comment,
/// returns the offset just past its newline (or the end of the source).
/// Returns null when more code follows on the same line.
fn lineRemainderEnd(source: []const u8, offset: usize) ?usize {
    const newline = std.mem.indexOfScalarPos(u8, source, offset, '\n');
    const line_end = newline orelse source.len;
    const rest = std.mem.trimStart(u8, source[offset..line_end], " \t\r");
    if (rest.len != 0 and !std.mem.startsWith(u8, rest, "//")) return null;
    return if (newline) |index| index + 1 else source.len;
}

/// Returns `source` without `span`. When the removal would leave two blank
/// lines in a row, or a blank line at the very end, one of them goes too.
/// Caller owns the result.
pub fn removeSpan(allocator: std.mem.Allocator, source: []const u8, span: Span) ![]u8 {
    var start = span.start;
    var end = span.end;
    const blank_before = start == 0 or (start >= 2 and source[start - 1] == '\n' and source[start - 2] == '\n');
    if (blank_before and end < source.len and source[end] == '\n') {
        end += 1;
    } else if (end == source.len and start >= 2 and source[start - 1] == '\n' and source[start - 2] == '\n') {
        start -= 1;
    }
    return std.mem.concat(allocator, u8, &.{ source[0..start], source[end..] });
}

/// One movable import: its doc comments plus the single-line declaration.
const ImportUnit = struct {
    span: Span,
    /// The declaration statement, used to sort and deduplicate.
    key: []const u8,
    /// Position among the units in source order.
    order: usize,
};

/// Sorts and deduplicates the top-level import declarations of `source` at the
/// position of the first one. Only a complete, single-line
/// `const name = @import("...")` (optionally `pub`, optionally followed by
/// field accesses) that owns its line is moved, and it moves together with its
/// doc comments. Multi-line statements, imports that feed a call, and anything
/// else stay exactly where they are. Caller owns the result.
pub fn organizeImports(allocator: std.mem.Allocator, source: []const u8) Error![]u8 {
    var parsed = try parseSource(allocator, source);
    defer parsed.deinit(allocator);
    const tree = &parsed.tree;

    var units = std.ArrayList(ImportUnit).empty;
    defer units.deinit(allocator);
    for (tree.rootDecls()) |node| {
        var unit = importUnit(tree, node) orelse continue;
        unit.order = units.items.len;
        try units.append(allocator, unit);
    }
    if (units.items.len <= 1) return allocator.dupe(u8, source);

    const sorted = try allocator.dupe(ImportUnit, units.items);
    defer allocator.free(sorted);
    std.mem.sort(ImportUnit, sorted, {}, importUnitLessThan);

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var cursor: usize = 0;
    var index: usize = 0;
    var first_run = true;
    while (index < units.items.len) {
        // A run is a group of units with nothing between them.
        const run_start = units.items[index].span.start;
        var run_end = units.items[index].span.end;
        index += 1;
        while (index < units.items.len and units.items[index].span.start == run_end) : (index += 1) {
            run_end = units.items[index].span.end;
        }

        try out.appendSlice(allocator, source[cursor..run_start]);
        cursor = run_end;
        if (first_run) {
            first_run = false;
            var previous_key: ?[]const u8 = null;
            for (sorted) |unit| {
                if (previous_key) |key| if (std.mem.eql(u8, key, unit.key)) continue;
                previous_key = unit.key;
                const text = source[unit.span.start..unit.span.end];
                try out.appendSlice(allocator, text);
                if (text.len == 0 or text[text.len - 1] != '\n') try out.append(allocator, '\n');
            }
            continue;
        }
        // The units of a later run moved away; do not leave a doubled or trailing blank line behind.
        const blank_before = out.items.len == 0 or std.mem.endsWith(u8, out.items, "\n\n");
        if (blank_before and cursor < source.len and source[cursor] == '\n') {
            cursor += 1;
        } else if (cursor == source.len and std.mem.endsWith(u8, out.items, "\n\n")) {
            out.items.len -= 1;
        }
    }
    try out.appendSlice(allocator, source[cursor..]);
    return out.toOwnedSlice(allocator);
}

/// Orders import units by declaration text, then by source position so equal
/// declarations keep the first one (and its doc comments) in front.
fn importUnitLessThan(_: void, a: ImportUnit, b: ImportUnit) bool {
    return switch (std.mem.order(u8, a.key, b.key)) {
        .lt => true,
        .gt => false,
        .eq => a.order < b.order,
    };
}

/// Returns the movable unit for `node` when it is a complete single-line
/// import declaration that owns its line; null leaves the member in place.
fn importUnit(tree: *const Ast, node: Ast.Node.Index) ?ImportUnit {
    const source = tree.source;
    const var_decl = tree.fullVarDecl(node) orelse return null;
    if (tree.tokenTag(var_decl.ast.mut_token) != .keyword_const) return null;
    if (var_decl.extern_export_token != null or var_decl.threadlocal_token != null or var_decl.comptime_token != null) return null;
    const init_node = var_decl.ast.init_node.unwrap() orelse return null;
    if (!isImportExpression(tree, init_node)) return null;

    const decl_first = tree.firstToken(node);
    const semicolon = tree.lastToken(node) + 1;
    if (semicolon >= tree.tokens.len or tree.tokenTag(semicolon) != .semicolon) return null;
    const decl_start: usize = tree.tokenStart(decl_first);
    const decl_end: usize = tree.tokenStart(semicolon) + 1;
    if (std.mem.indexOfScalar(u8, source[decl_start..decl_end], '\n') != null) return null;
    const decl_line_start = lineStart(source, decl_start);
    if (!isBlank(source[decl_line_start..decl_start])) return null;
    const unit_end = lineRemainderEnd(source, decl_end) orelse return null;

    // Doc comments move with the declaration; each must own its line and
    // nothing but whitespace may sit between them and the declaration.
    var unit_start = decl_line_start;
    var first = decl_first;
    var next_start = decl_start;
    while (first > 0 and tree.tokenTag(first - 1) == .doc_comment) {
        first -= 1;
        const comment_start: usize = tree.tokenStart(first);
        const comment_end = comment_start + tree.tokenSlice(first).len;
        if (std.mem.indexOfNone(u8, source[comment_end..next_start], " \t\r\n") != null) return null;
        const comment_line_start = lineStart(source, comment_start);
        if (!isBlank(source[comment_line_start..comment_start])) return null;
        unit_start = comment_line_start;
        next_start = comment_start;
    }
    return .{
        .span = .{ .start = unit_start, .end = unit_end },
        .key = source[decl_start..decl_end],
        .order = 0,
    };
}

/// True for `@import(...)` optionally followed by field accesses
/// (`@import("std").mem`), false for anything that calls or computes.
fn isImportExpression(tree: *const Ast, node: Ast.Node.Index) bool {
    var current = node;
    while (tree.nodeTag(current) == .field_access) current = tree.nodeData(current).node_and_token[0];
    return switch (tree.nodeTag(current)) {
        .builtin_call_two, .builtin_call_two_comma => std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(current)), "@import"),
        else => false,
    };
}
