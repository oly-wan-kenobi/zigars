//! Stdlib source scans for the docs indexing domain: the borrowed text-file
//! and index-metadata inputs, `std_search` source hits and `std_item`
//! declaration lookups with their owned results, and the ordering both use.
const std = @import("std");

// Shared text helpers extracted to docs_index/text.zig.
const docs_text = @import("text.zig");
const docCommentText = docs_text.docCommentText;
const lastNameSegment = docs_text.lastNameSegment;
const qualifiedStdPathHint = docs_text.qualifiedStdPathHint;
const pathMatchesHint = docs_text.pathMatchesHint;
const ParsedDecl = docs_text.ParsedDecl;
const declarationKind = docs_text.declarationKind;
const parseDeclaration = docs_text.parseDeclaration;
const qualifiedNameForDecl = docs_text.qualifiedNameForDecl;
const docCommentsBefore = docs_text.docCommentsBefore;
const countDocCommentLines = docs_text.countDocCommentLines;
const lineNumber = docs_text.lineNumber;
const lineAt = docs_text.lineAt;
const asciiLowerAlloc = docs_text.asciiLowerAlloc;

/// Borrowed text file input used by stdlib source indexing.
pub const TextFile = struct {
    path: []const u8,
    source_path: ?[]const u8 = null,
    bytes: []const u8,
};

/// Counts collected during stdlib source file walking.
pub const StdIndexMetadata = struct {
    files_scanned: usize = 0,
    skipped_files: usize = 0,
    walk_errors: usize = 0,
};

/// Owned stdlib source-search match with adjacent declaration docs.
pub const StdSourceMatch = struct {
    rank: usize,
    root: []const u8 = "std",
    path: []const u8,
    source_path: []const u8,
    line: usize,
    snippet: []const u8,
    match_kind: []const u8,
    decl_name: ?[]const u8 = null,
    qualified_name: ?[]const u8 = null,
    import_hint: ?[]const u8 = null,
    doc_comments: []const u8,
    doc_comment_count: usize,

    /// Frees all owned match strings.
    fn deinit(self: StdSourceMatch, allocator: std.mem.Allocator) void {
        // Only release owned state here to avoid invalidating borrowed data.
        allocator.free(self.path);
        allocator.free(self.source_path);
        allocator.free(self.snippet);
        if (self.decl_name) |value| allocator.free(value);
        if (self.qualified_name) |value| allocator.free(value);
        if (self.import_hint) |value| allocator.free(value);
        allocator.free(self.doc_comments);
    }
};

/// Owned stdlib search result over source text.
pub const StdSearchResult = struct {
    std_dir: []const u8,
    query: []const u8,
    limit: usize,
    total_match_count: usize,
    metadata: StdIndexMetadata,
    matches: []StdSourceMatch,

    /// Frees query metadata and all owned matches.
    pub fn deinit(self: StdSearchResult, allocator: std.mem.Allocator) void {
        allocator.free(self.std_dir);
        allocator.free(self.query);
        for (self.matches) |match| match.deinit(allocator);
        allocator.free(self.matches);
    }
};

/// Searches stdlib source files by case-insensitive text match.
/// Results are sorted by relative path then line; the first `limit` sorted matches are
/// returned ranked 1..n. The total_match_count reflects all matches before truncation.
pub fn stdSearch(allocator: std.mem.Allocator, std_dir: []const u8, query: []const u8, files: []const TextFile, metadata: StdIndexMetadata, limit: usize) !StdSearchResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const normalized_limit = @max(limit, 1);
    const lower_query = try asciiLowerAlloc(allocator, query);
    defer allocator.free(lower_query);
    var collected: std.ArrayList(StdSourceMatch) = .empty;
    errdefer {
        for (collected.items) |item| item.deinit(allocator);
        collected.deinit(allocator);
    }

    for (files) |file| {
        const lower_contents = try asciiLowerAlloc(allocator, file.bytes);
        defer allocator.free(lower_contents);
        const hit = std.mem.indexOf(u8, lower_contents, lower_query) orelse continue;
        const hit_line = lineAt(file.bytes, hit);
        const parsed_decl = parseDeclaration(hit_line);
        try appendStdSourceMatch(allocator, &collected, file, hit, hit_line, parsed_decl);
    }
    std.mem.sort(StdSourceMatch, collected.items, {}, stdSourceMatchLessThan);
    const total_match_count = collected.items.len;
    const result_count = @min(collected.items.len, normalized_limit);
    for (collected.items[0..result_count], 0..) |*match, index| match.rank = index + 1;

    const matches = try allocator.alloc(StdSourceMatch, result_count);
    errdefer allocator.free(matches);
    @memcpy(matches, collected.items[0..result_count]);
    const owned_std_dir = try allocator.dupe(u8, std_dir);
    errdefer allocator.free(owned_std_dir);
    const owned_query = try allocator.dupe(u8, query);
    errdefer allocator.free(owned_query);
    if (result_count < collected.items.len) {
        for (collected.items[result_count..]) |item| item.deinit(allocator);
    }
    collected.deinit(allocator);
    return .{
        .std_dir = owned_std_dir,
        .query = owned_query,
        .limit = normalized_limit,
        .total_match_count = total_match_count,
        .metadata = metadata,
        .matches = matches,
    };
}

/// Owned stdlib item lookup match for an exact declaration name.
pub const StdItemMatch = struct {
    rank: usize,
    name: []const u8,
    decl_name: []const u8,
    match_kind: []const u8,
    path: []const u8,
    source_path: []const u8,
    line: usize,
    snippet: []const u8,
    doc_comments: []const u8,
    doc_comment_count: usize,
    preferred_path: bool,
    qualified_name: []const u8,

    /// Frees all owned match strings.
    fn deinit(self: StdItemMatch, allocator: std.mem.Allocator) void {
        // Only release owned state here to avoid invalidating borrowed data.
        allocator.free(self.name);
        allocator.free(self.decl_name);
        allocator.free(self.path);
        allocator.free(self.source_path);
        allocator.free(self.snippet);
        allocator.free(self.doc_comments);
        allocator.free(self.qualified_name);
    }
};

/// Owned stdlib declaration lookup result.
pub const StdItemResult = struct {
    std_dir: []const u8,
    name: []const u8,
    decl_name: []const u8,
    qualified_path_hint: ?[]const u8,
    limit: usize,
    total_match_count: usize,
    metadata: StdIndexMetadata,
    matches: []StdItemMatch,

    /// Frees query metadata and all owned matches.
    pub fn deinit(self: StdItemResult, allocator: std.mem.Allocator) void {
        allocator.free(self.std_dir);
        allocator.free(self.name);
        allocator.free(self.decl_name);
        if (self.qualified_path_hint) |value| allocator.free(value);
        for (self.matches) |match| match.deinit(allocator);
        allocator.free(self.matches);
    }
};

/// Finds stdlib declarations by exact final name segment.
/// `name` may be a qualified path like "std.mem.Allocator"; the final segment after
/// the last dot is compared against declaration names. Matches from the implied path
/// (e.g. mem.zig for std.mem.Allocator) are ranked before matches from other files.
pub fn stdItem(allocator: std.mem.Allocator, std_dir: []const u8, name: []const u8, files: []const TextFile, metadata: StdIndexMetadata, limit: usize) !StdItemResult {
    const normalized_limit = @max(limit, 1);
    const item_name = lastNameSegment(name);
    const path_hint = try qualifiedStdPathHint(allocator, name);
    errdefer if (path_hint) |value| allocator.free(value);
    const has_item_name = item_name.len > 0;

    // Preserve immediately preceding doc comments while scanning declarations;
    // non-comment lines clear the pending documentation context.
    var collected: std.ArrayList(StdItemMatch) = .empty;
    errdefer {
        for (collected.items) |item| item.deinit(allocator);
        collected.deinit(allocator);
    }

    if (has_item_name) {
        for (files) |file| {
            var line_no: usize = 1;
            var pending_doc_comments: std.ArrayList(u8) = .empty;
            defer pending_doc_comments.deinit(allocator);
            var pending_doc_comment_count: usize = 0;
            var lines = std.mem.splitScalar(u8, file.bytes, '\n');
            while (lines.next()) |line| : (line_no += 1) {
                const trimmed = std.mem.trim(u8, line, " \t\r\n");
                if (docCommentText(trimmed)) |comment| {
                    if (pending_doc_comments.items.len > 0) try pending_doc_comments.append(allocator, '\n');
                    try pending_doc_comments.appendSlice(allocator, comment);
                    pending_doc_comment_count += 1;
                    continue;
                }
                const kind = declarationKind(line, item_name) orelse {
                    if (trimmed.len != 0) {
                        pending_doc_comments.clearRetainingCapacity();
                        pending_doc_comment_count = 0;
                    }
                    continue;
                };
                try appendStdItemMatch(allocator, &collected, name, item_name, kind, file, line_no, line, pending_doc_comments.items, pending_doc_comment_count, path_hint);
                pending_doc_comments.clearRetainingCapacity();
                pending_doc_comment_count = 0;
            }
        }
    }
    std.mem.sort(StdItemMatch, collected.items, {}, stdItemMatchLessThan);
    const result_count = @min(collected.items.len, normalized_limit);
    for (collected.items[0..result_count], 0..) |*match, index| match.rank = index + 1;

    const matches = try allocator.alloc(StdItemMatch, result_count);
    errdefer allocator.free(matches);
    @memcpy(matches, collected.items[0..result_count]);
    const total_match_count = collected.items.len;
    const owned_std_dir = try allocator.dupe(u8, std_dir);
    errdefer allocator.free(owned_std_dir);
    const owned_name = try allocator.dupe(u8, name);
    errdefer allocator.free(owned_name);
    const owned_decl_name = try allocator.dupe(u8, item_name);
    errdefer allocator.free(owned_decl_name);
    if (result_count < collected.items.len) {
        for (collected.items[result_count..]) |item| item.deinit(allocator);
    }
    collected.deinit(allocator);
    return .{
        .std_dir = owned_std_dir,
        .name = owned_name,
        .decl_name = owned_decl_name,
        .qualified_path_hint = path_hint,
        .limit = normalized_limit,
        .total_match_count = total_match_count,
        .metadata = metadata,
        .matches = matches,
    };
}

/// Appends an owned stdlib source-scan match; frees partially owned fields on failure.
pub fn appendStdSourceMatch(
    allocator: std.mem.Allocator,
    collected: *std.ArrayList(StdSourceMatch),
    file: TextFile,
    hit: usize,
    hit_line: []const u8,
    parsed_decl: ?ParsedDecl,
) !void {
    // Append in deterministic order so completion and snapshot output remain stable.
    var path: ?[]const u8 = null;
    var source_path: ?[]const u8 = null;
    var snippet: ?[]const u8 = null;
    var decl_name: ?[]const u8 = null;
    var qualified_name: ?[]const u8 = null;
    var import_hint: ?[]const u8 = null;
    var doc_comments: ?[]const u8 = null;
    var committed = false;
    errdefer if (!committed) {
        if (path) |value| allocator.free(value);
        if (source_path) |value| allocator.free(value);
        if (snippet) |value| allocator.free(value);
        if (decl_name) |value| allocator.free(value);
        if (qualified_name) |value| allocator.free(value);
        if (import_hint) |value| allocator.free(value);
        if (doc_comments) |value| allocator.free(value);
    };

    path = try allocator.dupe(u8, file.path);
    source_path = try allocator.dupe(u8, file.source_path orelse file.path);
    snippet = try allocator.dupe(u8, hit_line);
    if (parsed_decl) |decl| {
        decl_name = try allocator.dupe(u8, decl.name);
        qualified_name = try qualifiedNameForDecl(allocator, file.path, decl.name);
        import_hint = try allocator.dupe(u8, qualified_name.?);
        doc_comments = try docCommentsBefore(allocator, file.bytes, hit);
    } else {
        doc_comments = try allocator.dupe(u8, "");
    }

    try collected.append(allocator, .{
        .rank = 0,
        .path = path.?,
        .source_path = source_path.?,
        .line = lineNumber(file.bytes, hit),
        .snippet = snippet.?,
        .match_kind = if (parsed_decl) |decl| decl.kind else "source_line",
        .decl_name = decl_name,
        .qualified_name = qualified_name,
        .import_hint = import_hint,
        .doc_comments = doc_comments.?,
        .doc_comment_count = countDocCommentLines(doc_comments.?),
    });
    committed = true;
}

/// Appends an owned stdlib item match; frees partially owned fields on failure.
pub fn appendStdItemMatch(
    allocator: std.mem.Allocator,
    collected: *std.ArrayList(StdItemMatch),
    name: []const u8,
    item_name: []const u8,
    kind: []const u8,
    file: TextFile,
    line_no: usize,
    line: []const u8,
    doc_comment_text: []const u8,
    doc_comment_count: usize,
    path_hint: ?[]const u8,
) !void {
    // Append in deterministic order so completion and snapshot output remain stable.
    var owned_name: ?[]const u8 = null;
    var decl_name: ?[]const u8 = null;
    var path: ?[]const u8 = null;
    var source_path: ?[]const u8 = null;
    var snippet: ?[]const u8 = null;
    var doc_comments: ?[]const u8 = null;
    var qualified_name: ?[]const u8 = null;
    var committed = false;
    errdefer if (!committed) {
        if (owned_name) |value| allocator.free(value);
        if (decl_name) |value| allocator.free(value);
        if (path) |value| allocator.free(value);
        if (source_path) |value| allocator.free(value);
        if (snippet) |value| allocator.free(value);
        if (doc_comments) |value| allocator.free(value);
        if (qualified_name) |value| allocator.free(value);
    };

    owned_name = try allocator.dupe(u8, name);
    decl_name = try allocator.dupe(u8, item_name);
    path = try allocator.dupe(u8, file.path);
    source_path = try allocator.dupe(u8, file.source_path orelse file.path);
    snippet = try allocator.dupe(u8, std.mem.trim(u8, line, " \t\r\n"));
    doc_comments = try allocator.dupe(u8, doc_comment_text);
    qualified_name = try qualifiedNameForDecl(allocator, file.path, item_name);

    try collected.append(allocator, .{
        .rank = 0,
        .name = owned_name.?,
        .decl_name = decl_name.?,
        .match_kind = kind,
        .path = path.?,
        .source_path = source_path.?,
        .line = line_no,
        .snippet = snippet.?,
        .doc_comments = doc_comments.?,
        .doc_comment_count = doc_comment_count,
        .preferred_path = if (path_hint) |hint| pathMatchesHint(file.path, hint) else false,
        .qualified_name = qualified_name.?,
    });
    committed = true;
}

/// Orders std source matches by relative path and line.
pub fn stdSourceMatchLessThan(_: void, lhs: StdSourceMatch, rhs: StdSourceMatch) bool {
    const path_order = std.mem.order(u8, lhs.path, rhs.path);
    if (path_order != .eq) return path_order == .lt;
    return lhs.line < rhs.line;
}

/// Orders std item matches by path preference, relative path, and line.
pub fn stdItemMatchLessThan(_: void, lhs: StdItemMatch, rhs: StdItemMatch) bool {
    if (lhs.preferred_path != rhs.preferred_path) return lhs.preferred_path;
    const path_order = std.mem.order(u8, lhs.path, rhs.path);
    if (path_order != .eq) return path_order == .lt;
    return lhs.line < rhs.line;
}
