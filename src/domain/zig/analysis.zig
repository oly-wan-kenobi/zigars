//! Parser-backed Zig source summaries and heuristic fallback scanners.
//!
//! Public result structures own their retained slices; callers must release
//! them with the matching `deinit` method.
const std = @import("std");
const shell_words = @import("../shell_words.zig");

/// Parse completeness state for a source summary.
pub const ParseStatus = enum {
    ok,
    syntax_errors,
    heuristic_fallback,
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
    // Normalize input here so downstream paths can rely on validated shape.
    var tree = try parseAst(allocator, contents);
    const parsed_source = tree.source;
    defer tree.deinit(allocator);
    defer allocator.free(parsed_source);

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

    try appendAstDecls(allocator, &tree, tree.rootDecls(), &declarations, 0);
    try appendAstImports(allocator, file, &tree, &imports);
    try appendAstTests(allocator, file, &tree, &tests);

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
        .parse = parseMetadata(tree),
        .declarations = owned_declarations,
        .imports = owned_imports,
        .tests = owned_tests,
    };
}

/// Parses `contents` with the in-process `std.zig.Ast` and returns the number
/// of syntax errors; zero means this parser release accepts the source.
pub fn syntaxErrorCount(allocator: std.mem.Allocator, contents: []const u8) !usize {
    var tree = try parseAst(allocator, contents);
    const parsed_source = tree.source;
    defer allocator.free(parsed_source);
    defer tree.deinit(allocator);
    return tree.errors.len;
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

/// Parses Zig source with an owned NUL-terminated source buffer.
fn parseAst(allocator: std.mem.Allocator, contents: []const u8) !std.zig.Ast {
    const source = try allocator.dupeSentinel(u8, contents, 0);
    // Ast.deinit does not free tree.source, so the duped buffer must be freed if parse fails.
    errdefer allocator.free(source);
    return std.zig.Ast.parse(allocator, source, .{ .mode = .zig });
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
fn appendAstDecls(allocator: std.mem.Allocator, tree: *const std.zig.Ast, nodes: []const std.zig.Ast.Node.Index, declarations: *std.ArrayList(Declaration), depth: usize) anyerror!void {
    for (nodes) |node| try appendAstDecl(allocator, tree, node, declarations, depth);
}

/// Appends one AST declaration summary and descends into containers when needed.
fn appendAstDecl(allocator: std.mem.Allocator, tree: *const std.zig.Ast, node: std.zig.Ast.Node.Index, declarations: *std.ArrayList(Declaration), depth: usize) anyerror!void {
    // Append in deterministic order so completion and snapshot output remain stable.
    switch (tree.nodeTag(node)) {
        .global_var_decl, .simple_var_decl, .aligned_var_decl => {
            const decl = tree.fullVarDecl(node).?;
            try appendOwnedDeclaration(allocator, declarations, try astVarDecl(allocator, tree.*, node, decl, depth));
            if (decl.ast.init_node.unwrap()) |init_node| try appendAstContainerOrBlockDecls(allocator, tree, init_node, declarations, depth + 1);
        },
        .fn_decl, .fn_proto, .fn_proto_multi, .fn_proto_one, .fn_proto_simple => {
            var buffer: [1]std.zig.Ast.Node.Index = undefined;
            const proto = tree.fullFnProto(&buffer, node).?;
            try appendOwnedDeclaration(allocator, declarations, try astFnDecl(allocator, tree.*, node, proto, depth));
        },
        .test_decl => try appendOwnedDeclaration(allocator, declarations, try astTestDecl(allocator, tree.*, node, depth)),
        .@"comptime" => try appendAstContainerOrBlockDecls(allocator, tree, tree.nodeData(node).node, declarations, depth + 1),
        else => try appendAstContainerOrBlockDecls(allocator, tree, node, declarations, depth),
    }
}

/// Appends child declarations from AST containers or blocks at the next depth.
fn appendAstContainerOrBlockDecls(allocator: std.mem.Allocator, tree: *const std.zig.Ast, node: std.zig.Ast.Node.Index, declarations: *std.ArrayList(Declaration), depth: usize) anyerror!void {
    // Append in deterministic order so completion and snapshot output remain stable.
    var container_buffer: [2]std.zig.Ast.Node.Index = undefined;
    if (tree.fullContainerDecl(&container_buffer, node)) |container| {
        try appendAstDecls(allocator, tree, container.ast.members, declarations, depth);
        return;
    }
    var block_buffer: [2]std.zig.Ast.Node.Index = undefined;
    if (tree.blockStatements(&block_buffer, node)) |statements| {
        try appendAstDecls(allocator, tree, statements, declarations, depth);
    }
}

/// Builds an owned declaration summary from an AST variable declaration.
fn astVarDecl(allocator: std.mem.Allocator, tree: std.zig.Ast, node: std.zig.Ast.Node.Index, decl: std.zig.Ast.full.VarDecl, depth: usize) !Declaration {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const kind = try allocator.dupe(u8, tree.tokenSlice(decl.ast.mut_token));
    errdefer allocator.free(kind);
    const name = try astOptionalIdentifier(allocator, tree, decl.ast.mut_token + 1);
    errdefer if (name) |owned| allocator.free(owned);
    const signature = try allocator.dupe(u8, compactNodeSource(tree.getNodeSource(node)));
    return .{
        .line = lineForNode(tree, node),
        .kind = kind,
        .name = name,
        .public = decl.visib_token != null,
        .is_comptime = decl.comptime_token != null,
        .depth = depth,
        .signature = signature,
    };
}

/// Builds an owned declaration summary from an AST function declaration.
fn astFnDecl(allocator: std.mem.Allocator, tree: std.zig.Ast, node: std.zig.Ast.Node.Index, proto: std.zig.Ast.full.FnProto, depth: usize) !Declaration {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const kind = try allocator.dupe(u8, "fn");
    errdefer allocator.free(kind);
    const name = if (proto.name_token) |token| try allocator.dupe(u8, tree.tokenSlice(token)) else null;
    errdefer if (name) |owned| allocator.free(owned);
    const signature = try allocator.dupe(u8, compactNodeSource(tree.getNodeSource(node)));
    return .{
        .line = lineForNode(tree, node),
        .kind = kind,
        .name = name,
        .public = proto.visib_token != null,
        .is_comptime = false,
        .depth = depth,
        .signature = signature,
    };
}

/// Builds an owned declaration summary from an AST test declaration.
fn astTestDecl(allocator: std.mem.Allocator, tree: std.zig.Ast, node: std.zig.Ast.Node.Index, depth: usize) !Declaration {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const kind = try allocator.dupe(u8, "test");
    errdefer allocator.free(kind);
    const name = try astTestName(allocator, tree, node);
    errdefer if (name) |owned| allocator.free(owned);
    const signature = try allocator.dupe(u8, compactNodeSource(tree.getNodeSource(node)));
    return .{
        .line = lineForNode(tree, node),
        .kind = kind,
        .name = name,
        .public = false,
        .is_comptime = false,
        .depth = depth,
        .signature = signature,
    };
}

/// Appends import evidence from AST builtin import calls; allocation failures are returned.
fn appendAstImports(allocator: std.mem.Allocator, file: []const u8, tree: *const std.zig.Ast, imports: *std.ArrayList(Import)) !void {
    // Append in deterministic order so completion and snapshot output remain stable.
    var buffer: [2]std.zig.Ast.Node.Index = undefined;
    for (0..tree.nodes.len) |node_i| {
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@as(u32, @intCast(node_i)));
        const tag = tree.nodeTag(node);
        if (tag != .builtin_call and tag != .builtin_call_comma and tag != .builtin_call_two and tag != .builtin_call_two_comma) continue;
        if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@import")) continue;
        const params = tree.builtinCallParams(&buffer, node) orelse continue;
        if (params.len == 0 or tree.nodeTag(params[0]) != .string_literal) continue;
        try appendOwnedImport(allocator, imports, try astImportDecl(allocator, file, tree.*, node, params[0]));
    }
}

/// Appends test declaration evidence from AST test nodes; allocation failures are returned.
fn appendAstTests(allocator: std.mem.Allocator, file: []const u8, tree: *const std.zig.Ast, tests: *std.ArrayList(TestDecl)) !void {
    for (0..tree.nodes.len) |node_i| {
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@as(u32, @intCast(node_i)));
        if (tree.nodeTag(node) != .test_decl) continue;
        try appendOwnedTestDecl(allocator, tests, try astTestRun(allocator, file, tree.*, node));
    }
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
fn astImportDecl(allocator: std.mem.Allocator, file: []const u8, tree: std.zig.Ast, node: std.zig.Ast.Node.Index, import_node: std.zig.Ast.Node.Index) !Import {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const file_owned = try allocator.dupe(u8, file);
    errdefer allocator.free(file_owned);
    const import_owned = try astStringLiteral(allocator, tree, import_node);
    errdefer allocator.free(import_owned);
    const alias = try astImportAlias(allocator, tree, node);
    errdefer if (alias) |owned| allocator.free(owned);
    const declaration = try allocator.dupe(u8, tree.getNodeSource(node));
    return .{
        .file = file_owned,
        .line = lineForNode(tree, node),
        .import = import_owned,
        .alias = alias,
        .declaration = declaration,
    };
}

/// Builds owned test evidence and a focused test command from an AST test node.
fn astTestRun(allocator: std.mem.Allocator, file: []const u8, tree: std.zig.Ast, node: std.zig.Ast.Node.Index) !TestDecl {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const file_owned = try allocator.dupe(u8, file);
    errdefer allocator.free(file_owned);
    const name = try astTestName(allocator, tree, node);
    errdefer if (name) |owned| allocator.free(owned);
    const declaration = try allocator.dupe(u8, compactNodeSource(tree.getNodeSource(node)));
    errdefer allocator.free(declaration);
    const command = try shell_words.pathCommand(allocator, "zig test", file);
    return .{
        .file = file_owned,
        .line = lineForNode(tree, node),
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

/// Finds the local alias for an import node and returns owned text when present.
fn astImportAlias(allocator: std.mem.Allocator, tree: std.zig.Ast, import_node: std.zig.Ast.Node.Index) !?[]const u8 {
    // Walk all nodes to find the var-decl whose init_node equals import_node.
    // There is no parent-pointer in std.zig.Ast, so a linear scan is required;
    // this is acceptable because the AST is small for the files being summarized.
    for (0..tree.nodes.len) |node_i| {
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@as(u32, @intCast(node_i)));
        switch (tree.nodeTag(node)) {
            .global_var_decl, .simple_var_decl, .aligned_var_decl => {
                const decl = tree.fullVarDecl(node).?;
                const init_node = decl.ast.init_node.unwrap() orelse continue;
                if (init_node == import_node) return astOptionalIdentifier(allocator, tree, decl.ast.mut_token + 1);
            },
            else => {},
        }
    }
    return null;
}

/// Parses a string-literal token, falling back to stripped raw text when parsing fails.
fn astStringLiteralToken(allocator: std.mem.Allocator, tree: std.zig.Ast, token: std.zig.Ast.TokenIndex) ![]const u8 {
    const raw = tree.tokenSlice(token);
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

/// Returns the one-based source line for an AST node.
fn lineForNode(tree: std.zig.Ast, node: std.zig.Ast.Node.Index) usize {
    return tree.tokenLocation(0, tree.firstToken(node)).line + 1;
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
    // Stop at common declaration separators to keep the extracted token identifier-only.
    const end = std.mem.indexOfAny(u8, name, " (:=,{") orelse name.len;
    name = name[0..end];
    return if (name.len == 0) null else name;
}

/// Shared generated/cache path filter for workspace source scans.
pub fn skipWorkspacePath(path: []const u8) bool {
    // Normalize and constrain path handling here before any downstream filesystem action.
    return std.mem.startsWith(u8, path, ".zig-cache") or
        std.mem.startsWith(u8, path, ".zigars-cache") or
        std.mem.startsWith(u8, path, "zig-out") or
        std.mem.startsWith(u8, path, "zig-pkg") or
        std.mem.indexOf(u8, path, "/.zig-cache/") != null or
        std.mem.indexOf(u8, path, "/.zigars-cache/") != null or
        std.mem.indexOf(u8, path, "/zig-out/") != null or
        std.mem.indexOf(u8, path, "/zig-pkg/") != null;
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
