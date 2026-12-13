//! Semantic index use-case: deterministic symbol, import, and test extraction from
//! workspace sources via the static-analysis ports. Results are parser-backed where the
//! source parses and heuristic otherwise, each entry carries source/confidence/evidence,
//! and an optional zlint --print-ast pass can upgrade reference matches to confirmed. The
//! index is content-keyed (see `semanticSignature`) so a cache hit only reuses a build
//! when the scanned file set and bytes are unchanged. Files are indexed in sorted path
//! order up to a file cap, and every result says whether the cap left files out.
const std = @import("std");

const app_context = @import("../../context.zig");
const ports = @import("../../ports.zig");
const workspace_scans = @import("workspace_scans.zig");
const zig_analysis = @import("../../../domain/zig/analysis.zig");

/// Index schema/version tag. Also seeds the content signature, so bumping it
/// invalidates every cached index.
pub const semantic_format_version = 1;
/// Default file cap of an index build when the caller omits an explicit value.
pub const default_limit: usize = 2000;
/// Default source read limit used when the caller omits an explicit value.
pub const default_source_read_limit: usize = 512 * 1024;

/// File cap of the index behind a lookup whose own `limit` bounds the records
/// returned. It is never below `default_limit`, so asking for few records does
/// not shrink the index the lookup searches; a larger record limit raises it.
pub fn lookupIndexLimit(record_limit: ?usize) usize {
    return @max(record_limit orelse 0, default_limit);
}

/// Error set returned by semantic workflow failures.
pub const SemanticError = ports.PortError || error{
    MissingCachePort,
    MissingCommandRunner,
    InvalidCache,
};

/// Carries index request data across use case and port boundaries.
pub const IndexRequest = struct {
    limit: usize = default_limit,
    refresh: bool = false,
    tool_name: []const u8 = "zig_semantic_index_build",
};

/// Carries query request data across use case and port boundaries.
pub const QueryRequest = struct {
    query: []const u8,
    kind: ?[]const u8 = null,
    index_limit: usize = default_limit,
    match_limit: usize = 50,
    refresh: bool = false,
};

/// Carries decl request data across use case and port boundaries.
pub const DeclRequest = struct {
    symbol: []const u8,
    index_limit: usize = default_limit,
    match_limit: usize = 20,
    refresh: bool = false,
};

/// Carries source refs request data across use case and port boundaries.
pub const SourceRefsRequest = struct {
    symbol: []const u8,
    calls_only: bool = false,
    limit: usize = 100,
    timeout_ms: ?u64 = null,
};

/// Carries fusion request data across use case and port boundaries.
pub const FusionRequest = struct {
    query: []const u8,
    index_limit: usize = default_limit,
    match_limit: usize = 20,
    zlint_findings: ?[]const u8 = null,
    zwanzig_findings: ?[]const u8 = null,
};

/// Carries export request data across use case and port boundaries.
pub const ExportRequest = struct {
    tool_name: []const u8,
    format: []const u8,
    output: []const u8,
    limit: usize = default_limit,
    apply: bool = false,
    refresh: bool = false,
};

/// Carries index result data across use case and port boundaries.
pub const IndexResult = struct {
    value: std.json.Value,
    cache: ports.StaticCacheStatus,
};

/// Carries parse stats data across use case and port boundaries.
const ParseStats = struct {
    partial_result: bool,
    parse_error_count: i64,
};

/// Reports the semantic-index cache status without building. Requires a bound
/// cache port; returns MissingCachePort if none is configured.
pub fn status(context: app_context.StaticAnalysisContext) SemanticError!ports.StaticCacheStatus {
    const cache = context.semantic_index_cache orelse return error.MissingCachePort;
    return cache.status();
}

/// Builds (or reuses) the workspace semantic index. Returns a cached index only
/// when `refresh` is false and the stored content signature still matches the
/// current sources; otherwise it rebuilds and re-stores. The cached bytes hold
/// no caller-specific field: `kind` is stamped with `request.tool_name` on
/// every return, hit or miss. The returned value borrows the cache-owned JSON
/// on a hit and owns freshly built JSON otherwise.
pub fn buildIndex(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: IndexRequest) SemanticError!IndexResult {
    const cache = context.semantic_index_cache orelse return error.MissingCachePort;
    const normalized_limit = @max(request.limit, 1);
    const signature = try semanticSignature(allocator, context, normalized_limit);
    const current = try cache.status();
    // Reuse the stored index only when the content signature is identical: any
    // added/removed/edited scanned file changes the signature and forces a rebuild.
    if (!request.refresh and current.cached and current.signature == signature) {
        const loaded = try cache.load(allocator);
        if (loaded.bytes) |bytes| {
            const parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch return error.InvalidCache;
            const hit = try cache.recordHit();
            return .{ .value = try withKind(allocator, parsed.value, request.tool_name), .cache = hit };
        }
    }

    const value = try buildIndexValue(allocator, context, normalized_limit);
    const bytes = try serializeAlloc(allocator, value);
    defer allocator.free(bytes);
    const stored = try cache.store(allocator, .{
        .signature = signature,
        .bytes = bytes,
        .provenance = "static_analysis.semantic_index",
    });
    return .{ .value = try withKind(allocator, value, request.tool_name), .cache = stored };
}

/// Substring-matches the built index (declarations, imports, tests) against
/// `request.query`, optionally filtered by `kind`, capped at `match_limit`.
/// Returns an allocator-owned result object.
pub fn query(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: QueryRequest) SemanticError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const index = try buildIndex(allocator, context, .{ .limit = request.index_limit, .refresh = request.refresh, .tool_name = "zig_semantic_query" });
    const matches = try semanticMatchesValue(allocator, index.value, request.query, request.kind, @max(request.match_limit, 1));
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_semantic_query" });
    try obj.put(allocator, "query", try ownedString(allocator, request.query));
    try obj.put(allocator, "matches", matches);
    try putIndexCoverage(allocator, &obj, index.value);
    return .{ .object = obj };
}

/// Policy text returned with every declaration lookup.
pub const decl_match_policy = "Declarations are matched by name only: exact names first, then names that differ only in letter case, then names that contain the symbol. File paths and declaration bodies are not searched.";

/// Looks up declarations named `request.symbol` in the built index. Only the
/// declaration name is compared, never the file path or the body. Exact names
/// come first (`match_kind: "declaration"`, `name_match: "exact"`); names that
/// differ only in case or merely contain the symbol follow, labelled
/// `match_kind: "fuzzy_declaration"`. Returns an allocator-owned result object.
pub fn decl(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: DeclRequest) SemanticError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const index = try buildIndex(allocator, context, .{ .limit = request.index_limit, .refresh = request.refresh, .tool_name = "zig_semantic_decl" });
    const found = try declarationMatches(allocator, index.value, request.symbol, @max(request.match_limit, 1));
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_semantic_decl" });
    try obj.put(allocator, "symbol", try ownedString(allocator, request.symbol));
    try obj.put(allocator, "declarations", .{ .array = found.matches });
    try obj.put(allocator, "exact_match_count", .{ .integer = @intCast(found.exact) });
    try obj.put(allocator, "fuzzy_match_count", .{ .integer = @intCast(found.matches.items.len - found.exact) });
    try obj.put(allocator, "match_policy", .{ .string = decl_match_policy });
    try putIndexCoverage(allocator, &obj, index.value);
    return .{ .object = obj };
}

/// Says how a match in a references result came to be labelled.
pub const refs_confirmation_basis = "A match is zlint-confirmed only when ZLint's reference count for the symbol equals the number of non-declaration identifier tokens with that name in the file, so each of them is one of ZLint's references; every other match is a textual line match.";

/// Finds references (or, when `calls_only`, call sites) of `request.symbol` by
/// scanning workspace sources line by line. Matches are heuristic/medium
/// confidence textual line matches. A match is upgraded to zlint/high and
/// `semantic_confirmed` only when zlint --print-ast accounts for it
/// individually (see `refs_confirmation_basis`); ZLint mentioning the symbol
/// somewhere in the file confirms nothing by itself. A cancelled request
/// returns error.Cancelled instead of being counted as a backend failure.
/// Returns an allocator-owned result object.
pub fn sourceRefs(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: SourceRefsRequest) SemanticError!std.json.Value {
    var matches = std.json.Array.init(allocator);
    var scan = try context.workspace_scanner.scanZigFiles(allocator, .{
        .max_files = null,
        .provenance = "static_analysis.semantic_refs",
    });
    defer scan.deinit(allocator);

    var zlint_ast_files: usize = 0;
    var zlint_ast_failures: usize = 0;
    var zlint_confirmed_count: usize = 0;
    var zlint_disabled = false;

    for (scan.files) |file| {
        if (matches.items.len >= request.limit) break;
        const read = context.workspace_store.read(allocator, .{
            .path = file.path,
            .max_bytes = default_source_read_limit,
            .provenance = "static_analysis.semantic_refs",
        }) catch |err| switch (err) {
            error.Cancelled, error.OutOfMemory => |fatal| return fatal,
            else => continue,
        };
        defer read.deinit(allocator);

        var confirmed_lines: std.ArrayList(usize) = .empty;
        defer confirmed_lines.deinit(allocator);
        // Only pay for the zlint AST probe when the file's text actually mentions
        // the symbol. The first probe failure latches zlint_disabled so the rest of
        // the scan stops shelling out and degrades to heuristic-only matches.
        if (!zlint_disabled and std.mem.indexOf(u8, read.bytes, request.symbol) != null) {
            if (zlintAstCountsForFile(allocator, context, request, file.path)) |counts| {
                zlint_ast_files += 1;
                if (counts.references > 0 and (!request.calls_only or counts.call_references > 0)) {
                    try collectConfirmedLines(allocator, read.bytes, request.symbol, counts.references, request.calls_only, &confirmed_lines);
                }
            } else |err| switch (err) {
                // Ending the request is not a backend failure to degrade from.
                error.Cancelled, error.OutOfMemory => |fatal| return fatal,
                else => {
                    zlint_ast_failures += 1;
                    zlint_disabled = true;
                },
            }
        }

        var lines = std.mem.splitScalar(u8, read.bytes, '\n');
        var line_no: usize = 1;
        var next_confirmed: usize = 0;
        while (lines.next()) |line| : (line_no += 1) {
            if (matches.items.len >= request.limit) break;
            while (next_confirmed < confirmed_lines.items.len and confirmed_lines.items[next_confirmed] < line_no) next_confirmed += 1;
            if (std.mem.indexOf(u8, line, request.symbol) == null) continue;
            if (request.calls_only and std.mem.indexOf(u8, line, "(") == null) continue;
            if (request.calls_only and zig_analysis.declKind(std.mem.trim(u8, line, " \t")) != null) continue;
            const confirmed = next_confirmed < confirmed_lines.items.len and confirmed_lines.items[next_confirmed] == line_no;
            if (confirmed) zlint_confirmed_count += 1;
            var item = std.json.ObjectMap.empty;
            try item.put(allocator, "file", try ownedString(allocator, file.path));
            try item.put(allocator, "line", .{ .integer = @intCast(line_no) });
            try item.put(allocator, "text", try ownedString(allocator, std.mem.trim(u8, line, " \t")));
            try item.put(allocator, "location", try locationValue(allocator, file.path, line_no, 1));
            try item.put(allocator, "source", .{ .string = if (confirmed) "zlint" else "heuristic" });
            try item.put(allocator, "confidence", .{ .string = if (confirmed) "high" else "medium" });
            try item.put(allocator, "semantic_confirmed", .{ .bool = confirmed });
            if (confirmed) try item.put(allocator, "semantic_backend", .{ .string = "zlint --print-ast" });
            try matches.append(.{ .object = item });
        }
    }

    const tool_name = if (request.calls_only) "zig_semantic_callers" else "zig_semantic_refs";
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = tool_name });
    try obj.put(allocator, "symbol", try ownedString(allocator, request.symbol));
    try obj.put(allocator, if (request.calls_only) "callers" else "references", .{ .array = matches });
    try obj.put(allocator, "count", .{ .integer = @intCast(matches.items.len) });
    try obj.put(allocator, "zlint_ast_files", .{ .integer = @intCast(zlint_ast_files) });
    try obj.put(allocator, "zlint_ast_failures", .{ .integer = @intCast(zlint_ast_failures) });
    try obj.put(allocator, "zlint_confirmed_count", .{ .integer = @intCast(zlint_confirmed_count) });
    try obj.put(allocator, "confirmation_basis", .{ .string = refs_confirmation_basis });
    try obj.put(allocator, "evidence_sources", try stringArrayValue(allocator, if (zlint_ast_files > 0) &.{ "zlint", "heuristic" } else &.{"heuristic"}));
    return .{ .object = obj };
}

/// Appends the lines that hold a zlint-confirmed reference to `symbol`, in
/// ascending order, or nothing when the file is ambiguous.
///
/// ZLint reports how many references resolve to declarations named `symbol`,
/// not where they are. Every such reference is an identifier token with that
/// name, and a declaration's own name token is never one. So when the file has
/// exactly `reference_count` such tokens outside declaration names, each of
/// them is one of ZLint's references. With any other count some token is
/// something else (a parameter, a field, text ZLint resolves elsewhere) and no
/// line is confirmed. `calls_only` keeps the confirmed tokens that are called.
fn collectConfirmedLines(allocator: std.mem.Allocator, contents: []const u8, symbol: []const u8, reference_count: usize, calls_only: bool, lines: *std.ArrayList(usize)) !void {
    const source = try allocator.dupeSentinel(u8, contents, 0);
    defer allocator.free(source);

    var tokenizer = std.zig.Tokenizer.init(source);
    var prev: std.zig.Token.Tag = .eof;
    var prev2: std.zig.Token.Tag = .eof;
    var line_no: usize = 1;
    var counted_to: usize = 0;
    var occurrences: usize = 0;
    // Line of an occurrence whose next token decides whether it is a call.
    var pending_line: ?usize = null;
    while (true) {
        const token = tokenizer.next();
        if (pending_line) |line| {
            if (!calls_only or token.tag == .l_paren) {
                if (lines.items.len == 0 or lines.items[lines.items.len - 1] != line) try lines.append(allocator, line);
            }
            pending_line = null;
        }
        if (token.tag == .eof) break;
        if (token.tag == .identifier and identifierIs(source[token.loc.start..token.loc.end], symbol) and !isDeclarationName(prev, prev2)) {
            line_no += std.mem.count(u8, source[counted_to..token.loc.start], "\n");
            counted_to = token.loc.start;
            occurrences += 1;
            pending_line = line_no;
        }
        prev2 = prev;
        prev = token.tag;
    }
    if (occurrences != reference_count) lines.clearRetainingCapacity();
}

/// True when identifier token text names `symbol`, plain or as `@"symbol"`.
fn identifierIs(text: []const u8, symbol: []const u8) bool {
    if (std.mem.eql(u8, text, symbol)) return true;
    return text.len == symbol.len + 3 and std.mem.startsWith(u8, text, "@\"") and text[text.len - 1] == '"' and std.mem.eql(u8, text[2 .. text.len - 1], symbol);
}

/// True when an identifier after `prev` (itself after `prev2`) is certainly
/// the name a declaration introduces. `const`/`var` count only where a
/// declaration can start, so the pointee of `*const T` stays a reference.
fn isDeclarationName(prev: std.zig.Token.Tag, prev2: std.zig.Token.Tag) bool {
    return switch (prev) {
        .keyword_fn => true,
        .keyword_const, .keyword_var => switch (prev2) {
            .eof,
            .semicolon,
            .l_brace,
            .r_brace,
            .doc_comment,
            .container_doc_comment,
            .string_literal,
            .keyword_pub,
            .keyword_export,
            .keyword_extern,
            .keyword_threadlocal,
            .keyword_comptime,
            => true,
            else => false,
        },
        else => false,
    };
}

/// Fuses parser index matches with caller-supplied zlint/zwanzig findings for a
/// query. Confidence is `high` when two or more independent sources agree
/// (consensus), `medium` for a single parser match, `low` otherwise. Malformed
/// findings JSON fails with InvalidCache. Returns an allocator-owned result object.
pub fn staticFusion(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: FusionRequest) SemanticError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const index = try buildIndex(allocator, context, .{ .limit = request.index_limit, .tool_name = "zig_static_fusion" });
    const matches = try semanticMatchesValue(allocator, index.value, request.query, null, @max(request.match_limit, 1));
    const zlint_findings = if (request.zlint_findings) |text| normalizeFindingsText(allocator, text, "zlint") catch return error.InvalidCache else std.json.Value{ .array = std.json.Array.init(allocator) };
    const zwanzig_findings = if (request.zwanzig_findings) |text| normalizeFindingsText(allocator, text, "zwanzig") catch return error.InvalidCache else std.json.Value{ .array = std.json.Array.init(allocator) };
    const zlint_related = try findingsMatchingQuery(allocator, zlint_findings.array, request.query);
    const zwanzig_related = try findingsMatchingQuery(allocator, zwanzig_findings.array, request.query);
    var sources = std.json.Array.init(allocator);
    if (matches.array.items.len > 0) try sources.append(.{ .string = "parser" });
    if (zlint_related.array.items.len > 0) try sources.append(.{ .string = "zlint" });
    if (zwanzig_related.array.items.len > 0) try sources.append(.{ .string = "zwanzig" });
    const consensus = sources.items.len >= 2;

    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_static_fusion" });
    try obj.put(allocator, "query", try ownedString(allocator, request.query));
    try obj.put(allocator, "matches", matches);
    try obj.put(allocator, "lint_evidence", try lintEvidenceValue(allocator, zlint_findings.array, zlint_related.array, zwanzig_findings.array, zwanzig_related.array));
    try obj.put(allocator, "evidence_sources", .{ .array = sources });
    try obj.put(allocator, "consensus", .{ .bool = consensus });
    try obj.put(allocator, "fusion_source", .{ .string = if (consensus) "consensus" else "disagreement_or_single_source" });
    try obj.put(allocator, "confidence", .{ .string = if (consensus) "high" else if (matches.array.items.len > 0) "medium" else "low" });
    try obj.put(allocator, "recommended_cross_check", try stringArrayValue(allocator, &.{ "zig build test", "ZLS references", "zig_lint_compare" }));
    try putIndexCoverage(allocator, &obj, index.value);
    return .{ .object = obj };
}

/// Serializes the built index for export. Source-mutating: it writes to
/// `request.output` only when `apply` is true; otherwise it returns a preview
/// (byte count plus the artifact) and writes nothing. Returns an allocator-owned
/// result object.
pub fn exportIndex(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: ExportRequest) SemanticError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const index = try buildIndex(allocator, context, .{ .limit = request.limit, .refresh = request.refresh, .tool_name = request.tool_name });
    var export_obj = std.json.ObjectMap.empty;
    try export_obj.put(allocator, "kind", .{ .string = request.tool_name });
    try export_obj.put(allocator, "format", try ownedString(allocator, request.format));
    try export_obj.put(allocator, "format_version", .{ .integer = semantic_format_version });
    try export_obj.put(allocator, "index", index.value);
    const export_value: std.json.Value = .{ .object = export_obj };
    const bytes = try serializeAlloc(allocator, export_value);
    defer allocator.free(bytes);
    if (request.apply) {
        _ = try context.workspace_store.write(.{
            .path = request.output,
            .bytes = bytes,
            .provenance = "static_analysis.semantic_export",
        });
    }

    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = request.tool_name });
    try obj.put(allocator, "apply", .{ .bool = request.apply });
    try obj.put(allocator, "output", try ownedString(allocator, request.output));
    try obj.put(allocator, "wrote", .{ .bool = request.apply });
    try obj.put(allocator, "preview_bytes", .{ .integer = @intCast(bytes.len) });
    if (!request.apply) try obj.put(allocator, "artifact_preview", export_value);
    try putIndexCoverage(allocator, &obj, index.value);
    return .{ .object = obj };
}

/// Content hash over the scanned file set (paths and bytes), seeded by the format
/// version. Identical sources yield an identical signature, which is how the cache
/// decides a stored index is still valid; an unreadable file hashes its path
/// and a marker, not bytes. Each path and each file's bytes are hashed after
/// their length, so moving bytes between a path and its contents (`ab` + `c`
/// against `a` + `bc`) or between files changes the signature.
/// A capped scan also hashes the uncapped file count, so the index is rebuilt
/// when the number of files left out changes.
pub fn semanticSignature(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, limit: usize) SemanticError!u64 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var hasher = std.hash.Wyhash.init(semantic_format_version);
    var scan = try context.workspace_scanner.scanZigFiles(allocator, .{
        .max_files = @max(limit, 1),
        .provenance = "static_analysis.semantic_signature",
    });
    defer scan.deinit(allocator);
    for (scan.files) |file| {
        hashLengthPrefixed(&hasher, file.path);
        const read = context.workspace_store.read(allocator, .{
            .path = file.path,
            .max_bytes = default_source_read_limit,
            .provenance = "static_analysis.semantic_signature",
        }) catch {
            hasher.update(&.{0});
            continue;
        };
        defer read.deinit(allocator);
        hasher.update(&.{1});
        hashLengthPrefixed(&hasher, read.bytes);
    }
    if (scan.truncated) {
        const matched: u64 = scan.matched_file_count orelse 0;
        hasher.update("scan_truncated");
        hasher.update(std.mem.asBytes(&matched));
    }
    return hasher.final();
}

/// Hashes `bytes` after its length, so adjacent fields cannot run together.
fn hashLengthPrefixed(hasher: *std.hash.Wyhash, bytes: []const u8) void {
    const len: u64 = bytes.len;
    hasher.update(std.mem.asBytes(&std.mem.nativeToLittle(u64, len)));
    hasher.update(bytes);
}

/// `buildIndexValue` with `kind` set to `tool_name`: the index object for a
/// caller that does not go through the cache.
pub fn semanticIndexValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, limit: usize, tool_name: []const u8) SemanticError!std.json.Value {
    return withKind(allocator, try buildIndexValue(allocator, context, limit), tool_name);
}

/// Returns `value` with `kind` as its first field. A cached index is shared by
/// every semantic tool, so the caller's name is added here, never stored.
fn withKind(allocator: std.mem.Allocator, value: std.json.Value, tool_name: []const u8) !std.json.Value {
    const source = switch (value) {
        .object => |object| object,
        else => return value,
    };
    var out = std.json.ObjectMap.empty;
    try out.ensureTotalCapacity(allocator, source.count() + 1);
    try out.put(allocator, "kind", .{ .string = tool_name });
    var it = source.iterator();
    while (it.next()) |entry| {
        if (std.mem.eql(u8, entry.key_ptr.*, "kind")) continue;
        try out.put(allocator, entry.key_ptr.*, entry.value_ptr.*);
    }
    return .{ .object = out };
}

/// Copies the index's scan coverage and completeness onto a result derived
/// from it, so a lookup that found nothing says whether files were left out.
fn putIndexCoverage(allocator: std.mem.Allocator, obj: *std.json.ObjectMap, index: std.json.Value) !void {
    const root = switch (index) {
        .object => |object| object,
        else => return,
    };
    if (root.get("file_count")) |count| try obj.put(allocator, "indexed_file_count", count);
    for ([_][]const u8{ "scan_limit", "scan_truncated", "matched_file_count", "omitted_file_count", "unreadable_dir_count", "unreadable_dirs", "partial_result", "result_complete" }) |field| {
        if (root.get(field)) |field_value| try obj.put(allocator, field, field_value);
    }
}

/// Scans up to `limit` workspace files in sorted path order and builds the
/// index object (declarations, imports, tests, plus per-file parse status)
/// without a `kind`, which is the form the cache stores. Files that parse
/// contribute parser-sourced entries; files that fail or only partially parse fall
/// back to heuristic declarations, and `partial_result`/`parse_error_count` record
/// that the result is incomplete. Unreadable files are listed under `skipped_files`,
/// `scan_truncated` reports files left out by the cap, and
/// `unreadable_dir_count`/`walk_errors` count directories the walk skipped. Returns an
/// allocator-owned result object.
fn buildIndexValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, limit: usize) SemanticError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var files = std.json.Array.init(allocator);
    var declarations = std.json.Array.init(allocator);
    var imports = std.json.Array.init(allocator);
    var tests = std.json.Array.init(allocator);
    var skipped = std.json.Array.init(allocator);
    const scan_limit = @max(limit, 1);
    var scan = try context.workspace_scanner.scanZigFiles(allocator, .{
        .max_files = scan_limit,
        .provenance = "static_analysis.semantic_index",
    });
    defer scan.deinit(allocator);
    const coverage = workspace_scans.ScanCoverage.fromScan(scan_limit, scan);

    var partial_result = false;
    var parse_error_count: i64 = 0;
    var seen: usize = 0;
    for (scan.files) |file| {
        const read = context.workspace_store.read(allocator, .{
            .path = file.path,
            .max_bytes = default_source_read_limit,
            .provenance = "static_analysis.semantic_index",
        }) catch |err| {
            try skipped.append(try skippedFileValue(allocator, file.path, err));
            continue;
        };
        defer read.deinit(allocator);
        seen += 1;
        const stats = try appendFileIndex(allocator, file.path, read.bytes, &files, &declarations, &imports, &tests);
        partial_result = partial_result or stats.partial_result;
        parse_error_count += stats.parse_error_count;
    }
    partial_result = partial_result or skipped.items.len > 0 or coverage.incomplete();

    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "format", .{ .string = "zigars.semantic_index" });
    try obj.put(allocator, "format_version", .{ .integer = semantic_format_version });
    try obj.put(allocator, "parse_status", .{ .string = if (parse_error_count > 0) "syntax_errors" else if (partial_result) "partial" else "ok" });
    try obj.put(allocator, "partial_result", .{ .bool = partial_result });
    try obj.put(allocator, "result_complete", .{ .bool = !partial_result });
    try obj.put(allocator, "parse_error_count", .{ .integer = parse_error_count });
    try obj.put(allocator, "evidence_sources", try stringArrayValue(allocator, &.{ "parser", "heuristic", "profile" }));
    try obj.put(allocator, "files", .{ .array = files });
    try obj.put(allocator, "declarations", .{ .array = declarations });
    try obj.put(allocator, "imports", .{ .array = imports });
    try obj.put(allocator, "tests", .{ .array = tests });
    try obj.put(allocator, "build_targets", try stringArrayValue(allocator, &.{ "zig build", "zig build test" }));
    try obj.put(allocator, "file_count", .{ .integer = @intCast(seen) });
    try obj.put(allocator, "declaration_count", .{ .integer = @intCast(declarations.items.len) });
    try obj.put(allocator, "import_count", .{ .integer = @intCast(imports.items.len) });
    try obj.put(allocator, "test_count", .{ .integer = @intCast(tests.items.len) });
    try obj.put(allocator, "skipped_files", .{ .array = skipped });
    try obj.put(allocator, "skipped_file_count", .{ .integer = @intCast(skipped.items.len) });
    try workspace_scans.putScanCoverage(allocator, &obj, coverage);
    try obj.put(allocator, "walk_errors", .{ .integer = @intCast(coverage.unreadable_dir_count) });
    return .{ .object = obj };
}

/// Appends file index data into caller-provided storage, propagating allocation failures.
fn appendFileIndex(allocator: std.mem.Allocator, file: []const u8, contents: []const u8, files: *std.json.Array, declarations: *std.json.Array, imports: *std.json.Array, tests: *std.json.Array) !ParseStats {
    const summary = zig_analysis.parseSourceSummary(allocator, file, contents) catch null;
    const stats: ParseStats = if (summary) |s| .{ .partial_result = s.parse.partial_result, .parse_error_count = s.parse.parse_error_count } else .{ .partial_result = true, .parse_error_count = 0 };
    var file_decls = std.json.Array.init(allocator);
    var file_imports = std.json.Array.init(allocator);
    var file_tests = std.json.Array.init(allocator);
    if (summary) |s| {
        defer s.deinit(allocator);
        for (s.declarations) |decl_item| {
            const item = try semanticDeclValue(allocator, file, decl_item.line, decl_item.kind, decl_item.name, decl_item.public, decl_item.signature, "parser");
            try file_decls.append(item);
            try declarations.append(item);
        }
        for (s.imports) |import_item| {
            const item = try semanticImportValue(allocator, file, import_item.line, import_item.import, import_item.alias, "parser");
            try file_imports.append(item);
            try imports.append(item);
        }
        for (s.tests) |test_item| {
            const item = try semanticTestValue(allocator, file, test_item.line, test_item.name, test_item.command, "parser");
            try file_tests.append(item);
            try tests.append(item);
        }
    }
    // Fall back to heuristic declarations when the file did not parse at all, or
    // when a partial parse recovered no declarations, so a broken file still
    // contributes best-effort symbols instead of vanishing from the index.
    if (summary == null or (stats.partial_result and file_decls.items.len == 0)) {
        var decl_list = try zig_analysis.heuristicDeclarations(allocator, contents);
        defer decl_list.deinit(allocator);
        for (decl_list.items) |decl_item| {
            const item = try semanticDeclValue(allocator, file, decl_item.line, decl_item.kind, decl_item.name, decl_item.public, decl_item.signature, "heuristic");
            try file_decls.append(item);
            try declarations.append(item);
        }
    }
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "file", try ownedString(allocator, file));
    try obj.put(allocator, "parse_status", .{ .string = if (summary != null) zig_analysis.parseStatusName(summary.?.parse.status) else "heuristic_fallback" });
    try obj.put(allocator, "partial_result", .{ .bool = stats.partial_result });
    try obj.put(allocator, "result_complete", .{ .bool = !stats.partial_result });
    try obj.put(allocator, "parse_error_count", .{ .integer = stats.parse_error_count });
    try obj.put(allocator, "source_evidence", try stringArrayValue(allocator, if (summary != null) &.{ "parser", "heuristic" } else &.{"heuristic"}));
    try obj.put(allocator, "declarations", .{ .array = file_decls });
    try obj.put(allocator, "imports", .{ .array = file_imports });
    try obj.put(allocator, "tests", .{ .array = file_tests });
    try files.append(.{ .object = obj });
    return stats;
}

/// Serializes semantic decl fields into an allocator-owned JSON value; allocation failures propagate.
fn semanticDeclValue(allocator: std.mem.Allocator, file: []const u8, line: usize, kind: []const u8, name: ?[]const u8, public: bool, signature: []const u8, source: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var out = std.json.ObjectMap.empty;
    try out.put(allocator, "file", try ownedString(allocator, file));
    try out.put(allocator, "line", .{ .integer = @intCast(line) });
    try out.put(allocator, "kind", try ownedString(allocator, kind));
    try out.put(allocator, "name", if (name) |value| try ownedString(allocator, value) else .null);
    try out.put(allocator, "public", .{ .bool = public });
    try out.put(allocator, "signature", try ownedString(allocator, signature));
    try out.put(allocator, "location", try locationValue(allocator, file, line, 1));
    try out.put(allocator, "source", try ownedString(allocator, source));
    try out.put(allocator, "confidence", .{ .string = if (std.mem.eql(u8, source, "parser")) "high" else "medium" });
    try out.put(allocator, "evidence", try evidenceValue(allocator, source, if (std.mem.eql(u8, source, "parser")) "high" else "medium", "Declaration recovered from workspace source.", &.{ "ZLS definition", "zig ast-check" }));
    return .{ .object = out };
}

/// Serializes semantic import fields into an allocator-owned JSON value; allocation failures propagate.
fn semanticImportValue(allocator: std.mem.Allocator, file: []const u8, line: usize, import_name: []const u8, alias: ?[]const u8, source: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var out = std.json.ObjectMap.empty;
    try out.put(allocator, "file", try ownedString(allocator, file));
    try out.put(allocator, "line", .{ .integer = @intCast(line) });
    try out.put(allocator, "import", try ownedString(allocator, import_name));
    try out.put(allocator, "alias", if (alias) |value| try ownedString(allocator, value) else .null);
    try out.put(allocator, "source", try ownedString(allocator, source));
    try out.put(allocator, "confidence", .{ .string = "high" });
    try out.put(allocator, "evidence", try evidenceValue(allocator, source, "high", "Import recovered from workspace source.", &.{ "zig_imports mode=file", "zig build test" }));
    return .{ .object = out };
}

/// Serializes semantic test fields into an allocator-owned JSON value; allocation failures propagate.
fn semanticTestValue(allocator: std.mem.Allocator, file: []const u8, line: usize, name: ?[]const u8, command: []const u8, source: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var out = std.json.ObjectMap.empty;
    try out.put(allocator, "file", try ownedString(allocator, file));
    try out.put(allocator, "line", .{ .integer = @intCast(line) });
    try out.put(allocator, "name", if (name) |value| try ownedString(allocator, value) else .null);
    try out.put(allocator, "command", try ownedString(allocator, command));
    try out.put(allocator, "source", try ownedString(allocator, source));
    try out.put(allocator, "confidence", .{ .string = "high" });
    try out.put(allocator, "evidence", try evidenceValue(allocator, source, "high", "Test declaration recovered from workspace source.", &.{ "zig_test_discover engine=ast", "zig test <file>" }));
    return .{ .object = out };
}

/// Runs `zlint --print-ast` on one workspace file and returns the reference
/// counts it reports for `request.symbol`. A failed run or unreadable output
/// counts as no references; port errors (including cancellation) propagate.
fn zlintAstCountsForFile(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: SourceRefsRequest, file: []const u8) SemanticError!ZlintReferenceCounts {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const command_runner = context.command_runner orelse return error.MissingCommandRunner;
    const resolved = try context.workspace_store.resolve(allocator, .{ .path = file, .provenance = "static_analysis.zlint_ast" });
    defer resolved.deinit(allocator);
    const argv = [_][]const u8{ context.tool_paths.zlint, "--print-ast", resolved.path };
    const result = try command_runner.run(allocator, .{
        .argv = argv[0..],
        .cwd = context.workspace.root,
        .timeout_ms = request.timeout_ms,
        .provenance = "static_analysis.zlint_ast",
    });
    defer result.deinit(allocator);
    if (result.effectiveTerm().failed()) return .{};
    return zlintAstReferenceCounts(allocator, result.stdout, request.symbol) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{},
    };
}

/// Reference totals `zlint --print-ast` reports for the symbols of one name.
pub const ZlintReferenceCounts = struct {
    /// References to declarations with that name (shadowing gives several).
    references: usize = 0,
    /// The subset of `references` flagged "call".
    call_references: usize = 0,
};

/// Parses zlint --print-ast JSON output and totals the references of every
/// symbol named `symbol`. Tolerates the human-readable banner zlint prints
/// before the JSON by scanning from the first `{`. Missing or malformed
/// structure yields zero counts; only invalid JSON is an error.
pub fn zlintAstReferenceCounts(allocator: std.mem.Allocator, text: []const u8, symbol: []const u8) !ZlintReferenceCounts {
    // zlint prefixes a non-JSON banner line; start parsing at the first object brace.
    const start = std.mem.indexOfScalar(u8, text, '{') orelse return .{};
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, text[start..], .{});
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |o| o,
        else => return .{},
    };
    const symbols = switch (root.get("symbols") orelse .null) {
        .array => |array| array,
        else => return .{},
    };
    var counts: ZlintReferenceCounts = .{};
    for (symbols.items) |item| {
        const obj = switch (item) {
            .object => |o| o,
            else => continue,
        };
        if (!std.mem.eql(u8, stringField(obj, "name") orelse "", symbol)) continue;
        const refs = switch (obj.get("references") orelse .null) {
            .array => |array| array,
            // A same-named symbol without a reference list cannot be counted.
            else => return .{},
        };
        counts.references += refs.items.len;
        for (refs.items) |ref| {
            if (zlintReferenceHasFlag(ref, "call")) counts.call_references += 1;
        }
    }
    return counts;
}

/// Reports whether zlint --print-ast lists any reference to `symbol` (or,
/// when `calls_only`, one flagged "call"). See `zlintAstReferenceCounts`.
pub fn zlintAstSymbolHasReference(allocator: std.mem.Allocator, text: []const u8, symbol: []const u8, calls_only: bool) !bool {
    const counts = try zlintAstReferenceCounts(allocator, text, symbol);
    return if (calls_only) counts.call_references > 0 else counts.references > 0;
}

/// Implements zlint reference has flag workflow logic using caller-owned inputs.
fn zlintReferenceHasFlag(value: std.json.Value, flag: []const u8) bool {
    const obj = switch (value) {
        .object => |o| o,
        else => return false,
    };
    const flags = switch (obj.get("flags") orelse .null) {
        .array => |array| array,
        else => return false,
    };
    for (flags.items) |item| switch (item) {
        .string => |s| if (std.mem.eql(u8, s, flag)) return true,
        else => {},
    };
    return false;
}

/// Serializes semantic matches fields into an allocator-owned JSON value; allocation failures propagate.
fn semanticMatchesValue(allocator: std.mem.Allocator, index: std.json.Value, query_text: []const u8, kind_filter: ?[]const u8, limit: usize) !std.json.Value {
    const lower_query = try std.ascii.allocLowerString(allocator, query_text);
    var matches = std.json.Array.init(allocator);
    const root = switch (index) {
        .object => |o| o,
        else => return .{ .array = matches },
    };
    try appendMatchesFromArray(allocator, &matches, root.get("declarations") orelse .null, lower_query, "declaration", kind_filter, limit);
    try appendMatchesFromArray(allocator, &matches, root.get("imports") orelse .null, lower_query, "import", kind_filter, limit);
    try appendMatchesFromArray(allocator, &matches, root.get("tests") orelse .null, lower_query, "test", kind_filter, limit);
    return .{ .array = matches };
}

/// Appends matches from array data into caller-provided storage, propagating allocation failures.
fn appendMatchesFromArray(allocator: std.mem.Allocator, matches: *std.json.Array, value: std.json.Value, lower_query: []const u8, match_kind: []const u8, kind_filter: ?[]const u8, limit: usize) !void {
    if (matches.items.len >= limit) return;
    if (kind_filter) |filter| if (!std.mem.eql(u8, filter, match_kind) and !std.mem.eql(u8, filter, "any")) return;
    const array = switch (value) {
        .array => |a| a,
        else => return,
    };
    for (array.items) |item| {
        if (matches.items.len >= limit) break;
        const text = try searchableText(allocator, item);
        const lower_text = try std.ascii.allocLowerString(allocator, text);
        if (std.mem.indexOf(u8, lower_text, lower_query) == null) continue;
        var obj = std.json.ObjectMap.empty;
        try obj.put(allocator, "match_kind", try ownedString(allocator, match_kind));
        try obj.put(allocator, "item", item);
        try matches.append(.{ .object = obj });
    }
}

/// Declaration matches for a name lookup, exact matches first.
const DeclarationMatches = struct {
    matches: std.json.Array,
    /// Leading entries of `matches` whose name equals the symbol exactly.
    exact: usize,
};

/// How a declaration name relates to the symbol being looked up.
const NameMatch = enum {
    exact,
    case_insensitive,
    substring,

    fn of(name: []const u8, symbol: []const u8) ?NameMatch {
        if (std.mem.eql(u8, name, symbol)) return .exact;
        if (std.ascii.eqlIgnoreCase(name, symbol)) return .case_insensitive;
        if (std.ascii.findIgnoreCase(name, symbol) != null) return .substring;
        return null;
    }
};

/// Collects up to `limit` index declarations whose name matches `symbol`,
/// ranked exact, then case-insensitive, then substring. Only the `name` field
/// is compared.
fn declarationMatches(allocator: std.mem.Allocator, index: std.json.Value, symbol: []const u8, limit: usize) !DeclarationMatches {
    var out: DeclarationMatches = .{ .matches = std.json.Array.init(allocator), .exact = 0 };
    const declarations = switch (index) {
        .object => |root| switch (root.get("declarations") orelse .null) {
            .array => |array| array,
            else => return out,
        },
        else => return out,
    };
    if (symbol.len == 0) return out;
    for ([_]NameMatch{ .exact, .case_insensitive, .substring }) |tier| {
        for (declarations.items) |item| {
            if (out.matches.items.len >= limit) return out;
            const name = switch (item) {
                .object => |object| stringField(object, "name") orelse continue,
                else => continue,
            };
            const name_match = NameMatch.of(name, symbol) orelse continue;
            if (name_match != tier) continue;
            var obj = std.json.ObjectMap.empty;
            try obj.put(allocator, "match_kind", .{ .string = if (tier == .exact) "declaration" else "fuzzy_declaration" });
            try obj.put(allocator, "name_match", .{ .string = @tagName(tier) });
            try obj.put(allocator, "item", item);
            try out.matches.append(.{ .object = obj });
            if (tier == .exact) out.exact += 1;
        }
    }
    return out;
}

/// Normalizes findings text data into the representation consumed by this workflow.
fn normalizeFindingsText(allocator: std.mem.Allocator, text: []const u8, source: []const u8) !std.json.Value {
    var findings = std.json.Array.init(allocator);
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) return .{ .array = findings };
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
    defer parsed.deinit();
    const raw = findingsArray(allocator, parsed.value);
    for (raw.items) |item| try findings.append(try normalizeFindingValue(allocator, item, source));
    return .{ .array = findings };
}

/// Implements findings array workflow logic using caller-owned inputs.
fn findingsArray(allocator: std.mem.Allocator, value: std.json.Value) std.json.Array {
    switch (value) {
        .array => |array| return array,
        .object => |obj| {
            if (obj.get("findings")) |field_value| if (field_value == .array) return field_value.array;
            if (obj.get("diagnostics")) |field_value| if (field_value == .array) return field_value.array;
            if (obj.get("results")) |field_value| if (field_value == .array) return field_value.array;
        },
        else => {},
    }
    return std.json.Array.init(allocator);
}

/// Serializes normalize finding fields into an allocator-owned JSON value; allocation failures propagate.
fn normalizeFindingValue(allocator: std.mem.Allocator, value: std.json.Value, source: []const u8) !std.json.Value {
    const obj = switch (value) {
        .object => |o| o,
        else => std.json.ObjectMap.empty,
    };
    const location = switch (obj.get("location") orelse .null) {
        .object => |o| o,
        else => std.json.ObjectMap.empty,
    };
    const file = stringField(obj, "path") orelse stringField(obj, "file") orelse stringField(location, "file") orelse stringField(location, "path") orelse "unknown";
    const line: usize = @intCast(@max(integerField(obj, "line") orelse integerField(location, "line") orelse 1, 1));
    const column: usize = @intCast(@max(integerField(obj, "column") orelse integerField(location, "column") orelse 1, 1));
    const rule = stringField(obj, "rule") orelse stringField(obj, "rule_id") orelse stringField(obj, "code") orelse "unknown";
    const severity = stringField(obj, "severity") orelse stringField(obj, "level") orelse "info";
    const message = stringField(obj, "message") orelse stringField(obj, "title") orelse stringField(obj, "detail") orelse "";
    var out = std.json.ObjectMap.empty;
    try out.put(allocator, "source", try ownedString(allocator, source));
    try out.put(allocator, "rule", try ownedString(allocator, rule));
    try out.put(allocator, "severity", try ownedString(allocator, severity));
    try out.put(allocator, "location", try locationValue(allocator, file, line, column));
    try out.put(allocator, "message", try ownedString(allocator, message));
    try out.put(allocator, "confidence", .{ .string = "high" });
    try out.put(allocator, "recommended_cross_check", try stringArrayValue(allocator, &.{ "zig_lint_compare", "zig build test" }));
    try out.put(allocator, "comparison_key", .{ .string = try std.fmt.allocPrint(allocator, "{s}:{s}:{d}", .{ rule, file, line }) });
    try out.put(allocator, "fingerprint", try fingerprintValue(allocator, .{ .object = out }));
    return .{ .object = out };
}

/// Implements findings matching query workflow logic using caller-owned inputs.
fn findingsMatchingQuery(allocator: std.mem.Allocator, findings: std.json.Array, query_text: []const u8) !std.json.Value {
    var matches = std.json.Array.init(allocator);
    const lower_query = try std.ascii.allocLowerString(allocator, query_text);
    for (findings.items) |finding| {
        const text = try lintSearchableText(allocator, finding);
        const lower_text = try std.ascii.allocLowerString(allocator, text);
        if (std.mem.indexOf(u8, lower_text, lower_query) != null) try matches.append(finding);
    }
    return .{ .array = matches };
}

/// Implements lint searchable text workflow logic using caller-owned inputs.
fn lintSearchableText(allocator: std.mem.Allocator, finding: std.json.Value) ![]const u8 {
    const obj = switch (finding) {
        .object => |o| o,
        else => return "",
    };
    const loc = switch (obj.get("location") orelse .null) {
        .object => |o| o,
        else => std.json.ObjectMap.empty,
    };
    return std.fmt.allocPrint(allocator, "{s} {s} {s} {s}", .{
        stringField(obj, "rule") orelse "",
        stringField(obj, "message") orelse "",
        stringField(obj, "severity") orelse "",
        stringField(loc, "file") orelse "",
    });
}

/// Serializes lint evidence fields into an allocator-owned JSON value; allocation failures propagate.
fn lintEvidenceValue(allocator: std.mem.Allocator, zlint_all: std.json.Array, zlint_related: std.json.Array, zwanzig_all: std.json.Array, zwanzig_related: std.json.Array) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "zlint_total_count", .{ .integer = @intCast(zlint_all.items.len) });
    try obj.put(allocator, "zlint_related_count", .{ .integer = @intCast(zlint_related.items.len) });
    try obj.put(allocator, "zlint_related", .{ .array = zlint_related });
    try obj.put(allocator, "zwanzig_total_count", .{ .integer = @intCast(zwanzig_all.items.len) });
    try obj.put(allocator, "zwanzig_related_count", .{ .integer = @intCast(zwanzig_related.items.len) });
    try obj.put(allocator, "zwanzig_related", .{ .array = zwanzig_related });
    return .{ .object = obj };
}

/// Implements searchable text workflow logic using caller-owned inputs.
fn searchableText(allocator: std.mem.Allocator, value: std.json.Value) ![]const u8 {
    const obj = switch (value) {
        .object => |o| o,
        else => return "",
    };
    return std.fmt.allocPrint(allocator, "{s} {s} {s} {s}", .{
        stringField(obj, "file") orelse "",
        stringField(obj, "name") orelse "",
        stringField(obj, "import") orelse "",
        stringField(obj, "signature") orelse "",
    });
}

/// Serializes skipped file fields into an allocator-owned JSON value; allocation failures propagate.
fn skippedFileValue(allocator: std.mem.Allocator, path: []const u8, err: anyerror) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "path", try ownedString(allocator, path));
    try obj.put(allocator, "error", try ownedString(allocator, @errorName(err)));
    return .{ .object = obj };
}

/// Serializes location fields into an allocator-owned JSON value; allocation failures propagate.
fn locationValue(allocator: std.mem.Allocator, file: []const u8, line: usize, column: usize) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "file", try ownedString(allocator, file));
    try obj.put(allocator, "line", .{ .integer = @intCast(@max(line, 1)) });
    try obj.put(allocator, "column", .{ .integer = @intCast(@max(column, 1)) });
    return .{ .object = obj };
}

/// Serializes evidence fields into an allocator-owned JSON value; allocation failures propagate.
fn evidenceValue(allocator: std.mem.Allocator, source: []const u8, confidence: []const u8, detail: []const u8, verify_with: []const []const u8) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "source", try ownedString(allocator, source));
    try obj.put(allocator, "confidence", try ownedString(allocator, confidence));
    try obj.put(allocator, "detail", try ownedString(allocator, detail));
    try obj.put(allocator, "verify_with", try stringArrayValue(allocator, verify_with));
    return .{ .object = obj };
}

/// Serializes fingerprint fields into an allocator-owned JSON value; allocation failures propagate.
fn fingerprintValue(allocator: std.mem.Allocator, finding: std.json.Value) !std.json.Value {
    const obj = switch (finding) {
        .object => |o| o,
        else => return ownedString(allocator, "unknown"),
    };
    const source = stringField(obj, "source") orelse "unknown";
    const rule = stringField(obj, "rule") orelse "unknown";
    const message = stringField(obj, "message") orelse "";
    const location = switch (obj.get("location") orelse .null) {
        .object => |o| o,
        else => std.json.ObjectMap.empty,
    };
    const file = stringField(location, "file") orelse "unknown";
    const line = integerField(location, "line") orelse 0;
    return .{ .string = try std.fmt.allocPrint(allocator, "{s}:{s}:{s}:{d}:{s}", .{ source, rule, file, line, message }) };
}

/// Extracts string field data from JSON input without taking ownership of borrowed values.
fn stringField(obj: std.json.ObjectMap, field: []const u8) ?[]const u8 {
    return switch (obj.get(field) orelse .null) {
        .string => |s| s,
        else => null,
    };
}

/// Extracts integer field data from JSON input without taking ownership of borrowed values.
fn integerField(obj: std.json.ObjectMap, field: []const u8) ?i64 {
    return switch (obj.get(field) orelse .null) {
        .integer => |i| i,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch null,
        else => null,
    };
}

/// Copies the provided string into allocator-owned storage.
fn ownedString(allocator: std.mem.Allocator, value: []const u8) !std.json.Value {
    return .{ .string = try allocator.dupe(u8, value) };
}

/// Serializes string array fields into an allocator-owned JSON value; allocation failures propagate.
fn stringArrayValue(allocator: std.mem.Allocator, values: []const []const u8) !std.json.Value {
    var array = std.json.Array.init(allocator);
    for (values) |value| try array.append(try ownedString(allocator, value));
    return .{ .array = array };
}

/// Serializes alloc data into allocator-owned JSON text.
fn serializeAlloc(allocator: std.mem.Allocator, value: std.json.Value) ![]u8 {
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(allocator);
    try serializeValue(allocator, &bytes, value);
    return bytes.toOwnedSlice(allocator);
}

/// Serializes serialize fields into an allocator-owned JSON value; allocation failures propagate.
fn serializeValue(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: std.json.Value) !void {
    switch (value) {
        .null => try out.appendSlice(allocator, "null"),
        .bool => |b| try out.appendSlice(allocator, if (b) "true" else "false"),
        .integer => |i| try out.print(allocator, "{d}", .{i}),
        .float => |f| try out.print(allocator, "{d}", .{f}),
        .number_string => |s| try out.appendSlice(allocator, s),
        .string => |s| try serializeString(allocator, out, s),
        .array => |array| {
            try out.append(allocator, '[');
            for (array.items, 0..) |item, index| {
                if (index > 0) try out.append(allocator, ',');
                try serializeValue(allocator, out, item);
            }
            try out.append(allocator, ']');
        },
        .object => |object| {
            try out.append(allocator, '{');
            var it = object.iterator();
            var first = true;
            while (it.next()) |entry| {
                if (!first) try out.append(allocator, ',');
                first = false;
                try serializeString(allocator, out, entry.key_ptr.*);
                try out.append(allocator, ':');
                try serializeValue(allocator, out, entry.value_ptr.*);
            }
            try out.append(allocator, '}');
        },
    }
}

/// Serializes string data into allocator-owned JSON text.
fn serializeString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: []const u8) !void {
    const hex = "0123456789abcdef";
    try out.append(allocator, '"');
    for (value) |c| switch (c) {
        '"' => try out.appendSlice(allocator, "\\\""),
        '\\' => try out.appendSlice(allocator, "\\\\"),
        '\n' => try out.appendSlice(allocator, "\\n"),
        '\r' => try out.appendSlice(allocator, "\\r"),
        '\t' => try out.appendSlice(allocator, "\\t"),
        0...8, 11...12, 14...0x1f => {
            try out.appendSlice(allocator, "\\u00");
            try out.append(allocator, hex[c >> 4]);
            try out.append(allocator, hex[c & 0x0f]);
        },
        else => try out.append(allocator, c),
    };
    try out.append(allocator, '"');
}

test "semantic helper fallbacks normalize lint evidence and serialize primitives" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const empty = try normalizeFindingsText(allocator, "  \n", "zlint");
    try std.testing.expectEqual(@as(usize, 0), empty.array.items.len);
    const raw_array = try normalizeFindingsText(allocator, "[42]", "zlint");
    try std.testing.expectEqualStrings("unknown", raw_array.array.items[0].object.get("location").?.object.get("file").?.string);
    const findings = try normalizeFindingsText(allocator,
        \\{"findings":[{"rule":"r1","severity":"warning","path":"src/a.zig","line":"2","column":"3","message":"Widget warning"}]}
    , "zlint");
    const diagnostics = try normalizeFindingsText(allocator,
        \\{"diagnostics":[{"rule_id":"r2","level":"error","location":{"path":"src/b.zig","line":4,"column":5},"title":"Widget error"}]}
    , "zlint");
    const results = try normalizeFindingsText(allocator,
        \\{"results":[{"code":"r3","file":"src/c.zig","detail":"Widget info"}]}
    , "zwanzig");
    const fallback = try normalizeFindingsText(allocator, "42", "zlint");
    try std.testing.expectEqual(@as(usize, 0), fallback.array.items.len);
    try std.testing.expectEqualStrings("src/a.zig", findings.array.items[0].object.get("location").?.object.get("file").?.string);
    try std.testing.expectEqualStrings("src/b.zig", diagnostics.array.items[0].object.get("location").?.object.get("file").?.string);
    try std.testing.expectEqualStrings("src/c.zig", results.array.items[0].object.get("location").?.object.get("file").?.string);

    const related = try findingsMatchingQuery(allocator, findings.array, "widget");
    try std.testing.expectEqual(@as(usize, 1), related.array.items.len);
    const empty_search = try lintSearchableText(allocator, .null);
    try std.testing.expectEqualStrings("", empty_search);
    const searchable = try searchableText(allocator, .null);
    try std.testing.expectEqualStrings("", searchable);
    const unknown_fp = try fingerprintValue(allocator, .null);
    try std.testing.expectEqualStrings("unknown", unknown_fp.string);
    var fp_obj = std.json.ObjectMap.empty;
    try fp_obj.put(allocator, "source", .{ .string = "zlint" });
    try fp_obj.put(allocator, "rule", .{ .string = "rule" });
    try fp_obj.put(allocator, "message", .{ .string = "message" });
    try fp_obj.put(allocator, "location", .null);
    const no_location_search = try lintSearchableText(allocator, .{ .object = fp_obj });
    try std.testing.expectEqualStrings("rule message  ", no_location_search);
    const fp = try fingerprintValue(allocator, .{ .object = fp_obj });
    try std.testing.expectEqualStrings("zlint:rule:unknown:0:message", fp.string);
    var numbered = std.json.ObjectMap.empty;
    try numbered.put(allocator, "line", .{ .number_string = "12" });
    try std.testing.expectEqual(@as(i64, 12), integerField(numbered, "line").?);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try serializeValue(allocator, &out, .{ .float = 2.5 });
    try out.append(allocator, ' ');
    try serializeValue(allocator, &out, .{ .number_string = "17" });
    try std.testing.expectEqualStrings("2.5 17", out.items);

    const escaped = try serializeAlloc(allocator, .{ .string = "\"\\\r\t\x01" });
    try std.testing.expectEqualStrings("\"\\\"\\\\\\r\\t\\u0001\"", escaped);

    var fail_buf: [1]u8 = undefined;
    var fail_fba = std.heap.FixedBufferAllocator.init(&fail_buf);
    try std.testing.expectError(error.OutOfMemory, serializeAlloc(fail_fba.allocator(), .{ .string = "too long" }));
}

test "normalizeFindingsText frees the input parse handle (non-arena leak guard)" {
    // normalizeFindingsText is arena-masked in production: it intentionally leaks its
    // partial output on OOM. To isolate the `defer parsed.deinit()` fix we run the
    // success path under a tracking allocator, free only the builder-owned output,
    // then assert nothing remains live. Without the deinit, the parse arena chunks
    // stay live and the final assertion fails.
    var tracker = TrackingAllocator.init(std.testing.allocator);
    defer tracker.deinit();
    const allocator = tracker.allocator();

    const findings = try normalizeFindingsText(allocator,
        \\{"findings":[{"rule":"r1","severity":"error","path":"src/a.zig","line":3,"column":2,"message":"m"}]}
    , "zlint");
    try std.testing.expectEqual(@as(usize, 1), findings.array.items.len);
    tracker.freeJsonValue(findings);

    const fallback = try normalizeFindingsText(allocator, "42", "zlint");
    try std.testing.expectEqual(@as(usize, 0), fallback.array.items.len);
    tracker.freeJsonValue(fallback);

    try std.testing.expectEqual(@as(usize, 0), tracker.liveCount());
}

/// Test allocator that tracks live allocations so a JSON output tree can be freed
/// without touching borrowed/static string slices, isolating internal parse leaks.
const TrackingAllocator = struct {
    backing: std.mem.Allocator,
    live: std.AutoHashMap(usize, void),

    fn init(backing: std.mem.Allocator) TrackingAllocator {
        return .{ .backing = backing, .live = std.AutoHashMap(usize, void).init(backing) };
    }

    fn deinit(self: *TrackingAllocator) void {
        self.live.deinit();
    }

    fn allocator(self: *TrackingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn liveCount(self: *TrackingAllocator) usize {
        return self.live.count();
    }

    /// Frees a JSON value tree, freeing only string slices this allocator handed out.
    fn freeJsonValue(self: *TrackingAllocator, value: std.json.Value) void {
        switch (value) {
            .array => |array| {
                for (array.items) |item| self.freeJsonValue(item);
                var owned = array;
                owned.deinit();
            },
            .object => |object| {
                var owned = object;
                var it = owned.iterator();
                while (it.next()) |entry| self.freeJsonValue(entry.value_ptr.*);
                owned.deinit(self.allocator());
            },
            .string => |string| {
                if (string.len != 0 and self.live.contains(@intFromPtr(string.ptr))) {
                    self.allocator().free(string);
                }
            },
            else => {},
        }
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.backing.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.live.put(@intFromPtr(ptr), {}) catch {
            self.backing.rawFree(ptr[0..len], alignment, ret_addr);
            return null;
        };
        return ptr;
    }

    fn resize(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawResize(buf, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        const new_ptr = self.backing.rawRemap(buf, alignment, new_len, ret_addr) orelse return null;
        if (new_ptr != buf.ptr) {
            _ = self.live.remove(@intFromPtr(buf.ptr));
            self.live.put(@intFromPtr(new_ptr), {}) catch {};
        }
        return new_ptr;
    }

    fn free(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        _ = self.live.remove(@intFromPtr(buf.ptr));
        self.backing.rawFree(buf, alignment, ret_addr);
    }
};
