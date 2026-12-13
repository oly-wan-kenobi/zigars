//! Parser-backed Zig source summaries and heuristic fallback scanners.
//!
//! Public result structures own their retained slices; callers must release
//! them with the matching `deinit` method.
const std = @import("std");
const shell_words = @import("../shell_words.zig");
const syntax_nesting = @import("syntax_nesting.zig");

/// Parse completeness state for a source summary.
pub const ParseStatus = enum {
    ok,
    syntax_errors,
    heuristic_fallback,
    /// The source nests too deeply to hand to the recursive in-process
    /// parser; the summary holds token- and line-level evidence only.
    nesting_too_deep,
};

/// Parser result metadata carried beside partial source evidence.
pub const ParseMetadata = struct {
    status: ParseStatus = .ok,
    partial_result: bool = false,
    result_complete: bool = true,
    parse_error_count: i64 = 0,
};

/// Declaration summary with allocator-owned kind/name/signature fields.
pub const Declaration = struct {
    line: usize,
    kind: []const u8,
    name: ?[]const u8 = null,
    public: bool = false,
    is_comptime: bool = false,
    depth: usize = 0,
    signature: []const u8,

    /// Frees owned text fields allocated while parsing or scanning.
    pub fn deinit(self: Declaration, allocator: std.mem.Allocator) void {
        allocator.free(self.kind);
        if (self.name) |name| allocator.free(name);
        allocator.free(self.signature);
    }
};

/// Import evidence with allocator-owned file/import/alias/declaration text.
pub const Import = struct {
    file: []const u8,
    line: usize,
    import: []const u8,
    alias: ?[]const u8 = null,
    declaration: []const u8,

    /// Frees owned text fields allocated while parsing import evidence.
    pub fn deinit(self: Import, allocator: std.mem.Allocator) void {
        allocator.free(self.file);
        allocator.free(self.import);
        if (self.alias) |alias| allocator.free(alias);
        allocator.free(self.declaration);
    }
};

/// Test declaration evidence plus a suggested focused test command.
pub const TestDecl = struct {
    file: []const u8,
    line: usize,
    name: ?[]const u8 = null,
    declaration: []const u8,
    command: []const u8,

    /// Frees owned text fields allocated for test evidence.
    pub fn deinit(self: TestDecl, allocator: std.mem.Allocator) void {
        allocator.free(self.file);
        if (self.name) |name| allocator.free(name);
        allocator.free(self.declaration);
        allocator.free(self.command);
    }
};

/// Owned list returned by heuristic declaration scans.
pub const DeclarationList = struct {
    items: []Declaration,

    /// Frees every declaration and the backing slice.
    pub fn deinit(self: DeclarationList, allocator: std.mem.Allocator) void {
        for (self.items) |item| item.deinit(allocator);
        allocator.free(self.items);
    }
};

/// Owned parser-backed summary of declarations, imports, and tests.
pub const SourceSummary = struct {
    parse: ParseMetadata,
    declarations: []Declaration,
    imports: []Import,
    tests: []TestDecl,

    /// Frees all owned evidence slices and their nested strings.
    pub fn deinit(self: SourceSummary, allocator: std.mem.Allocator) void {
        for (self.declarations) |item| item.deinit(allocator);
        allocator.free(self.declarations);
        for (self.imports) |item| item.deinit(allocator);
        allocator.free(self.imports);
        for (self.tests) |item| item.deinit(allocator);
        allocator.free(self.tests);
    }
};

/// Returns the serialized token for parse metadata.
pub fn parseStatusName(status: ParseStatus) []const u8 {
    return @tagName(status);
}

/// Parses one Zig source file and returns owned declaration/import/test evidence.
pub fn parseSourceSummary(allocator: std.mem.Allocator, file: []const u8, contents: []const u8) !SourceSummary {
    const source = try allocator.dupeSentinel(u8, contents, 0);
    defer allocator.free(source);

    var declarations: std.ArrayList(Declaration) = .empty;
    var imports: std.ArrayList(Import) = .empty;
    var tests: std.ArrayList(TestDecl) = .empty;
    errdefer {
        deinitDeclarations(allocator, declarations.items);
        declarations.deinit(allocator);
        deinitImports(allocator, imports.items);
        imports.deinit(allocator);
        deinitTests(allocator, tests.items);
        tests.deinit(allocator);
    }

    var lines = try LineIndex.init(allocator, source);
    defer lines.deinit(allocator);

    var parse: ParseMetadata = .{ .status = .nesting_too_deep, .partial_result = true, .result_complete = false };
    if (syntax_nesting.scan(source).too_deep) {
        // The recursive parser would exhaust the native stack on this input,
        // so report what a flat token and line scan can see.
        try appendLineDeclarations(allocator, source, &declarations);
        try appendTokenEvidence(allocator, file, source, lines, &imports, &tests);
    } else {
        var tree = try std.zig.Ast.parse(allocator, source, .{ .mode = .zig });
        defer tree.deinit(allocator);
        const view: AstView = .{ .tree = &tree, .lines = lines, .complete = tree.errors.len == 0 };
        try appendAstDecls(allocator, view, tree.rootDecls(), &declarations, 0);
        try appendAstImports(allocator, file, view, &imports);
        try appendAstTests(allocator, file, view, &tests);
        parse = parseMetadata(tree);
    }

    const owned_declarations = try declarations.toOwnedSlice(allocator);
    errdefer {
        deinitDeclarations(allocator, owned_declarations);
        allocator.free(owned_declarations);
    }
    const owned_imports = try imports.toOwnedSlice(allocator);
    errdefer {
        deinitImports(allocator, owned_imports);
        allocator.free(owned_imports);
    }
    const owned_tests = try tests.toOwnedSlice(allocator);
    errdefer {
        deinitTests(allocator, owned_tests);
        allocator.free(owned_tests);
    }
    return .{
        .parse = parse,
        .declarations = owned_declarations,
        .imports = owned_imports,
        .tests = owned_tests,
    };
}

/// Parses `contents` with the in-process `std.zig.Ast` and returns the number
/// of syntax errors; zero means this parser release accepts the source.
/// A source nested too deeply to parse in-process counts as one error, since
/// this parser cannot accept it.
pub fn syntaxErrorCount(allocator: std.mem.Allocator, contents: []const u8) error{OutOfMemory}!usize {
    var tree = parseAst(allocator, contents) catch |err| switch (err) {
        error.NestingTooDeep => return 1,
        error.OutOfMemory => return error.OutOfMemory,
    };
    const parsed_source = tree.source;
    defer allocator.free(parsed_source);
    defer tree.deinit(allocator);
    return tree.errors.len;
}

/// One `@import("...")` occurrence found in the token stream.
pub const ImportTarget = struct {
    /// Raw string-literal token text, including the quotes.
    literal: []const u8,
    /// Byte offset of the `@import` token.
    offset: usize,
};

/// Walks the `@import("...")` calls of a Zig source by token, so text inside
/// comments, string literals and multiline strings is never reported.
pub const ImportTargetIterator = struct {
    tokenizer: std.zig.Tokenizer,
    source: [:0]const u8,

    pub fn init(source: [:0]const u8) ImportTargetIterator {
        return .{ .tokenizer = std.zig.Tokenizer.init(source), .source = source };
    }

    pub fn next(self: *ImportTargetIterator) ?ImportTarget {
        var token = self.tokenizer.next();
        while (token.tag != .eof) {
            if (token.tag != .builtin or !std.mem.eql(u8, self.source[token.loc.start..token.loc.end], "@import")) {
                token = self.tokenizer.next();
                continue;
            }
            const import_start = token.loc.start;
            token = self.tokenizer.next();
            if (token.tag != .l_paren) continue;
            token = self.tokenizer.next();
            if (token.tag != .string_literal) continue;
            return .{ .literal = self.source[token.loc.start..token.loc.end], .offset = import_start };
        }
        return null;
    }
};

/// Decoded import name of `target` (the value of its string literal),
/// allocator-owned.
pub fn importTargetName(allocator: std.mem.Allocator, target: ImportTarget) ![]const u8 {
    return stringLiteralText(allocator, target.literal);
}

/// Scans source text for top-level-looking declarations without parsing Zig.
pub fn heuristicDeclarations(allocator: std.mem.Allocator, contents: []const u8) !DeclarationList {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var declarations: std.ArrayList(Declaration) = .empty;
    errdefer {
        deinitDeclarations(allocator, declarations.items);
        declarations.deinit(allocator);
    }

    var lines = std.mem.splitScalar(u8, contents, '\n');
    var line_no: usize = 1;
    while (lines.next()) |line| : (line_no += 1) {
        const trimmed = std.mem.trim(u8, line, " \t");
        const kind = declKind(trimmed) orelse continue;
        try appendOwnedDeclaration(allocator, &declarations, try declarationFromLine(allocator, line_no, trimmed, kind, 0, false));
    }
    return .{ .items = try declarations.toOwnedSlice(allocator) };
}

/// Renders heuristic declaration evidence as markdown for advisory tools.
pub fn declarationSummaryText(allocator: std.mem.Allocator, file: []const u8, contents: []const u8) ![]u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, "# Declaration summary for {s}\n\n", .{file});
    try out.appendSlice(allocator, "Capability tier: advisory_orientation. Confidence: medium heuristic text scan (orientation_only). Verify with `zig_decl_summary` (engine=ast), ZLS, or `zig ast-check` before making destructive edits.\n\n");

    var lines = std.mem.splitScalar(u8, contents, '\n');
    var line_no: usize = 1;
    var count: usize = 0;
    while (lines.next()) |line| : (line_no += 1) {
        const trimmed = std.mem.trim(u8, line, " \t");
        if (isDeclarationSummaryLine(trimmed)) {
            count += 1;
            try out.print(allocator, "- {d}: `{s}`\n", .{ line_no, trimmed });
        }
    }
    if (count == 0) try out.appendSlice(allocator, "No top-level-looking declarations found.\n");
    return out.toOwnedSlice(allocator);
}

/// Renders allocation keyword matches as advisory markdown.
pub fn allocationSummaryText(allocator: std.mem.Allocator, file: []const u8, contents: []const u8) ![]u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return keywordSummaryText(allocator, file, contents, "allocation-related sites", &.{
        ".alloc(",
        ".create(",
        ".dupe(",
        "ArrayList",
        "ArenaAllocator",
        "GeneralPurposeAllocator",
    }, "Capability tier: advisory_orientation. Confidence: low heuristic keyword scan (orientation_only). Review matches before acting.\n\n");
}

/// Renders error-related keyword matches as advisory markdown.
pub fn errorSetSummaryText(allocator: std.mem.Allocator, file: []const u8, contents: []const u8) ![]u8 {
    // Use broad keyword coverage intentionally; this view is advisory rather than parser-precise.
    return keywordSummaryText(allocator, file, contents, "error-related sites", &.{
        "error{",
        "anyerror",
        "catch",
        "try ",
        "!",
    }, "Capability tier: advisory_orientation. Confidence: low heuristic keyword scan (orientation_only). Review matches before acting.\n\n");
}

/// Renders public-looking API declarations as advisory markdown.
pub fn publicApiSummaryText(allocator: std.mem.Allocator, file: []const u8, contents: []const u8) ![]u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return keywordSummaryText(allocator, file, contents, "public API declarations", &.{
        "pub const ",
        "pub var ",
        "pub fn ",
        "pub extern ",
        "pub export ",
    }, "Capability tier: advisory_orientation. Confidence: medium heuristic keyword scan (advisory). Comparison basis is public-looking source lines; verify API changes with `zig_decl_summary` (engine=ast), ZLS, compiler checks, and release review.\n\n");
}

/// Renders private-looking declaration candidates that still need reference checks.
pub fn deadDeclCandidatesText(allocator: std.mem.Allocator, file: []const u8, contents: []const u8) ![]u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, "# Dead declaration candidates for {s}\n\n", .{file});
    try out.appendSlice(allocator, "Capability tier: advisory_orientation. Confidence: low heuristic (orientation_only). Private declarations listed here still need ZLS references, workspace search, and tests before deletion.\n\n");

    var lines = std.mem.splitScalar(u8, contents, '\n');
    var line_no: usize = 1;
    var count: usize = 0;
    while (lines.next()) |line| : (line_no += 1) {
        const trimmed = std.mem.trim(u8, line, " \t");
        if (std.mem.startsWith(u8, trimmed, "const ") or std.mem.startsWith(u8, trimmed, "fn ")) {
            count += 1;
            try out.print(allocator, "- {d}: `{s}`\n", .{ line_no, trimmed });
        }
    }
    if (count == 0) try out.appendSlice(allocator, "No obvious private top-level declarations found.\n");
    return out.toOwnedSlice(allocator);
}

/// Shared markdown renderer for text-scan evidence tools.
fn keywordSummaryText(
    allocator: std.mem.Allocator,
    file: []const u8,
    contents: []const u8,
    title: []const u8,
    keywords: []const []const u8,
    confidence_line: []const u8,
) ![]u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, "# {s} for {s}\n\n", .{ title, file });
    try out.appendSlice(allocator, confidence_line);

    var lines = std.mem.splitScalar(u8, contents, '\n');
    var line_no: usize = 1;
    var count: usize = 0;
    while (lines.next()) |line| : (line_no += 1) {
        for (keywords) |keyword| {
            if (std.mem.indexOf(u8, line, keyword) != null) {
                count += 1;
                try out.print(allocator, "- {d}: `{s}`\n", .{ line_no, std.mem.trim(u8, line, " \t") });
                break;
            }
        }
    }
    if (count == 0) try out.appendSlice(allocator, "No matches found.\n");
    return out.toOwnedSlice(allocator);
}

/// Parses Zig source with an owned NUL-terminated source buffer. Returns
/// `error.NestingTooDeep` instead of parsing when the recursive parser could
/// exhaust the native stack on this input.
fn parseAst(allocator: std.mem.Allocator, contents: []const u8) error{ OutOfMemory, NestingTooDeep }!std.zig.Ast {
    const source = try allocator.dupeSentinel(u8, contents, 0);
    // Ast.deinit does not free tree.source, so the duped buffer must be freed if parse fails.
    errdefer allocator.free(source);
    try syntax_nesting.check(source);
    return std.zig.Ast.parse(allocator, source, .{ .mode = .zig });
}

/// Byte offsets of every line start, for repeated offset-to-line lookups
/// without rescanning the source.
const LineIndex = struct {
    starts: []const u32,

    fn init(allocator: std.mem.Allocator, source: []const u8) !LineIndex {
        var starts: std.ArrayList(u32) = .empty;
        errdefer starts.deinit(allocator);
        try starts.append(allocator, 0);
        for (source, 0..) |byte, index| {
            if (byte == '\n') try starts.append(allocator, @intCast(index + 1));
        }
        return .{ .starts = try starts.toOwnedSlice(allocator) };
    }

    fn deinit(self: LineIndex, allocator: std.mem.Allocator) void {
        allocator.free(self.starts);
    }

    /// One-based line holding `offset`.
    fn lineOf(self: LineIndex, offset: usize) usize {
        var low: usize = 0;
        var high: usize = self.starts.len;
        while (high - low > 1) {
            const mid = low + (high - low) / 2;
            if (self.starts[mid] <= offset) low = mid else high = mid;
        }
        return low + 1;
    }
};

/// Parsed tree plus what the summary walkers need to read it safely.
const AstView = struct {
    tree: *const std.zig.Ast,
    lines: LineIndex,
    /// False when the parser reported errors. Nodes of such a tree can lack
    /// parts `Ast.lastToken` assumes exist (a prototype without a return type,
    /// for one), so node extents are only used when this is true.
    complete: bool,

    fn lineOfToken(self: AstView, token: std.zig.Ast.TokenIndex) usize {
        return self.lines.lineOf(self.tree.tokenStart(token));
    }

    /// Source text of `node`. For a tree with errors it is read from the
    /// tokens after `first_token` (see `errorTreeDeclText`), which never needs
    /// the node's end.
    fn nodeText(self: AstView, node: std.zig.Ast.Node.Index, first_token: std.zig.Ast.TokenIndex) []const u8 {
        if (self.complete) return compactNodeSource(self.tree.getNodeSource(node));
        return compactNodeSource(errorTreeDeclText(self.tree, first_token));
    }
};

/// Longest declaration text taken from a source that did not parse cleanly.
/// Each declaration's text is bounded, so a long line holding many
/// declarations yields output linear in its length, not quadratic.
pub const max_error_tree_text: usize = 200;

/// Text of the declaration that starts at `first_token` in a tree with errors:
/// through the `;` or the closing `}` that ends it, else to the end of its
/// line, and never more than `max_error_tree_text` bytes. Only token starts
/// and tags are read, which every error tree has.
fn errorTreeDeclText(tree: *const std.zig.Ast, first_token: std.zig.Ast.TokenIndex) []const u8 {
    const source = tree.source;
    const start = tree.tokenStart(first_token);
    const line = boundedLine(source, start);
    const bound = start + line.len;
    var depth: usize = 0;
    var token = first_token;
    while (token < tree.tokens.len and tree.tokenStart(token) < bound) : (token += 1) {
        const at = tree.tokenStart(token);
        switch (tree.tokenTag(token)) {
            .l_paren, .l_bracket, .l_brace => depth += 1,
            // A closer of an enclosing construct ends the declaration before it.
            .r_paren, .r_bracket => {
                if (depth == 0) return source[start..at];
                depth -= 1;
            },
            .r_brace => {
                if (depth == 0) return source[start..at];
                depth -= 1;
                if (depth != 0) continue;
                const next = token + 1;
                const semicolon = next < tree.tokens.len and tree.tokenTag(next) == .semicolon and tree.tokenStart(next) < bound;
                return source[start..if (semicolon) tree.tokenStart(next) + 1 else at + 1];
            },
            .semicolon => if (depth == 0) return source[start .. at + 1],
            else => {},
        }
    }
    return line;
}

/// `source` from `start` to the end of its line, at most
/// `max_error_tree_text` bytes and never cut inside a UTF-8 sequence.
fn boundedLine(source: []const u8, start: usize) []const u8 {
    const limit = @min(source.len, start + max_error_tree_text);
    var end = std.mem.indexOfScalarPos(u8, source[0..limit], start, '\n') orelse limit;
    while (end > start and end < source.len and source[end] & 0xC0 == 0x80) end -= 1;
    return source[start..end];
}

/// Converts AST diagnostics into summary completeness metadata.
fn parseMetadata(tree: std.zig.Ast) ParseMetadata {
    // Normalize input here so downstream paths can rely on validated shape.
    const has_errors = tree.errors.len != 0;
    return .{
        .status = if (has_errors) .syntax_errors else .ok,
        .partial_result = has_errors,
        .result_complete = !has_errors,
        .parse_error_count = @intCast(tree.errors.len),
    };
}

/// Appends declarations from AST nodes into caller-owned storage; allocation failures are returned.
fn appendAstDecls(allocator: std.mem.Allocator, view: AstView, nodes: []const std.zig.Ast.Node.Index, declarations: *std.ArrayList(Declaration), depth: usize) anyerror!void {
    for (nodes) |node| try appendAstDecl(allocator, view, node, declarations, depth);
}

/// Appends one AST declaration summary and descends into containers when needed.
fn appendAstDecl(allocator: std.mem.Allocator, view: AstView, node: std.zig.Ast.Node.Index, declarations: *std.ArrayList(Declaration), depth: usize) anyerror!void {
    // Append in deterministic order so completion and snapshot output remain stable.
    const tree = view.tree;
    switch (tree.nodeTag(node)) {
        .global_var_decl, .simple_var_decl, .aligned_var_decl => {
            const decl = tree.fullVarDecl(node).?;
            try appendOwnedDeclaration(allocator, declarations, try astVarDecl(allocator, view, node, decl, depth));
            if (decl.ast.init_node.unwrap()) |init_node| try appendAstContainerOrBlockDecls(allocator, view, init_node, declarations, depth + 1);
        },
        .fn_decl, .fn_proto, .fn_proto_multi, .fn_proto_one, .fn_proto_simple => {
            var buffer: [1]std.zig.Ast.Node.Index = undefined;
            const proto = tree.fullFnProto(&buffer, node).?;
            try appendOwnedDeclaration(allocator, declarations, try astFnDecl(allocator, view, node, proto, depth));
        },
        .test_decl => try appendOwnedDeclaration(allocator, declarations, try astTestDecl(allocator, view, node, depth)),
        .@"comptime" => try appendAstContainerOrBlockDecls(allocator, view, tree.nodeData(node).node, declarations, depth + 1),
        else => try appendAstContainerOrBlockDecls(allocator, view, node, declarations, depth),
    }
}

/// Appends child declarations from AST containers or blocks at the next depth.
fn appendAstContainerOrBlockDecls(allocator: std.mem.Allocator, view: AstView, node: std.zig.Ast.Node.Index, declarations: *std.ArrayList(Declaration), depth: usize) anyerror!void {
    // Append in deterministic order so completion and snapshot output remain stable.
    var container_buffer: [2]std.zig.Ast.Node.Index = undefined;
    if (view.tree.fullContainerDecl(&container_buffer, node)) |container| {
        try appendAstDecls(allocator, view, container.ast.members, declarations, depth);
        return;
    }
    var block_buffer: [2]std.zig.Ast.Node.Index = undefined;
    if (view.tree.blockStatements(&block_buffer, node)) |statements| {
        try appendAstDecls(allocator, view, statements, declarations, depth);
    }
}

/// Builds an owned declaration summary from an AST variable declaration.
fn astVarDecl(allocator: std.mem.Allocator, view: AstView, node: std.zig.Ast.Node.Index, decl: std.zig.Ast.full.VarDecl, depth: usize) !Declaration {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const tree = view.tree.*;
    const kind = try allocator.dupe(u8, tree.tokenSlice(decl.ast.mut_token));
    errdefer allocator.free(kind);
    const name = try astOptionalIdentifier(allocator, tree, decl.ast.mut_token + 1);
    errdefer if (name) |owned| allocator.free(owned);
    const first_token = decl.firstToken();
    const signature = try allocator.dupe(u8, view.nodeText(node, first_token));
    return .{
        .line = view.lineOfToken(first_token),
        .kind = kind,
        .name = name,
        .public = decl.visib_token != null,
        .is_comptime = decl.comptime_token != null,
        .depth = depth,
        .signature = signature,
    };
}

/// Builds an owned declaration summary from an AST function declaration.
fn astFnDecl(allocator: std.mem.Allocator, view: AstView, node: std.zig.Ast.Node.Index, proto: std.zig.Ast.full.FnProto, depth: usize) !Declaration {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const kind = try allocator.dupe(u8, "fn");
    errdefer allocator.free(kind);
    const name = if (proto.name_token) |token| try allocator.dupe(u8, view.tree.tokenSlice(token)) else null;
    errdefer if (name) |owned| allocator.free(owned);
    const first_token = proto.firstToken();
    const signature = try allocator.dupe(u8, view.nodeText(node, first_token));
    return .{
        .line = view.lineOfToken(first_token),
        .kind = kind,
        .name = name,
        .public = proto.visib_token != null,
        .is_comptime = false,
        .depth = depth,
        .signature = signature,
    };
}

/// Builds an owned declaration summary from an AST test declaration.
fn astTestDecl(allocator: std.mem.Allocator, view: AstView, node: std.zig.Ast.Node.Index, depth: usize) !Declaration {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const kind = try allocator.dupe(u8, "test");
    errdefer allocator.free(kind);
    const name = try astTestName(allocator, view.tree.*, node);
    errdefer if (name) |owned| allocator.free(owned);
    const first_token = view.tree.nodeMainToken(node);
    const signature = try allocator.dupe(u8, view.nodeText(node, first_token));
    return .{
        .line = view.lineOfToken(first_token),
        .kind = kind,
        .name = name,
        .public = false,
        .is_comptime = false,
        .depth = depth,
        .signature = signature,
    };
}

/// Appends import evidence from AST builtin import calls; allocation failures are returned.
fn appendAstImports(allocator: std.mem.Allocator, file: []const u8, view: AstView, imports: *std.ArrayList(Import)) !void {
    // Append in deterministic order so completion and snapshot output remain stable.
    const tree = view.tree;
    // std.zig.Ast has no parent pointers, so collect the declaration that
    // binds each initializer once instead of searching all nodes per import.
    var alias_tokens: std.AutoHashMapUnmanaged(std.zig.Ast.Node.Index, std.zig.Ast.TokenIndex) = .empty;
    defer alias_tokens.deinit(allocator);
    for (0..tree.nodes.len) |node_i| {
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@as(u32, @intCast(node_i)));
        switch (tree.nodeTag(node)) {
            .global_var_decl, .simple_var_decl, .aligned_var_decl => {
                const decl = tree.fullVarDecl(node).?;
                const init_node = decl.ast.init_node.unwrap() orelse continue;
                const entry = try alias_tokens.getOrPut(allocator, init_node);
                if (!entry.found_existing) entry.value_ptr.* = decl.ast.mut_token + 1;
            },
            else => {},
        }
    }

    var buffer: [2]std.zig.Ast.Node.Index = undefined;
    for (0..tree.nodes.len) |node_i| {
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@as(u32, @intCast(node_i)));
        const tag = tree.nodeTag(node);
        if (tag != .builtin_call and tag != .builtin_call_comma and tag != .builtin_call_two and tag != .builtin_call_two_comma) continue;
        if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@import")) continue;
        const params = tree.builtinCallParams(&buffer, node) orelse continue;
        if (params.len == 0 or tree.nodeTag(params[0]) != .string_literal) continue;
        try appendOwnedImport(allocator, imports, try astImportDecl(allocator, file, view, node, params[0], alias_tokens.get(node)));
    }
}

/// Appends test declaration evidence from AST test nodes; allocation failures are returned.
fn appendAstTests(allocator: std.mem.Allocator, file: []const u8, view: AstView, tests: *std.ArrayList(TestDecl)) !void {
    const tree = view.tree;
    for (0..tree.nodes.len) |node_i| {
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@as(u32, @intCast(node_i)));
        if (tree.nodeTag(node) != .test_decl) continue;
        try appendOwnedTestDecl(allocator, tests, try astTestRun(allocator, file, view, node));
    }
}

/// Appends line-scan declarations for sources that are not parsed.
fn appendLineDeclarations(allocator: std.mem.Allocator, contents: []const u8, declarations: *std.ArrayList(Declaration)) !void {
    var lines = std.mem.splitScalar(u8, contents, '\n');
    var line_no: usize = 1;
    while (lines.next()) |line| : (line_no += 1) {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        const kind = declKind(trimmed) orelse continue;
        try appendOwnedDeclaration(allocator, declarations, try declarationFromLine(allocator, line_no, trimmed, kind, 0, false));
    }
}

/// Appends import and test evidence read straight from the token stream, for
/// sources that are not parsed. Aliases come from `const name = @import(...)`.
fn appendTokenEvidence(
    allocator: std.mem.Allocator,
    file: []const u8,
    source: [:0]const u8,
    lines: LineIndex,
    imports: *std.ArrayList(Import),
    tests: *std.ArrayList(TestDecl),
) !void {
    var tokenizer = std.zig.Tokenizer.init(source);
    // The three tokens before the current one, oldest first.
    var history: [3]std.zig.Token = @splat(.{ .tag = .invalid, .loc = .{ .start = 0, .end = 0 } });
    var token = tokenizer.next();
    while (token.tag != .eof) {
        const current = token;
        token = tokenizer.next();
        defer history = .{ history[1], history[2], current };
        const text = source[current.loc.start..current.loc.end];
        if (current.tag == .builtin and std.mem.eql(u8, text, "@import")) {
            if (token.tag != .l_paren) continue;
            const literal = tokenizer.next();
            if (literal.tag != .string_literal) {
                token = literal;
                continue;
            }
            token = tokenizer.next();
            const end = if (token.tag == .r_paren) token.loc.end else literal.loc.end;
            const binds_name = history[2].tag == .equal and history[1].tag == .identifier and
                (history[0].tag == .keyword_const or history[0].tag == .keyword_var);
            const alias: ?[]const u8 = if (binds_name) source[history[1].loc.start..history[1].loc.end] else null;
            try appendOwnedImport(allocator, imports, try importEvidence(
                allocator,
                file,
                lines.lineOf(current.loc.start),
                source[literal.loc.start..literal.loc.end],
                alias,
                source[current.loc.start..end],
            ));
        } else if (current.tag == .keyword_test) {
            const named = token.tag == .string_literal or token.tag == .identifier;
            const name_text: ?[]const u8 = if (named) source[token.loc.start..token.loc.end] else null;
            try appendOwnedTestDecl(allocator, tests, try testEvidence(
                allocator,
                file,
                lines.lineOf(current.loc.start),
                name_text,
                compactNodeSource(boundedLine(source, current.loc.start)),
            ));
        }
    }
}

/// Builds owned import evidence from borrowed text.
fn importEvidence(allocator: std.mem.Allocator, file: []const u8, line: usize, literal: []const u8, alias: ?[]const u8, declaration: []const u8) !Import {
    const file_owned = try allocator.dupe(u8, file);
    errdefer allocator.free(file_owned);
    const import_owned = try stringLiteralText(allocator, literal);
    errdefer allocator.free(import_owned);
    const alias_owned = if (alias) |text| try allocator.dupe(u8, text) else null;
    errdefer if (alias_owned) |owned| allocator.free(owned);
    const declaration_owned = try allocator.dupe(u8, declaration);
    return .{
        .file = file_owned,
        .line = line,
        .import = import_owned,
        .alias = alias_owned,
        .declaration = declaration_owned,
    };
}

/// Builds owned test evidence from borrowed text; `name` is a raw string
/// literal or identifier token.
fn testEvidence(allocator: std.mem.Allocator, file: []const u8, line: usize, name: ?[]const u8, declaration: []const u8) !TestDecl {
    const file_owned = try allocator.dupe(u8, file);
    errdefer allocator.free(file_owned);
    const name_owned = if (name) |text| try stringLiteralText(allocator, text) else null;
    errdefer if (name_owned) |owned| allocator.free(owned);
    const declaration_owned = try allocator.dupe(u8, declaration);
    errdefer allocator.free(declaration_owned);
    const command = try shell_words.pathCommand(allocator, "zig test", file);
    return .{
        .file = file_owned,
        .line = line,
        .name = name_owned,
        .declaration = declaration_owned,
        .command = command,
    };
}

/// Appends an owned declaration and releases it if append fails.
fn appendOwnedDeclaration(allocator: std.mem.Allocator, declarations: *std.ArrayList(Declaration), declaration: Declaration) !void {
    var owned = declaration;
    errdefer owned.deinit(allocator);
    try declarations.append(allocator, owned);
}

/// Appends owned import evidence and releases it if append fails.
fn appendOwnedImport(allocator: std.mem.Allocator, imports: *std.ArrayList(Import), import: Import) !void {
    var owned = import;
    errdefer owned.deinit(allocator);
    try imports.append(allocator, owned);
}

/// Appends owned test evidence and releases it if append fails.
fn appendOwnedTestDecl(allocator: std.mem.Allocator, tests: *std.ArrayList(TestDecl), test_decl: TestDecl) !void {
    var owned = test_decl;
    errdefer owned.deinit(allocator);
    try tests.append(allocator, owned);
}

/// Builds owned import evidence from an AST builtin import call.
fn astImportDecl(
    allocator: std.mem.Allocator,
    file: []const u8,
    view: AstView,
    node: std.zig.Ast.Node.Index,
    import_node: std.zig.Ast.Node.Index,
    alias_token: ?std.zig.Ast.TokenIndex,
) !Import {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const tree = view.tree.*;
    const file_owned = try allocator.dupe(u8, file);
    errdefer allocator.free(file_owned);
    const import_owned = try astStringLiteral(allocator, tree, import_node);
    errdefer allocator.free(import_owned);
    const alias = if (alias_token) |token| try astOptionalIdentifier(allocator, tree, token) else null;
    errdefer if (alias) |owned| allocator.free(owned);
    const first_token = tree.nodeMainToken(node);
    const declaration = try allocator.dupe(u8, if (view.complete) tree.getNodeSource(node) else importCallText(tree, first_token, tree.nodeMainToken(import_node)));
    return .{
        .file = file_owned,
        .line = view.lineOfToken(first_token),
        .import = import_owned,
        .alias = alias,
        .declaration = declaration,
    };
}

/// Text of an `@import("...")` call taken from its tokens: the builtin name
/// through the string literal, plus the closing paren when it follows directly.
fn importCallText(tree: std.zig.Ast, builtin_token: std.zig.Ast.TokenIndex, literal_token: std.zig.Ast.TokenIndex) []const u8 {
    const start = tree.tokenStart(builtin_token);
    var end = tree.tokenStart(literal_token) + tree.tokenSlice(literal_token).len;
    const next = literal_token + 1;
    if (next < tree.tokens.len and tree.tokenTag(next) == .r_paren) end = tree.tokenStart(next) + 1;
    if (end < start) return tree.tokenSlice(builtin_token);
    return tree.source[start..end];
}

/// Builds owned test evidence and a focused test command from an AST test node.
fn astTestRun(allocator: std.mem.Allocator, file: []const u8, view: AstView, node: std.zig.Ast.Node.Index) !TestDecl {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const file_owned = try allocator.dupe(u8, file);
    errdefer allocator.free(file_owned);
    const name = try astTestName(allocator, view.tree.*, node);
    errdefer if (name) |owned| allocator.free(owned);
    const first_token = view.tree.nodeMainToken(node);
    const declaration = try allocator.dupe(u8, view.nodeText(node, first_token));
    errdefer allocator.free(declaration);
    const command = try shell_words.pathCommand(allocator, "zig test", file);
    return .{
        .file = file_owned,
        .line = view.lineOfToken(first_token),
        .name = name,
        .declaration = declaration,
        .command = command,
    };
}

/// Returns the owned test name when the AST test declaration has one.
fn astTestName(allocator: std.mem.Allocator, tree: std.zig.Ast, node: std.zig.Ast.Node.Index) !?[]const u8 {
    const name_token = tree.nodeData(node).opt_token_and_node[0].unwrap() orelse return null;
    if (tree.tokenTag(name_token) == .string_literal) return try astStringLiteralToken(allocator, tree, name_token);
    return try allocator.dupe(u8, tree.tokenSlice(name_token));
}

/// Parses an AST string literal into allocator-owned text.
fn astStringLiteral(allocator: std.mem.Allocator, tree: std.zig.Ast, node: std.zig.Ast.Node.Index) ![]const u8 {
    return astStringLiteralToken(allocator, tree, tree.nodeMainToken(node));
}

/// Parses a string-literal token, falling back to stripped raw text when parsing fails.
fn astStringLiteralToken(allocator: std.mem.Allocator, tree: std.zig.Ast, token: std.zig.Ast.TokenIndex) ![]const u8 {
    return stringLiteralText(allocator, tree.tokenSlice(token));
}

/// Decodes raw string-literal token text; anything that is not a well-formed
/// literal is returned as written, minus surrounding quotes.
fn stringLiteralText(allocator: std.mem.Allocator, raw: []const u8) ![]const u8 {
    if (raw.len < 2 or raw[0] != '"') return allocator.dupe(u8, raw);
    return std.zig.string_literal.parseAlloc(allocator, raw) catch allocator.dupe(u8, stripQuotes(raw));
}

/// Duplicates an identifier token when it is present at the given AST token index.
fn astOptionalIdentifier(allocator: std.mem.Allocator, tree: std.zig.Ast, token: std.zig.Ast.TokenIndex) !?[]const u8 {
    if (token < tree.tokens.len and tree.tokenTag(token) == .identifier) return try allocator.dupe(u8, tree.tokenSlice(token));
    return null;
}

/// Builds an owned heuristic declaration summary from one trimmed source line.
fn declarationFromLine(allocator: std.mem.Allocator, line_no: usize, trimmed: []const u8, kind: []const u8, depth: usize, comptime_decl: bool) !Declaration {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const kind_owned = try allocator.dupe(u8, kind);
    errdefer allocator.free(kind_owned);
    const name = if (declName(trimmed, kind)) |name_value| try allocator.dupe(u8, name_value) else null;
    errdefer if (name) |owned| allocator.free(owned);
    const signature = try allocator.dupe(u8, trimmed);
    return .{
        .line = line_no,
        .kind = kind_owned,
        .name = name,
        .public = std.mem.startsWith(u8, trimmed, "pub "),
        .is_comptime = comptime_decl,
        .depth = depth,
        .signature = signature,
    };
}

/// Returns a trimmed source slice for an AST node span.
fn compactNodeSource(source: []const u8) []const u8 {
    return std.mem.trim(u8, source, " \t\r\n");
}

/// Returns the inside of a quoted string slice when both quotes are present.
fn stripQuotes(raw: []const u8) []const u8 {
    if (raw.len >= 2 and raw[0] == '"' and raw[raw.len - 1] == '"') return raw[1 .. raw.len - 1];
    return raw;
}

/// Releases owned declaration summaries in a slice without freeing the slice itself.
fn deinitDeclarations(allocator: std.mem.Allocator, declarations: []Declaration) void {
    for (declarations) |item| item.deinit(allocator);
}

/// Releases owned import evidence in a slice without freeing the slice itself.
fn deinitImports(allocator: std.mem.Allocator, imports: []Import) void {
    for (imports) |item| item.deinit(allocator);
}

/// Releases owned test evidence in a slice without freeing the slice itself.
fn deinitTests(allocator: std.mem.Allocator, tests: []TestDecl) void {
    for (tests) |item| item.deinit(allocator);
}

/// Returns the declaration kind for a public or private source line.
pub fn declKind(line: []const u8) ?[]const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const rest = if (std.mem.startsWith(u8, line, "pub ")) line["pub ".len..] else line;
    if (std.mem.startsWith(u8, rest, "const ")) return "const";
    if (std.mem.startsWith(u8, rest, "var ")) return "var";
    if (std.mem.startsWith(u8, rest, "fn ")) return "fn";
    if (std.mem.startsWith(u8, rest, "extern ")) return "extern";
    if (std.mem.startsWith(u8, rest, "export ")) return "export";
    return null;
}

/// Extracts a likely declaration name from a source line and kind token.
pub fn declName(line: []const u8, kind: []const u8) ?[]const u8 {
    const rest = if (std.mem.startsWith(u8, line, "pub ")) line["pub ".len..] else line;
    const prefix_len = kind.len + 1;
    if (rest.len <= prefix_len) return null;
    var name = std.mem.trim(u8, rest[prefix_len..], " \t");
    // `extern "c" fn write(` and `export const x` name what follows the
    // library string and the declaration keywords.
    if (std.mem.eql(u8, kind, "extern") or std.mem.eql(u8, kind, "export")) name = skipDeclModifiers(name);
    // Stop at common declaration separators to keep the extracted token identifier-only.
    const end = std.mem.indexOfAny(u8, name, " (:=,{") orelse name.len;
    name = name[0..end];
    return if (name.len == 0) null else name;
}

/// `text` without its leading library string (`"c"`) and declaration
/// keywords (`fn`, `const`, `var`, `threadlocal`, `inline`, `noinline`).
fn skipDeclModifiers(text: []const u8) []const u8 {
    var rest = text;
    while (rest.len > 0) {
        const word_end = if (rest[0] == '"')
            (std.mem.indexOfScalarPos(u8, rest, 1, '"') orelse return rest) + 1
        else
            std.mem.indexOfAny(u8, rest, " \t") orelse return rest;
        const word = rest[0..word_end];
        const modifier = word[0] == '"' or for ([_][]const u8{ "fn", "const", "var", "threadlocal", "inline", "noinline" }) |keyword| {
            if (std.mem.eql(u8, word, keyword)) break true;
        } else false;
        if (!modifier) return rest;
        rest = std.mem.trimStart(u8, rest[word_end..], " \t");
    }
    return rest;
}

/// Directory names whose contents are generated, cached, vendored or
/// repository metadata rather than workspace source.
pub const skipped_workspace_directories = [_][]const u8{
    ".git",
    "node_modules",
    ".zig-cache",
    ".zigars-cache",
    "zig-out",
    "zig-pkg",
};

/// Shared generated/cache path filter for workspace source scans. A path is
/// skipped only when one of its components is exactly a skipped directory
/// name, so `zig-outline.zig` or `zig-output/` stay in scope.
pub fn skipWorkspacePath(path: []const u8) bool {
    var components = std.mem.tokenizeAny(u8, path, "/\\");
    while (components.next()) |component| {
        for (skipped_workspace_directories) |name| {
            if (std.mem.eql(u8, component, name)) return true;
        }
    }
    return false;
}

/// Returns whether a trimmed line has a declaration-like prefix for summaries.
fn isDeclarationSummaryLine(line: []const u8) bool {
    return std.mem.startsWith(u8, line, "pub const ") or
        std.mem.startsWith(u8, line, "pub var ") or
        std.mem.startsWith(u8, line, "pub fn ") or
        std.mem.startsWith(u8, line, "const ") or
        std.mem.startsWith(u8, line, "var ") or
        std.mem.startsWith(u8, line, "fn ");
}

test "parser-backed source summary covers comptime and negative helper paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source =
        \\comptime {
        \\    const Inside = struct {};
        \\    _ = @import("builtin");
        \\}
        \\test "inline" {}
    ;
    const summary = try parseSourceSummary(allocator, "comptime.zig", source);
    try std.testing.expect(hasDeclaration(summary.declarations, "Inside"));
    try std.testing.expect(hasImportValue(summary.imports, "builtin"));
    try std.testing.expect(hasTest(summary.tests, "inline"));
    try std.testing.expect(!hasDeclaration(summary.declarations, "Missing"));
    try std.testing.expect(!hasImportValue(summary.imports, "std"));
    try std.testing.expect(!hasTest(summary.tests, "missing"));

    var tree = try parseAst(allocator, source);
    defer {
        const parsed_source = tree.source;
        tree.deinit(allocator);
        allocator.free(parsed_source);
    }
    try std.testing.expectEqual(@as(?[]const u8, null), try astOptionalIdentifier(allocator, tree, 0));
}

test "heuristic analysis builders clean up allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, heuristicAnalysisAllocationCase, .{});
}

/// Exercises heuristic analysis builders under allocation-failure testing.
fn heuristicAnalysisAllocationCase(allocator: std.mem.Allocator) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var decls = try heuristicDeclarations(allocator,
        \\pub fn main() void {}
        \\pub const Api = struct {};
    );
    defer decls.deinit(allocator);

    const summary = try declarationSummaryText(allocator, "x.zig", "pub fn main() void {}\n");
    defer allocator.free(summary);
    const dead = try deadDeclCandidatesText(allocator, "x.zig", "const Hidden = struct {};\n");
    defer allocator.free(dead);
    const allocations = try allocationSummaryText(allocator, "x.zig", "var list: std.ArrayList(u8) = .empty;\n");
    defer allocator.free(allocations);
}

test "parseAst frees the duped source buffer on allocation failure" {
    // Guards the parseAst errdefer: Ast.deinit does not free tree.source, so the
    // duped source buffer must be freed if Ast.parse fails under base-GPA OOM.
    // Without `errdefer allocator.free(source)` this leaks on the failing index.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, parseAstAllocationCase, .{});
}

/// Exercises parseAst under allocation-failure testing, freeing source + tree on success.
fn parseAstAllocationCase(allocator: std.mem.Allocator) !void {
    // Normalize input here so downstream paths can rely on validated shape.
    var tree = try parseAst(allocator,
        \\const std = @import("std");
        \\pub fn main() void {}
        \\test "unit" {}
    );
    const parsed_source = tree.source;
    tree.deinit(allocator);
    allocator.free(parsed_source);
}

// KCOV_EXCL_START
/// Test helper: returns whether declaration evidence contains a named declaration.
fn hasDeclaration(items: []const Declaration, name: []const u8) bool {
    for (items) |item| {
        if (item.name) |actual| if (std.mem.eql(u8, actual, name)) return true;
    }
    return false;
}

/// Test helper: returns whether import evidence contains the expected import path.
fn hasImportValue(items: []const Import, import_name: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item.import, import_name)) return true;
    }
    return false;
}

/// Test helper: returns whether test evidence contains a named test declaration.
fn hasTest(items: []const TestDecl, name: []const u8) bool {
    for (items) |item| {
        if (item.name) |actual| if (std.mem.eql(u8, actual, name)) return true;
    }
    return false;
}
// KCOV_EXCL_STOP
