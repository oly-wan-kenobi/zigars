//! Language-reference search for the docs indexing domain: the curated
//! per-release sections, installed `langref.html` detection, the bundled and
//! installed searches with their release context and index metadata, and the
//! HTML heading, anchor, entity, and snippet handling they use.
const std = @import("std");
const parser_toolchain = @import("../../zig/parser_toolchain.zig");

/// A bundled Zig release (`0.16`, `0.17`).
const Release = parser_toolchain.Release;
/// How the bundled release relates to the project's Zig version.
const ReleaseMatch = parser_toolchain.ReleaseMatch;

// Shared text helpers extracted to docs_index/text.zig.
const docs_text = @import("text.zig");
const asciiLowerAlloc = docs_text.asciiLowerAlloc;

// Result provenance types extracted to docs_index/provenance.zig.
const provenance = @import("provenance.zig");
const Source = provenance.Source;
const installedLangrefSource = provenance.installedLangrefSource;
const bundledLangrefSource = provenance.bundledLangrefSource;

/// Curated fallback language-reference section.
pub const Section = struct {
    title: []const u8,
    anchor: []const u8,
    summary: []const u8,
    body: []const u8,
    /// Bundled releases the section text describes; release-specific
    /// variants of one topic share a title and anchor.
    span: parser_toolchain.ReleaseSpan = .all,
};

/// Bundled fallback language-reference sections, keyed by Zig release.
pub const sections = [_]Section{
    .{ .title = "Assignment", .anchor = "Assignment", .summary = "Assignment writes a value to a mutable memory location.", .body = "Use var for mutable local variables and const for immutable bindings. Assignment is not an expression and does not produce a value." },
    .{ .title = "Arrays", .anchor = "Arrays", .summary = "Arrays have a compile-time-known length and element type.", .body = "Array syntax is [N]T. ++ concatenates and ** repeats comptime-known arrays; @splat fills an array of the result type from one value. Slices use []T and carry pointer plus length at runtime.", .span = .only_0_16 },
    .{ .title = "Arrays", .anchor = "Arrays", .summary = "Arrays have a compile-time-known length and element type.", .body = "Array syntax is [N]T. ++ concatenates comptime-known arrays. Zig 0.17 removed the ** repetition operator: use @splat(value) with an array result type, or spell the repeated literal out. Slices use []T and carry pointer plus length at runtime.", .span = .since_0_17 },
    .{ .title = "Builtins", .anchor = "Builtin-Functions", .summary = "Builtin functions are compiler-provided operations whose names start with @.", .body = "Examples include @import, @as, @sizeOf, @alignOf, @TypeOf, @compileError, and @panic. zig_builtin_list lists every builtin of the project's Zig release." },
    .{ .title = "C Interop", .anchor = "C", .summary = "Zig calls C through extern declarations and translated C headers.", .body = "@cImport translates C code at compile time, with @cInclude, @cDefine, and @cUndef inside its block; build.zig translate-c steps (b.addTranslateC) are the alternative.", .span = .only_0_16 },
    .{ .title = "C Interop", .anchor = "C", .summary = "Zig calls C through extern declarations and translated C headers.", .body = "Zig 0.17 removed @cImport, @cInclude, @cDefine, and @cUndef: translate headers in build.zig with b.addTranslateC(...).createModule() and @import the resulting module.", .span = .since_0_17 },
    .{ .title = "Compile-Time Parameters", .anchor = "comptime", .summary = "comptime marks values and parameters that must be known during semantic analysis.", .body = "comptime enables generic functions, type construction, and compile-time execution. Branches and loops can also execute at comptime when their controlling values are comptime-known." },
    .{ .title = "Defer", .anchor = "defer", .summary = "defer schedules an expression to run when control leaves the current scope.", .body = "Deferred expressions run in reverse order. errdefer runs only when the scope exits with an error and is commonly used for cleanup after partial initialization." },
    .{ .title = "Division", .anchor = "Division", .summary = "Integer division builtins make the rounding mode explicit.", .body = "Use @divTrunc (toward zero), @divFloor (toward negative infinity), or @divExact (asserts no remainder), plus @rem and @mod for remainders.", .span = .only_0_16 },
    .{ .title = "Division", .anchor = "Division", .summary = "Integer division builtins make the rounding mode explicit.", .body = "Use @divTrunc (toward zero), @divFloor (toward negative infinity), @divCeil (toward positive infinity, new in Zig 0.17), or @divExact (asserts no remainder), plus @rem and @mod for remainders.", .span = .since_0_17 },
    .{ .title = "Enums", .anchor = "enum", .summary = "Enums define a set of named values with an optional integer tag type.", .body = "Use @tagName to get the current tag name and @intFromEnum/@enumFromInt to convert to and from the integer tag. Extern and packed enum layout have ABI and storage implications.", .span = .only_0_16 },
    .{ .title = "Enums", .anchor = "enum", .summary = "Enums define a set of named values with an optional integer tag type.", .body = "Use @tagName to get the current tag name and @backingInt/@fromBackingInt to convert to and from the backing integer; @intFromEnum and @enumFromInt remain only as deprecated aliases that Zig 0.17 zig fmt rewrites. Extern and packed enum layout have ABI and storage implications.", .span = .since_0_17 },
    .{ .title = "Error Sets", .anchor = "Error-Set-Type", .summary = "Error sets describe named error values.", .body = "Error unions combine an error set with a payload type using E!T. Use try, catch, if, and switch to handle or propagate errors." },
    .{ .title = "Functions", .anchor = "Functions", .summary = "Functions declare typed parameters and a return type.", .body = "Function bodies are analyzed when referenced. Parameters can be comptime-known, noalias, or ordinary runtime values." },
    .{ .title = "If", .anchor = "if", .summary = "if selects between branches using a boolean condition.", .body = "if can unwrap optionals and error unions. if expressions require compatible branch result types when used as a value." },
    .{ .title = "Optionals", .anchor = "Optional-Type", .summary = "Optional types represent either null or a payload value.", .body = "Optional syntax is ?T. Use if optional capture, orelse, or.? to handle nullable values explicitly." },
    .{ .title = "Pointers", .anchor = "Pointers", .summary = "Pointers reference memory and carry mutability, alignment, sentinel, and address-space information.", .body = "Single-item pointers use *T, many-item pointers use [*]T, and slices use []T. Pointer casts require explicit builtins and should preserve alignment and const rules." },
    .{ .title = "Slices", .anchor = "Slices", .summary = "Slices are runtime views over contiguous memory.", .body = "A slice stores a pointer and a length. Sentinel-terminated slices carry a known sentinel value after the final element." },
    .{ .title = "Structs", .anchor = "struct", .summary = "Structs group named fields and declarations.", .body = "Struct declarations can contain fields, methods, comptime declarations, and nested types. Layout defaults to Zig-defined unless extern or packed is requested." },
    .{ .title = "Switch", .anchor = "switch", .summary = "switch performs exhaustive selection over values.", .body = "Switch is commonly used with enums, tagged unions, integers, and error sets. Exhaustive handling is required unless an else branch is present." },
    .{ .title = "Tests", .anchor = "Zig-Test", .summary = "test declarations define code executed by zig test.", .body = "Use std.testing helpers for expectations and allocations. Test declarations are discovered by the test runner when their containing file is analyzed." },
    .{ .title = "Type Reflection", .anchor = "typeInfo", .summary = "@typeInfo describes a type at compile time.", .body = "@typeInfo returns std.builtin.Type. Struct, union, and enum info carry fields and decls slices of field and declaration structs, function info carries params, and std.meta.fields wraps the field slice.", .span = .only_0_16 },
    .{ .title = "Type Reflection", .anchor = "typeInfo", .summary = "@typeInfo describes a type at compile time.", .body = "@typeInfo returns std.lang.Type (std.builtin is a deprecated alias). Container info uses parallel arrays such as field_names, field_types, field_attrs, and decl_names; function info carries param_types and param_attrs; std.meta.fieldNames replaces the removed std.meta.fields.", .span = .since_0_17 },
    .{ .title = "Undefined", .anchor = "undefined", .summary = "undefined leaves a value uninitialized.", .body = "Reading undefined memory is illegal behavior. It is useful only when every byte will be initialized before the value is observed." },
    .{ .title = "Unions", .anchor = "union", .summary = "Unions store one field at a time, optionally with a tag.", .body = "Tagged unions combine a union payload with an enum tag and work naturally with switch." },
    .{ .title = "While", .anchor = "while", .summary = "while repeats a body while a condition holds.", .body = "while supports continue expressions, optional captures, error-union captures, and else clauses for natural completion." },
};

/// Number of bundled sections that describe `release`.
pub fn sectionCount(release: Release) usize {
    var count: usize = 0;
    for (sections) |section| {
        if (section.span.includes(release)) count += 1;
    }
    return count;
}

/// Candidate paths for installed language reference HTML, relative to the
/// toolchain lib directory. Official Zig release archives ship
/// `doc/langref.html` next to `lib/`, hence `../doc/langref.html`; the rest
/// cover source checkouts and distribution layouts.
pub const langref_candidates = [_][]const u8{
    "doc/langref.html",
    "doc/langref.html.in",
    "docs/langref.html",
    "docs/langref.html.in",
    "langref.html",
    "docs/index.html",
    "../doc/langref.html",
};

/// Probe counters collected while looking for installed language reference HTML.
pub const LangrefProbe = struct {
    path: ?[]const u8 = null,
    candidates_checked: usize = 0,
    rejected_candidates: usize = 0,
    unreadable_candidates: usize = 0,

    /// Returns rejected plus unreadable candidate count.
    pub fn skippedCandidates(self: LangrefProbe) usize {
        return self.rejected_candidates + self.unreadable_candidates;
    }
};

/// Heuristically validates that bytes look like Zig language-reference HTML.
/// Explicitly rejects docs/index.html because Zig websites ship an index page at
/// that path that is not the language reference, even though it mentions "Zig".
pub fn looksLikeLangref(rel_path: []const u8, bytes: []const u8) bool {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (std.mem.eql(u8, rel_path, "docs/index.html")) return false;
    if (std.mem.indexOf(u8, bytes, "Language Reference") != null or
        std.mem.indexOf(u8, bytes, "Zig Language Reference") != null)
    {
        return true;
    }
    if (std.mem.indexOf(u8, rel_path, "langref") == null) return false;
    return std.mem.indexOf(u8, bytes, "Zig") != null or std.mem.indexOf(u8, bytes, "zig") != null;
}

/// The project Zig version and the bundled release chosen for it. Strings
/// are borrowed; `version_source` is a static label (`zig_env`,
/// `zig_version`, `build_zon_minimum`, or `none`).
pub const ReleaseContext = struct {
    project_version: ?[]const u8 = null,
    version_source: []const u8 = "none",
    release: Release = parser_toolchain.newest_release,
    match: ReleaseMatch = .project_version_unknown,

    /// Selects the bundled release for a project version.
    pub fn forVersion(project_version: ?[]const u8, version_source: []const u8) ReleaseContext {
        const selection = parser_toolchain.selectRelease(project_version);
        return .{
            .project_version = project_version,
            .version_source = if (project_version == null) "none" else version_source,
            .release = selection.release,
            .match = selection.match,
        };
    }
};

/// Metadata explaining why bundled langref fallback was used.
pub const BundledFallbackMetadata = struct {
    installed_doc_available: bool = false,
    candidate_count: usize = 0,
    skipped_candidate_count: usize = 0,
    rejected_candidate_count: usize = 0,
    unreadable_candidate_count: usize = 0,
    parse_failure_count: usize = 0,
    fallback_reason: []const u8 = "installed_langref_not_found",
};

/// Metadata describing installed or bundled langref indexing.
pub const LangrefIndexMetadata = struct {
    strategy: []const u8,
    source_path: ?[]const u8 = null,
    indexed_sections: usize,
    heading_count: usize = 0,
    skipped_heading_count: usize = 0,
    installed_doc_available: bool,
    candidate_count: usize = 0,
    skipped_candidate_count: usize = 0,
    rejected_candidate_count: usize = 0,
    unreadable_candidate_count: usize = 0,
    parse_failure_count: usize = 0,
    fallback_reason: ?[]const u8 = null,
    /// Bundled release the fallback data is keyed to (also reported for
    /// installed results, where it names the release the project maps to).
    release: Release = parser_toolchain.newest_release,
    release_match: ReleaseMatch = .project_version_unknown,
    /// Owned by the result when non-null.
    project_version: ?[]const u8 = null,
    version_source: []const u8 = "none",
};

/// Owned language-reference match.
pub const LangrefMatch = struct {
    rank: usize,
    title: []const u8,
    anchor: []const u8,
    summary: []const u8,
    body: ?[]const u8 = null,
    snippet: ?[]const u8 = null,
    match_pass: []const u8,
    source_path: ?[]const u8 = null,

    /// Frees owned match text and optional source path.
    fn deinit(self: LangrefMatch, allocator: std.mem.Allocator) void {
        allocator.free(self.title);
        allocator.free(self.anchor);
        allocator.free(self.summary);
        if (self.body) |value| allocator.free(value);
        if (self.snippet) |value| allocator.free(value);
        if (self.source_path) |value| allocator.free(value);
    }
};

/// Owned language-reference search result.
pub const LangrefSearchResult = struct {
    query: []const u8,
    limit: usize,
    source: Source,
    metadata: LangrefIndexMetadata,
    matches: []LangrefMatch,

    /// Frees query, source path and version metadata, and all matches.
    pub fn deinit(self: LangrefSearchResult, allocator: std.mem.Allocator) void {
        allocator.free(self.query);
        if (self.source.path) |path| allocator.free(path);
        if (self.metadata.source_path) |path| allocator.free(path);
        if (self.metadata.project_version) |version| allocator.free(version);
        for (self.matches) |match| match.deinit(allocator);
        allocator.free(self.matches);
    }
};

/// Searches the bundled curated language-reference fallback for the release
/// in `release_context`. Two-pass ranking: title/anchor matches come before
/// summary/body matches so the most structurally relevant sections appear first.
pub fn langrefBundled(allocator: std.mem.Allocator, query: []const u8, limit: usize, release_context: ReleaseContext, fallback: BundledFallbackMetadata) !LangrefSearchResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const normalized_limit = @max(limit, 1);
    const lower_query = try asciiLowerAlloc(allocator, query);
    defer allocator.free(lower_query);

    var matches: std.ArrayList(LangrefMatch) = .empty;
    errdefer {
        for (matches.items) |match| match.deinit(allocator);
        matches.deinit(allocator);
    }
    _ = try appendBundledMatches(allocator, &matches, lower_query, normalized_limit, release_context.release, .title);
    if (matches.items.len < normalized_limit) {
        _ = try appendBundledMatches(allocator, &matches, lower_query, normalized_limit - matches.items.len, release_context.release, .body);
    }

    const owned_query = try allocator.dupe(u8, query);
    errdefer allocator.free(owned_query);
    const owned_version = if (release_context.project_version) |version| try allocator.dupe(u8, version) else null;
    errdefer if (owned_version) |version| allocator.free(version);
    return .{
        .query = owned_query,
        .limit = normalized_limit,
        .source = bundledLangrefSource(release_context.release),
        .metadata = .{
            .strategy = "bundled_curated_langref_index",
            .indexed_sections = sectionCount(release_context.release),
            .installed_doc_available = fallback.installed_doc_available,
            .candidate_count = fallback.candidate_count,
            .skipped_candidate_count = fallback.skipped_candidate_count,
            .rejected_candidate_count = fallback.rejected_candidate_count,
            .unreadable_candidate_count = fallback.unreadable_candidate_count,
            .parse_failure_count = fallback.parse_failure_count,
            .fallback_reason = fallback.fallback_reason,
            .release = release_context.release,
            .release_match = release_context.match,
            .project_version = owned_version,
            .version_source = release_context.version_source,
        },
        .matches = try matches.toOwnedSlice(allocator),
    };
}

/// Searches installed language-reference HTML headings and section text.
/// Sections without a non-empty title or anchor are skipped and counted in
/// skipped_heading_count. The returned result owns both the source.path and
/// metadata.source_path strings even though both duplicate `path`; the source
/// version is the project version from `release_context` (the toolchain the
/// installed file belongs to), copied into the result.
pub fn langrefInstalled(allocator: std.mem.Allocator, path: []const u8, html: []const u8, query: []const u8, limit: usize, probe: LangrefProbe, release_context: ReleaseContext) !LangrefSearchResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const normalized_limit = @max(limit, 1);
    const lower_query = try asciiLowerAlloc(allocator, query);
    defer allocator.free(lower_query);

    var matches: std.ArrayList(LangrefMatch) = .empty;
    errdefer {
        for (matches.items) |match| match.deinit(allocator);
        matches.deinit(allocator);
    }
    var heading_count: usize = 0;
    var skipped_heading_count: usize = 0;
    var pos: usize = 0;
    while (true) {
        const heading = nextHeading(html, pos) orelse break;
        heading_count += 1;
        pos = heading.end;
        const next = nextHeading(html, pos);
        const section_end = if (next) |n| n.start else html.len;
        const section_html = html[heading.start..section_end];
        const text = try stripHtmlAlloc(allocator, section_html);
        defer allocator.free(text);
        const stripped_title = try stripHtmlAlloc(allocator, heading.title_html);
        defer allocator.free(stripped_title);
        const title = std.mem.trim(u8, stripped_title, " \t\r\n");
        if (title.len == 0 or heading.anchor.len == 0) {
            skipped_heading_count += 1;
            continue;
        }
        const lower_text = try asciiLowerAlloc(allocator, text);
        defer allocator.free(lower_text);
        if (std.mem.indexOf(u8, lower_text, lower_query) == null) continue;
        if (matches.items.len >= normalized_limit) continue;
        const snippet = snippetForQuery(text, lower_text, lower_query);
        const summary = boundedSummary(text);
        const owned_title = try allocator.dupe(u8, title);
        errdefer allocator.free(owned_title);
        const owned_anchor = try allocator.dupe(u8, heading.anchor);
        errdefer allocator.free(owned_anchor);
        const owned_summary = try allocator.dupe(u8, summary);
        errdefer allocator.free(owned_summary);
        const owned_snippet = try allocator.dupe(u8, std.mem.trim(u8, snippet, " \t\r\n"));
        errdefer allocator.free(owned_snippet);
        const owned_source_path = try allocator.dupe(u8, path);
        errdefer allocator.free(owned_source_path);
        try matches.append(allocator, .{
            .rank = matches.items.len + 1,
            .title = owned_title,
            .anchor = owned_anchor,
            .summary = owned_summary,
            .snippet = owned_snippet,
            .match_pass = "html_section",
            .source_path = owned_source_path,
        });
    }

    const source_path = try allocator.dupe(u8, path);
    errdefer allocator.free(source_path);
    const metadata_source_path = try allocator.dupe(u8, path);
    errdefer allocator.free(metadata_source_path);
    const owned_query = try allocator.dupe(u8, query);
    errdefer allocator.free(owned_query);
    const owned_version = if (release_context.project_version) |version| try allocator.dupe(u8, version) else null;
    errdefer if (owned_version) |version| allocator.free(version);
    const owned_matches = try matches.toOwnedSlice(allocator);
    errdefer {
        for (owned_matches) |match| match.deinit(allocator);
        allocator.free(owned_matches);
    }
    return .{
        .query = owned_query,
        .limit = normalized_limit,
        .source = installedLangrefSource(source_path, owned_version),
        .metadata = .{
            .strategy = "installed_html_heading_scan",
            .source_path = metadata_source_path,
            .indexed_sections = heading_count - skipped_heading_count,
            .heading_count = heading_count,
            .skipped_heading_count = skipped_heading_count,
            .installed_doc_available = true,
            .candidate_count = probe.candidates_checked,
            .skipped_candidate_count = probe.skippedCandidates(),
            .rejected_candidate_count = probe.rejected_candidates,
            .unreadable_candidate_count = probe.unreadable_candidates,
            .release = release_context.release,
            .release_match = release_context.match,
            .project_version = owned_version,
            .version_source = release_context.version_source,
        },
        .matches = owned_matches,
    };
}

/// Ranking pass used when matching bundled language-reference sections.
pub const MatchPass = enum { title, body };

/// Appends bundled langref matches of `release` for one ranking pass;
/// allocation failures are returned without leaking partial matches.
pub fn appendBundledMatches(allocator: std.mem.Allocator, matches: *std.ArrayList(LangrefMatch), lower_query: []const u8, limit: usize, release: Release, pass: MatchPass) !usize {
    // Append in deterministic order so completion and snapshot output remain stable.
    var count: usize = 0;
    for (sections) |section| {
        if (count >= limit) break;
        if (!section.span.includes(release)) continue;
        if (!sectionMatches(section, lower_query, pass)) continue;
        count += 1;
        const title = try allocator.dupe(u8, section.title);
        errdefer allocator.free(title);
        const anchor = try allocator.dupe(u8, section.anchor);
        errdefer allocator.free(anchor);
        const summary = try allocator.dupe(u8, section.summary);
        errdefer allocator.free(summary);
        const body = try allocator.dupe(u8, section.body);
        errdefer allocator.free(body);
        try matches.append(allocator, .{
            .rank = matches.items.len + 1,
            .title = title,
            .anchor = anchor,
            .summary = summary,
            .body = body,
            .match_pass = @tagName(pass),
        });
    }
    return count;
}

/// Returns whether a bundled langref section matches the current title/body pass.
pub fn sectionMatches(section: Section, lower_query: []const u8, pass: MatchPass) bool {
    const title_hit = containsLowered(section.title, lower_query) or containsLowered(section.anchor, lower_query);
    return switch (pass) {
        .title => title_hit,
        .body => !title_hit and (containsLowered(section.summary, lower_query) or containsLowered(section.body, lower_query)),
    };
}

/// Performs an ASCII-insensitive containment check against lowercase query text.
pub fn containsLowered(haystack: []const u8, lower_query: []const u8) bool {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (lower_query.len == 0) return true;
    if (lower_query.len > haystack.len) return false;
    var start: usize = 0;
    while (start + lower_query.len <= haystack.len) : (start += 1) {
        for (lower_query, 0..) |query_char, offset| {
            if (std.ascii.toLower(haystack[start + offset]) != query_char) break;
        } else return true;
    }
    return false;
}

/// Borrowed HTML heading span and title slices found during langref parsing.
pub const HtmlHeading = struct {
    start: usize,
    end: usize,
    anchor: []const u8,
    title_html: []const u8,
};

/// Finds the next HTML heading and returns borrowed source slices.
pub fn nextHeading(html: []const u8, start_pos: usize) ?HtmlHeading {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var pos = start_pos;
    while (std.mem.indexOfPos(u8, html, pos, "<h")) |start| {
        if (start + 2 >= html.len or !std.ascii.isDigit(html[start + 2])) {
            pos = start + 2;
            continue;
        }
        const open_end = std.mem.indexOfScalarPos(u8, html, start, '>') orelse return null;
        const close = std.mem.indexOfPos(u8, html, open_end, "</h") orelse return null;
        const close_end = std.mem.indexOfScalarPos(u8, html, close, '>') orelse return null;
        const open_tag = html[start .. open_end + 1];
        const title_html = html[open_end + 1 .. close];
        const anchor = headingAnchor(open_tag, title_html) orelse "";
        return .{
            .start = start,
            .end = close_end + 1,
            .anchor = anchor,
            .title_html = title_html,
        };
    }
    return null;
}

/// Extracts an anchor id from a heading tag or linked heading content.
pub fn headingAnchor(open_tag: []const u8, title_html: []const u8) ?[]const u8 {
    return attrValue(open_tag, "id") orelse
        attrValue(open_tag, "name") orelse
        attrValue(title_html, "id") orelse
        attrValue(title_html, "name") orelse
        anchorHrefFragment(title_html);
}

/// Extracts a quoted HTML attribute value from borrowed tag text.
pub fn attrValue(text: []const u8, name: []const u8) ?[]const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const start = std.mem.indexOf(u8, text, name) orelse return null;
    var pos = start + name.len;
    while (pos < text.len and std.ascii.isWhitespace(text[pos])) pos += 1;
    if (pos >= text.len or text[pos] != '=') return null;
    pos += 1;
    while (pos < text.len and std.ascii.isWhitespace(text[pos])) pos += 1;
    if (pos >= text.len or (text[pos] != '"' and text[pos] != '\'')) return null;
    const quote = text[pos];
    const value_start = pos + 1;
    const value_end = std.mem.indexOfScalarPos(u8, text, value_start, quote) orelse return null;
    return text[value_start..value_end];
}

/// Extracts the fragment part from an anchor href.
pub fn anchorHrefFragment(text: []const u8) ?[]const u8 {
    const href = attrValue(text, "href") orelse return null;
    if (href.len < 2 or href[0] != '#') return null;
    return href[1..];
}

/// Strips HTML tags into allocator-owned text; allocation failures are returned.
pub fn stripHtmlAlloc(allocator: std.mem.Allocator, html: []const u8) ![]u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var in_tag = false;
    var i: usize = 0;
    while (i < html.len) : (i += 1) {
        const c = html[i];
        if (c == '<') {
            in_tag = true;
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') try out.append(allocator, ' ');
            continue;
        }
        if (c == '>') {
            in_tag = false;
            continue;
        }
        if (in_tag) continue;
        if (c == '&') {
            if (consumeEntity(html[i..])) |entity| {
                try out.append(allocator, entity.char);
                i += entity.len - 1;
                continue;
            }
        }
        try out.append(allocator, if (std.ascii.isWhitespace(c)) ' ' else c);
    }
    return out.toOwnedSlice(allocator);
}

/// Decoded HTML entity byte and consumed source length.
pub const Entity = struct { char: u8, len: usize };

/// Decodes a supported HTML entity prefix into one ASCII character.
pub fn consumeEntity(text: []const u8) ?Entity {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const entities = [_]struct { name: []const u8, char: u8 }{
        .{ .name = "&lt;", .char = '<' },
        .{ .name = "&gt;", .char = '>' },
        .{ .name = "&amp;", .char = '&' },
        .{ .name = "&quot;", .char = '"' },
        .{ .name = "&#39;", .char = '\'' },
    };
    for (entities) |entity| {
        if (std.mem.startsWith(u8, text, entity.name)) return .{ .char = entity.char, .len = entity.name.len };
    }
    return null;
}

/// Returns a bounded text window around the first lowercase query hit.
pub fn snippetForQuery(text: []const u8, lower_text: []const u8, lower_query: []const u8) []const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const hit = std.mem.indexOf(u8, lower_text, lower_query) orelse return text[0..@min(text.len, 240)];
    var start = hit;
    while (start > 0 and text[start - 1] != '.' and text[start - 1] != '\n') start -= 1;
    var end = hit + lower_query.len;
    while (end < text.len and text[end] != '.' and text[end] != '\n') end += 1;
    if (end < text.len) end += 1;
    if (end - start > 320) end = @min(text.len, start + 320);
    return text[start..end];
}

/// Returns a trimmed summary slice capped to the display limit.
pub fn boundedSummary(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    return trimmed[0..@min(trimmed.len, 360)];
}
