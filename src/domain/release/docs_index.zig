//! Docs indexing domain: version-keyed builtins, stdlib source scans,
//! language-reference search (bundled fallback and installed HTML), workspace
//! docs querying, and fenced-snippet parse verification. Bundled builtin and
//! langref data is keyed by Zig release (see `builtin_catalog` and
//! `parser_toolchain.Release`), and every result carries provenance metadata
//! naming the source and version actually used.

const std = @import("std");
const builtin_catalog = @import("builtin_catalog.zig");
const parser_toolchain = @import("../zig/parser_toolchain.zig");
const syntax_nesting = @import("../zig/syntax_nesting.zig");

/// A bundled Zig release (`0.16`, `0.17`).
pub const Release = parser_toolchain.Release;
/// How the bundled release relates to the project's Zig version.
pub const ReleaseMatch = parser_toolchain.ReleaseMatch;

/// Maximum bytes read from local stdlib source files.
pub const std_source_read_limit: usize = 512 * 1024;
/// Maximum bytes read while probing an installed language reference.
pub const langref_probe_read_limit: usize = 128 * 1024;
/// Maximum bytes read from installed language-reference HTML.
pub const langref_html_read_limit: usize = 2 * 1024 * 1024;
/// Maximum bytes read from caller-supplied evidence artifacts.
pub const evidence_read_limit: usize = 8 * 1024 * 1024;
/// Default upper bound for path walks that feed docs indexing.
pub const default_path_scan_limit: usize = 10_000;

/// Ranking contract text for builtin list results.
pub const builtin_list_ranking = "case-insensitive alphabetical builtin-name order, ignoring the leading @";
/// Ranking contract text for builtin doc results.
pub const builtin_doc_ranking = "exact builtin name (case-insensitive, @ optional) first, then case-insensitive name substring matches in list order; limit is applied after ranking";
/// Ranking contract text for std search results.
const std_search_ranking = "case-insensitive declaration/source hit sorted by relative path then line; limit is applied after sorting";
/// Ranking contract text for std item results.
const std_item_ranking = "exact declaration-name match, preferring the path implied by a qualified std name, then relative path and line; limit is applied after sorting";
/// Limitation text shared by stdlib source-scan results.
pub const std_scan_limitations = "Source scan only: no semantic import resolution, no rendered autodoc, and declaration docs are adjacent triple-slash comments only.";
/// Ranking contract text for bundled results.
pub const bundled_ranking = "bundled curated sections for the selected Zig release with title or anchor matches before summary/body matches; limit is applied after ranking";
/// Ranking contract text for installed results.
pub const installed_ranking = "installed HTML heading order for matching language-reference sections; limit is applied after document-order ranking";

// Shared text helpers extracted to docs_index/text.zig.
const docs_text = @import("docs_index/text.zig");
const stringField = docs_text.stringField;
const docCommentsBefore = docs_text.docCommentsBefore;
pub const lineNumber = docs_text.lineNumber;
pub const lineAt = docs_text.lineAt;
const shortString = docs_text.shortString;
const asciiLowerAlloc = docs_text.asciiLowerAlloc;

// Result provenance types extracted to docs_index/provenance.zig.
const provenance = @import("docs_index/provenance.zig");
pub const Completeness = provenance.Completeness;
pub const Source = provenance.Source;
pub const Contract = provenance.Contract;
pub const bundledBuiltinsSource = provenance.bundledBuiltinsSource;
pub const toolchainBuiltinsSource = provenance.toolchainBuiltinsSource;
pub const stdlibSource = provenance.stdlibSource;
pub const installedLangrefSource = provenance.installedLangrefSource;
pub const bundledLangrefSource = provenance.bundledLangrefSource;

// Language-reference search extracted to docs_index/langref.zig.
const langref = @import("docs_index/langref.zig");
pub const Section = langref.Section;
pub const sections = langref.sections;
pub const sectionCount = langref.sectionCount;
pub const langref_candidates = langref.langref_candidates;
pub const LangrefProbe = langref.LangrefProbe;
pub const looksLikeLangref = langref.looksLikeLangref;
pub const ReleaseContext = langref.ReleaseContext;
pub const BundledFallbackMetadata = langref.BundledFallbackMetadata;
pub const LangrefIndexMetadata = langref.LangrefIndexMetadata;
pub const LangrefMatch = langref.LangrefMatch;
pub const LangrefSearchResult = langref.LangrefSearchResult;
pub const langrefBundled = langref.langrefBundled;
pub const langrefInstalled = langref.langrefInstalled;
const attrValue = langref.attrValue;
const anchorHrefFragment = langref.anchorHrefFragment;
const consumeEntity = langref.consumeEntity;
const snippetForQuery = langref.snippetForQuery;

// Stdlib source scans extracted to docs_index/std_source.zig.
const std_source = @import("docs_index/std_source.zig");
pub const TextFile = std_source.TextFile;
pub const StdIndexMetadata = std_source.StdIndexMetadata;
pub const StdSourceMatch = std_source.StdSourceMatch;
pub const StdSearchResult = std_source.StdSearchResult;
pub const stdSearch = std_source.stdSearch;
pub const StdItemMatch = std_source.StdItemMatch;
pub const StdItemResult = std_source.StdItemResult;
pub const stdItem = std_source.stdItem;

/// One builtin as listed for the selected release. Strings borrow static
/// catalog data or the owning `BuiltinIndexInput`'s active names.
pub const BuiltinItem = struct {
    name: []const u8,
    /// Null when zigars bundles no documentation for the builtin.
    signature: ?[]const u8,
    summary: []const u8,
    /// `available` or `deprecated_alias`.
    status: []const u8,
    /// Whether the signature and summary come from the bundled catalog.
    documented: bool,
    /// Bundled release that documents the builtin when it is not the selected one.
    doc_release: ?[]const u8 = null,
    introduced_in: ?[]const u8 = null,
    removed_in: ?[]const u8 = null,
    replacement: ?[]const u8 = null,
    previous_name: ?[]const u8 = null,
    note: ?[]const u8 = null,
};

/// Drift evidence comparing the bundled release catalog with the active
/// toolchain's builtin source. A nil drift field means the toolchain source
/// was not supplied by the caller.
pub const BuiltinDriftInfo = struct {
    status: []const u8,
    confidence: []const u8,
    active_source_path: ?[]const u8 = null,
    active_count: usize = 0,
    /// Bundled names for the selected release that the active source lacks.
    bundled_missing_count: usize = 0,
    /// Active names the bundled catalog for the selected release lacks.
    active_extra_count: usize = 0,
    missing_names: []const []const u8 = &.{},
    extra_names_sample: []const []const u8 = &.{},
};

/// Builtin index evidence: the project version, the bundled release chosen
/// for it, and (when readable) the active toolchain's builtin names.
/// `owns_*` flags control deallocation in `deinitBuiltinIndexInput`; callers
/// that build this struct directly must set them to match which strings were
/// heap-allocated. `active_names` and its strings are always owned when non-empty.
pub const BuiltinIndexInput = struct {
    /// `zig env` version of the configured Zig.
    toolchain_version: ?[]const u8 = null,
    owns_toolchain_version: bool = false,
    /// Cached `zig version` or build.zig.zon minimum, used when `zig env` gave none.
    fallback_version: ?[]const u8 = null,
    owns_fallback_version: bool = false,
    /// Where the project version came from: `zig_env`, `zig_version`, `build_zon_minimum`, or `none`.
    version_source: []const u8 = "none",
    release: Release = parser_toolchain.newest_release,
    release_match: ReleaseMatch = .project_version_unknown,
    drift: ?BuiltinDriftInfo = null,
    owns_active_source_path: bool = false,
    /// Builtin names parsed from the active toolchain, sorted by `builtin_catalog.nameLessThan`.
    active_names: []const []const u8 = &.{},

    /// The project version used to select `release`, if any.
    pub fn projectVersion(self: BuiltinIndexInput) ?[]const u8 {
        return self.toolchain_version orelse self.fallback_version;
    }

    /// Whether the builtin name set comes from the active toolchain.
    pub fn fromToolchainSource(self: BuiltinIndexInput) bool {
        return self.active_names.len > 0;
    }

    /// Provenance of the listed builtin name set.
    pub fn source(self: BuiltinIndexInput) Source {
        if (self.fromToolchainSource()) {
            if (self.drift) |drift| if (drift.active_source_path) |path| return toolchainBuiltinsSource(path, self.toolchain_version);
        }
        return bundledBuiltinsSource(self.release);
    }
};

/// Inputs for `buildBuiltinIndexInput`; slices are borrowed and copied.
pub const BuiltinIndexOptions = struct {
    /// `zig env` version of the configured Zig.
    toolchain_version: ?[]const u8 = null,
    /// Version to use when `toolchain_version` is null.
    fallback_version: ?[]const u8 = null,
    /// Static label for `fallback_version` (`zig_version` or `build_zon_minimum`).
    fallback_version_source: []const u8 = "none",
    active_source_path: ?[]const u8 = null,
    /// Raw bytes of the active toolchain's std/zig/BuiltinFn.zig.
    active_source: ?[]const u8 = null,
};

/// Builtin list result; owns `items` and the input.
pub const BuiltinListResult = struct {
    input: BuiltinIndexInput,
    items: []BuiltinItem,

    /// Frees owned items and input evidence.
    pub fn deinit(self: BuiltinListResult, allocator: std.mem.Allocator) void {
        allocator.free(self.items);
        deinitBuiltinIndexInput(self.input, allocator);
    }
};

/// Ranked builtin doc match.
pub const BuiltinDocMatch = struct {
    rank: usize,
    item: BuiltinItem,
};

/// A builtin that matched the query in another bundled release only.
pub const OtherReleaseMatch = struct {
    name: []const u8,
    release: []const u8,
    /// Status of the builtin in the selected release (`absent`).
    note: []const u8,
};

/// Owned builtin-doc search result.
pub const BuiltinDocResult = struct {
    query: []const u8,
    limit: usize,
    input: BuiltinIndexInput,
    matches: []BuiltinDocMatch,
    /// Filled only when nothing matched in the selected release.
    other_release_matches: []OtherReleaseMatch,

    /// Frees owned input evidence and match storage.
    pub fn deinit(self: BuiltinDocResult, allocator: std.mem.Allocator) void {
        allocator.free(self.matches);
        allocator.free(self.other_release_matches);
        deinitBuiltinIndexInput(self.input, allocator);
    }
};

/// Frees owned optional strings, active names, and drift samples in builtin index input.
pub fn deinitBuiltinIndexInput(input: BuiltinIndexInput, allocator: std.mem.Allocator) void {
    if (input.owns_toolchain_version) if (input.toolchain_version) |version| allocator.free(version);
    if (input.owns_fallback_version) if (input.fallback_version) |version| allocator.free(version);
    if (input.drift) |drift| {
        if (input.owns_active_source_path) if (drift.active_source_path) |path| allocator.free(path);
        allocator.free(drift.missing_names);
        allocator.free(drift.extra_names_sample);
    }
    for (input.active_names) |name| allocator.free(name);
    if (input.active_names.len > 0) allocator.free(input.active_names);
}

/// Lists the builtins of the input's name set: the active toolchain's names
/// when available, else the bundled catalog of the selected release. The
/// result takes ownership of `input`, also on error.
pub fn builtinList(allocator: std.mem.Allocator, input: BuiltinIndexInput) !BuiltinListResult {
    errdefer deinitBuiltinIndexInput(input, allocator);
    return .{ .input = input, .items = try collectBuiltinItems(allocator, input) };
}

/// Searches the input's builtins by case-insensitive name: an exact name
/// (ignoring `@`) ranks first, then names containing the query or contained
/// in it, in list order. `limit` is clamped to at least 1. With no match, the
/// other bundled releases are searched so the result can say where the
/// builtin exists. The result takes ownership of `input`, also on error.
pub fn builtinDoc(allocator: std.mem.Allocator, query: []const u8, limit: usize, input: BuiltinIndexInput) !BuiltinDocResult {
    errdefer deinitBuiltinIndexInput(input, allocator);
    const normalized_limit = @max(limit, 1);
    const items = try collectBuiltinItems(allocator, input);
    defer allocator.free(items);
    const lower_query = try asciiLowerAlloc(allocator, query);
    defer allocator.free(lower_query);
    const bare_query = std.mem.trimStart(u8, std.mem.trim(u8, query, " \t\r\n"), "@");

    var matches: std.ArrayList(BuiltinDocMatch) = .empty;
    errdefer matches.deinit(allocator);
    for (items) |item| {
        if (matches.items.len >= normalized_limit) break;
        if (!std.ascii.eqlIgnoreCase(item.name[1..], bare_query)) continue;
        try matches.append(allocator, .{ .rank = matches.items.len + 1, .item = item });
    }
    for (items) |item| {
        if (matches.items.len >= normalized_limit) break;
        if (std.ascii.eqlIgnoreCase(item.name[1..], bare_query)) continue;
        if (!try builtinNameMatches(allocator, item.name, lower_query)) continue;
        try matches.append(allocator, .{ .rank = matches.items.len + 1, .item = item });
    }

    var others: std.ArrayList(OtherReleaseMatch) = .empty;
    errdefer others.deinit(allocator);
    if (matches.items.len == 0) {
        for (builtin_catalog.entries) |entry| {
            if (builtin_catalog.availableIn(entry, input.release) or nameIn(input.active_names, entry.name)) continue;
            if (!try builtinNameMatches(allocator, entry.name, lower_query)) continue;
            for (parser_toolchain.bundled_releases) |release| {
                if (release == input.release or !builtin_catalog.availableIn(entry, release)) continue;
                try others.append(allocator, .{ .name = entry.name, .release = release.text(), .note = "absent from the selected release" });
            }
        }
    }

    const owned_matches = try matches.toOwnedSlice(allocator);
    errdefer allocator.free(owned_matches);
    return .{
        .query = query,
        .limit = normalized_limit,
        .input = input,
        .matches = owned_matches,
        .other_release_matches = try others.toOwnedSlice(allocator),
    };
}

/// Returns whether a builtin name and a lowered query contain one another.
fn builtinNameMatches(allocator: std.mem.Allocator, name: []const u8, lower_query: []const u8) !bool {
    const lower_name = try asciiLowerAlloc(allocator, name);
    defer allocator.free(lower_name);
    return std.mem.indexOf(u8, lower_name, lower_query) != null or std.mem.indexOf(u8, lower_query, lower_name) != null;
}

/// Builds the caller-owned item list for the input's name set.
fn collectBuiltinItems(allocator: std.mem.Allocator, input: BuiltinIndexInput) ![]BuiltinItem {
    var items: std.ArrayList(BuiltinItem) = .empty;
    errdefer items.deinit(allocator);
    if (input.fromToolchainSource()) {
        for (input.active_names) |name| try items.append(allocator, itemForActiveName(name, input.release));
    } else {
        for (builtin_catalog.entries) |entry| {
            if (!builtin_catalog.availableIn(entry, input.release)) continue;
            try items.append(allocator, itemFromView(builtin_catalog.view(entry, input.release)));
        }
    }
    return items.toOwnedSlice(allocator);
}

/// Documents an active toolchain builtin from the selected release's catalog,
/// else from the bundled release that has it, else marks it undocumented.
fn itemForActiveName(name: []const u8, release: Release) BuiltinItem {
    if (builtin_catalog.find(name)) |entry| {
        if (builtin_catalog.availableIn(entry, release)) return itemFromView(builtin_catalog.view(entry, release));
        for (parser_toolchain.bundled_releases) |other| {
            if (!builtin_catalog.availableIn(entry, other)) continue;
            var item = itemFromView(builtin_catalog.view(entry, other));
            // The active toolchain has it, so it is available whatever the other release says.
            item.status = builtin_catalog.Status.available.text();
            item.removed_in = null;
            item.doc_release = other.text();
            return item;
        }
    }
    return .{
        .name = name,
        .signature = null,
        .summary = "Present in the active toolchain's std/zig/BuiltinFn.zig; zigars bundles no documentation for it.",
        .status = builtin_catalog.Status.available.text(),
        .documented = false,
    };
}

/// Converts a catalog release view into a listed item.
fn itemFromView(entry: builtin_catalog.ReleaseEntry) BuiltinItem {
    return .{
        .name = entry.name,
        .signature = entry.signature,
        .summary = entry.summary,
        .status = entry.status.text(),
        .documented = true,
        .introduced_in = entry.introduced_in,
        .removed_in = entry.removed_in,
        .replacement = entry.replacement,
        .previous_name = entry.previous_name,
        .note = entry.note,
    };
}

/// Builds owned builtin index input: copies the versions, selects the bundled
/// release for the project version (`zig env` first, then the fallback), and,
/// when `active_source` is given, parses the active builtin names and compares
/// them with that release's catalog. A source that yields zero names is
/// reported as active_builtin_source_parse_failed rather than drift-free.
pub fn buildBuiltinIndexInput(allocator: std.mem.Allocator, options: BuiltinIndexOptions) !BuiltinIndexInput {
    const owned_version = if (options.toolchain_version) |version| try allocator.dupe(u8, version) else null;
    errdefer if (owned_version) |version| allocator.free(version);
    const owned_fallback: ?[]u8 = fallback: {
        if (owned_version != null) break :fallback null;
        const version = options.fallback_version orelse break :fallback null;
        break :fallback try allocator.dupe(u8, version);
    };
    errdefer if (owned_fallback) |version| allocator.free(version);
    const owned_source_path = if (options.active_source_path) |path| try allocator.dupe(u8, path) else null;
    errdefer if (owned_source_path) |path| allocator.free(path);

    const selection = parser_toolchain.selectRelease(owned_version orelse owned_fallback);
    var drift = BuiltinDriftInfo{
        .status = if (owned_version == null) "toolchain_version_unavailable" else "toolchain_builtin_source_unavailable",
        .confidence = if (owned_version == null) "unavailable" else "version_only",
        .active_source_path = owned_source_path,
    };
    var active_names: []const []const u8 = &.{};
    if (options.active_source) |source_bytes| {
        active_names = try fillBuiltinDrift(allocator, source_bytes, selection.release, &drift);
    }
    return .{
        .toolchain_version = owned_version,
        .owns_toolchain_version = owned_version != null,
        .fallback_version = owned_fallback,
        .owns_fallback_version = owned_fallback != null,
        .version_source = if (owned_version != null) "zig_env" else if (owned_fallback != null) options.fallback_version_source else "none",
        .release = selection.release,
        .release_match = selection.match,
        .drift = drift,
        .owns_active_source_path = owned_source_path != null,
        .active_names = active_names,
    };
}

const max_drift_name_sample = 16;

/// Parses the active builtin names into an owned sorted slice and fills drift
/// counts against the bundled catalog of `release`. Returns an empty slice
/// (status active_builtin_source_parse_failed) when no names parse.
fn fillBuiltinDrift(allocator: std.mem.Allocator, source: []const u8, release: Release, drift: *BuiltinDriftInfo) ![]const []const u8 {
    const borrowed = try parseActiveBuiltinNames(allocator, source);
    defer allocator.free(borrowed);
    drift.active_count = borrowed.len;
    drift.confidence = "source_backed";
    if (borrowed.len == 0) {
        drift.status = "active_builtin_source_parse_failed";
        return &.{};
    }

    const names = try allocator.alloc([]const u8, borrowed.len);
    var copied: usize = 0;
    errdefer {
        for (names[0..copied]) |name| allocator.free(name);
        allocator.free(names);
    }
    for (borrowed) |name| {
        names[copied] = try allocator.dupe(u8, name);
        copied += 1;
    }
    std.mem.sort([]const u8, names, {}, nameSortLessThan);

    var missing: std.ArrayList([]const u8) = .empty;
    defer missing.deinit(allocator);
    var extra: std.ArrayList([]const u8) = .empty;
    defer extra.deinit(allocator);
    for (builtin_catalog.entries) |entry| {
        if (!builtin_catalog.availableIn(entry, release) or nameIn(names, entry.name)) continue;
        drift.bundled_missing_count += 1;
        if (missing.items.len < max_drift_name_sample) try missing.append(allocator, entry.name);
    }
    for (names) |name| {
        const entry = builtin_catalog.find(name);
        if (entry != null and builtin_catalog.availableIn(entry.?, release)) continue;
        drift.active_extra_count += 1;
        if (extra.items.len < max_drift_name_sample) try extra.append(allocator, name);
    }
    const missing_names = try missing.toOwnedSlice(allocator);
    errdefer allocator.free(missing_names);
    const extra_names = try extra.toOwnedSlice(allocator);
    drift.missing_names = missing_names;
    drift.extra_names_sample = extra_names;
    drift.status = if (drift.bundled_missing_count == 0 and drift.active_extra_count == 0)
        "bundled_release_matches_active_builtin_source"
    else
        "bundled_release_differs_from_active_builtin_source";
    return names;
}

/// Sort adapter for builtin names.
fn nameSortLessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
    return builtin_catalog.nameLessThan(lhs, rhs);
}

/// Parses active builtin names from toolchain source into a slice whose
/// strings borrow `source`; the caller frees only the slice.
fn parseActiveBuiltinNames(allocator: std.mem.Allocator, source: []const u8) ![]const []const u8 {
    // Normalize input here so downstream paths can rely on validated shape.
    const list_start = std.mem.indexOf(u8, source, "pub const list") orelse return allocator.alloc([]const u8, 0);
    const list_end = std.mem.indexOfPos(u8, source, list_start, "});") orelse source.len;
    const list_source = source[list_start..list_end];
    var names: std.ArrayList([]const u8) = .empty;
    errdefer names.deinit(allocator);
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, list_source, pos, "\"@")) |hit| {
        const start = hit + 1;
        const end = std.mem.indexOfScalarPos(u8, list_source, start, '"') orelse break;
        const name = list_source[start..end];
        if (looksLikeBuiltinName(name) and !nameIn(names.items, name)) try names.append(allocator, name);
        pos = end + 1;
    }
    return names.toOwnedSlice(allocator);
}

/// Returns whether a string has the shape of a Zig builtin name.
fn looksLikeBuiltinName(name: []const u8) bool {
    if (name.len < 2 or name[0] != '@') return false;
    for (name[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

/// Returns whether a name appears in a string slice set.
fn nameIn(names: []const []const u8, needle: []const u8) bool {
    for (names) |name| if (std.mem.eql(u8, name, needle)) return true;
    return false;
}

/// Owned docs index entry for one scanned file.
pub const DocsEntry = struct {
    path: []const u8,
    source_family: []const u8,
    bytes: usize,
    first_heading: ?[]const u8 = null,

    /// Frees owned path and optional heading.
    fn deinit(self: DocsEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        if (self.first_heading) |value| allocator.free(value);
    }
};

/// Owned docs query match.
pub const DocsMatch = struct {
    path: []const u8,
    source_family: []const u8,
    line: usize,
    snippet: []const u8,
    confidence: []const u8 = "medium",

    /// Frees owned path and snippet text.
    fn deinit(self: DocsMatch, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.snippet);
    }
};

/// Owned index result for documentation-relevant files.
pub const DocsIndexResult = struct {
    scope: []const u8,
    files_scanned: usize,
    skipped_files: usize,
    entries: []DocsEntry,

    /// Frees scope and all owned entries.
    pub fn deinit(self: DocsIndexResult, allocator: std.mem.Allocator) void {
        allocator.free(self.scope);
        for (self.entries) |entry| entry.deinit(allocator);
        allocator.free(self.entries);
    }
};

/// Owned docs query result over project docs and optional autodoc text.
pub const DocsQueryResult = struct {
    query: []const u8,
    scope: []const u8,
    files_scanned: usize,
    skipped_files: usize,
    matches: []DocsMatch,

    /// Frees query metadata and all owned matches.
    pub fn deinit(self: DocsQueryResult, allocator: std.mem.Allocator) void {
        allocator.free(self.query);
        allocator.free(self.scope);
        for (self.matches) |match| match.deinit(allocator);
        allocator.free(self.matches);
    }
};

/// Builds an index of documentation files within the requested scope.
pub fn docsIndex(allocator: std.mem.Allocator, scope: []const u8, files: []const TextFile, skipped_files: usize, limit: usize) !DocsIndexResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var entries: std.ArrayList(DocsEntry) = .empty;
    errdefer {
        for (entries.items) |entry| entry.deinit(allocator);
        entries.deinit(allocator);
    }
    const normalized_limit = @max(limit, 1);
    var files_scanned: usize = 0;
    for (files) |file| {
        if (entries.items.len >= normalized_limit) break;
        if (!isDocsScopePath(scope, file.path)) continue;
        files_scanned += 1;
        // Build the entry before appending: if the list-grow fails, the entry's
        // owned slices must be freed rather than orphaned (a bare
        // `entries.append(allocator, try docsEntrySummary(...))` leaks on OOM).
        const entry = try docsEntrySummary(allocator, file.path, file.bytes);
        entries.append(allocator, entry) catch {
            entry.deinit(allocator);
            return error.OutOfMemory;
        };
    }
    const owned_scope = try allocator.dupe(u8, scope);
    errdefer allocator.free(owned_scope);
    const owned_entries = try entries.toOwnedSlice(allocator);
    errdefer {
        for (owned_entries) |entry| entry.deinit(allocator);
        allocator.free(owned_entries);
    }
    return .{
        .scope = owned_scope,
        .files_scanned = files_scanned,
        .skipped_files = skipped_files,
        .entries = owned_entries,
    };
}

/// Queries documentation files and optional autodoc text for a source match.
pub fn docsQuery(allocator: std.mem.Allocator, query: []const u8, scope: []const u8, files: []const TextFile, autodoc_text: ?[]const u8, skipped_files: usize, limit: usize) !DocsQueryResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const normalized_limit = @max(limit, 1);
    const lower_query = try asciiLowerAlloc(allocator, query);
    defer allocator.free(lower_query);
    var matches: std.ArrayList(DocsMatch) = .empty;
    errdefer {
        for (matches.items) |match| match.deinit(allocator);
        matches.deinit(allocator);
    }
    var files_scanned: usize = 0;
    for (files) |file| {
        if (matches.items.len >= normalized_limit) break;
        if (!isDocsScopePath(scope, file.path)) continue;
        files_scanned += 1;
        const lower = try asciiLowerAlloc(allocator, file.bytes);
        defer allocator.free(lower);
        const hit = std.mem.indexOf(u8, lower, lower_query) orelse continue;
        // See docsIndex: build before append so an OOM list-grow frees the match.
        const match = try docsMatch(allocator, file.path, file.bytes, hit, "workspace_text");
        matches.append(allocator, match) catch {
            match.deinit(allocator);
            return error.OutOfMemory;
        };
    }
    if (autodoc_text) |text| {
        if (matches.items.len < normalized_limit) {
            const lower_text = try asciiLowerAlloc(allocator, text);
            defer allocator.free(lower_text);
            const hit = std.mem.indexOf(u8, lower_text, lower_query);
            if (hit) |index| {
                const match = try docsMatch(allocator, "inline_autodoc", text, index, "autodoc");
                matches.append(allocator, match) catch {
                    match.deinit(allocator);
                    return error.OutOfMemory;
                };
            }
        }
    }
    const owned_query = try allocator.dupe(u8, query);
    errdefer allocator.free(owned_query);
    const owned_scope = try allocator.dupe(u8, scope);
    errdefer allocator.free(owned_scope);
    const owned_matches = try matches.toOwnedSlice(allocator);
    errdefer {
        for (owned_matches) |match| match.deinit(allocator);
        allocator.free(owned_matches);
    }
    return .{
        .query = owned_query,
        .scope = owned_scope,
        .files_scanned = files_scanned,
        .skipped_files = skipped_files,
        .matches = owned_matches,
    };
}

/// Returns whether a path participates in a docs query scope.
/// Paths starting with "." or containing "zig-cache" or "zig-out/" are always excluded.
/// Recognized scopes: "docs" (Markdown under docs/ and README.md), "src" (.zig under src/),
/// "all" (any .md or .zig), default (Markdown or .zig under src/).
pub fn isDocsScopePath(scope: []const u8, path: []const u8) bool {
    // Normalize and constrain path handling here before any downstream filesystem action.
    if (std.mem.startsWith(u8, path, ".") or std.mem.indexOf(u8, path, "zig-cache") != null or std.mem.startsWith(u8, path, "zig-out/")) return false;
    const is_md = std.mem.endsWith(u8, path, ".md");
    const is_zig = std.mem.endsWith(u8, path, ".zig");
    if (std.mem.eql(u8, scope, "docs")) return is_md and (std.mem.startsWith(u8, path, "docs/") or std.mem.eql(u8, path, "README.md"));
    if (std.mem.eql(u8, scope, "src")) return is_zig and std.mem.startsWith(u8, path, "src/");
    if (std.mem.eql(u8, scope, "all")) return is_md or is_zig;
    return is_md or (is_zig and std.mem.startsWith(u8, path, "src/"));
}

/// Builds an owned docs entry summary for a workspace documentation file.
fn docsEntrySummary(allocator: std.mem.Allocator, path: []const u8, bytes: []const u8) !DocsEntry {
    const owned_path = try allocator.dupe(u8, path);
    errdefer allocator.free(owned_path);
    const owned_heading: ?[]const u8 = if (firstMarkdownHeading(bytes)) |heading| try allocator.dupe(u8, heading) else null;
    return .{
        .path = owned_path,
        .source_family = if (std.mem.endsWith(u8, path, ".zig")) "source_comments" else "project_docs",
        .bytes = bytes.len,
        .first_heading = owned_heading,
    };
}

/// Builds one owned docs match from a byte offset.
pub fn docsMatch(allocator: std.mem.Allocator, path: []const u8, bytes: []const u8, hit: usize, source: []const u8) !DocsMatch {
    const owned_path = try allocator.dupe(u8, path);
    errdefer allocator.free(owned_path);
    const owned_snippet = try allocator.dupe(u8, lineAt(bytes, hit));
    return .{
        .path = owned_path,
        .source_family = source,
        .line = lineNumber(bytes, hit),
        .snippet = owned_snippet,
    };
}

/// Returns the first markdown heading text as a borrowed slice.
fn firstMarkdownHeading(bytes: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (std.mem.startsWith(u8, trimmed, "#")) return trimmed;
    }
    return null;
}

/// Stable source fingerprint for raw docs or autodoc evidence.
pub const RawReference = struct {
    source_kind: []const u8,
    path: ?[]const u8 = null,
    bytes: usize,
    sha256: [64]u8,
};

/// Computes a raw evidence reference without allocating.
/// The SHA-256 digest is encoded as lowercase hex into the fixed `sha256` field.
/// All string fields are borrowed from the caller; no allocation occurs.
pub fn rawReference(source_kind: []const u8, path: ?[]const u8, bytes: []const u8) RawReference {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return .{
        .source_kind = source_kind,
        .path = path,
        .bytes = bytes.len,
        .sha256 = std.fmt.bytesToHex(digest, .lower),
    };
}

/// Owned autodoc entry normalized from JSON or text input.
pub const AutodocEntry = struct {
    name: ?[]const u8 = null,
    path: ?[]const u8 = null,
    docs: ?[]const u8 = null,
    line: ?usize = null,
    source_family: []const u8,

    /// Frees owned optional fields.
    fn deinit(self: AutodocEntry, allocator: std.mem.Allocator) void {
        if (self.name) |value| allocator.free(value);
        if (self.path) |value| allocator.free(value);
        if (self.docs) |value| allocator.free(value);
    }
};

/// Owned autodoc ingest result plus raw evidence reference.
pub const AutodocIngestResult = struct {
    raw_reference: RawReference,
    entries: []AutodocEntry,

    /// Frees all owned autodoc entries.
    pub fn deinit(self: AutodocIngestResult, allocator: std.mem.Allocator) void {
        for (self.entries) |entry| entry.deinit(allocator);
        allocator.free(self.entries);
    }
};

/// Ingests autodoc JSON recursively or falls back to line-oriented text entries.
/// JSON is walked depth-first; objects with a name, docs, or path field are collected.
/// On JSON parse failure the input is treated as plain text and each non-empty line becomes an entry.
pub fn autodocIngest(allocator: std.mem.Allocator, source_kind: []const u8, path: ?[]const u8, bytes: []const u8, limit: usize) !AutodocIngestResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var entries: std.ArrayList(AutodocEntry) = .empty;
    errdefer {
        for (entries.items) |entry| entry.deinit(allocator);
        entries.deinit(allocator);
    }
    if (std.json.parseFromSlice(std.json.Value, allocator, bytes, .{})) |parsed| {
        defer parsed.deinit();
        try collectJsonDocEntries(allocator, parsed.value, &entries, @max(limit, 1));
    } else |_| {
        try appendTextDocEntries(allocator, &entries, bytes, @max(limit, 1));
    }
    return .{
        .raw_reference = rawReference(source_kind, path, bytes),
        .entries = try entries.toOwnedSlice(allocator),
    };
}

/// Collects autodoc entries from JSON into caller-owned storage; allocation failures are returned.
/// The walk is depth-first in document order and keeps its position on a heap
/// stack, so client-controlled nesting depth cannot exhaust the native stack.
fn collectJsonDocEntries(allocator: std.mem.Allocator, value: std.json.Value, entries: *std.ArrayList(AutodocEntry), limit: usize) !void {
    var pending: std.ArrayList(JsonDocCursor) = .empty;
    defer pending.deinit(allocator);
    try visitJsonDocValue(allocator, value, entries, limit, &pending);
    while (pending.items.len > 0) {
        if (entries.items.len >= limit) return;
        const child: ?std.json.Value = switch (pending.items[pending.items.len - 1]) {
            .object => |*fields| if (fields.next()) |field| field.value_ptr.* else null,
            .array => |*items| if (items.len > 0) item: {
                const first = items.*[0];
                items.* = items.*[1..];
                break :item first;
            } else null,
        };
        if (child) |next| {
            try visitJsonDocValue(allocator, next, entries, limit, &pending);
        } else {
            _ = pending.pop();
        }
    }
}

/// Remaining children of a JSON container that is being walked.
const JsonDocCursor = union(enum) {
    object: std.json.ObjectMap.Iterator,
    array: []const std.json.Value,
};

/// Records `value` as an entry when it looks like one and queues its children.
fn visitJsonDocValue(
    allocator: std.mem.Allocator,
    value: std.json.Value,
    entries: *std.ArrayList(AutodocEntry),
    limit: usize,
    pending: *std.ArrayList(JsonDocCursor),
) !void {
    if (entries.items.len >= limit) return;
    switch (value) {
        .object => |obj| {
            if (stringField(obj, "name") != null or stringField(obj, "docs") != null or stringField(obj, "path") != null) {
                // Each copy is owned by `entry` as soon as it exists, so a
                // later failed copy or list grow frees the earlier ones.
                var entry: AutodocEntry = .{ .source_family = "autodoc_json" };
                errdefer entry.deinit(allocator);
                if (stringField(obj, "name")) |field_value| entry.name = try allocator.dupe(u8, field_value);
                if (stringField(obj, "path")) |field_value| entry.path = try allocator.dupe(u8, field_value);
                if (stringField(obj, "docs") orelse stringField(obj, "doc")) |field_value| entry.docs = try allocator.dupe(u8, field_value);
                try entries.append(allocator, entry);
            }
            try pending.append(allocator, .{ .object = obj.iterator() });
        },
        .array => |array| try pending.append(allocator, .{ .array = array.items }),
        else => {},
    }
}

/// Appends autodoc entries found in text headings; allocation failures are returned.
fn appendTextDocEntries(allocator: std.mem.Allocator, entries: *std.ArrayList(AutodocEntry), text: []const u8, limit: usize) !void {
    // Append in deterministic order so completion and snapshot output remain stable.
    var lines = std.mem.splitScalar(u8, text, '\n');
    var line_no: usize = 1;
    while (lines.next()) |line| : (line_no += 1) {
        if (entries.items.len >= limit) break;
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) continue;
        const docs = try shortString(allocator, trimmed, 240);
        errdefer allocator.free(docs);
        try entries.append(allocator, .{
            .line = line_no,
            .docs = docs,
            .source_family = "autodoc_text",
        });
    }
}

/// Owned parse result for one fenced Zig snippet.
pub const SnippetCheck = struct {
    label: []const u8,
    parse_status: []const u8,
    ok: bool,
    parse_error_count: usize,
    confidence: []const u8 = "high",
    source_bytes: usize,

    /// Frees the owned snippet label.
    pub fn deinit(self: SnippetCheck, allocator: std.mem.Allocator) void {
        allocator.free(self.label);
    }
};

/// Owned parse-check result for examples extracted from docs.
pub const DocExampleCheckResult = struct {
    raw_reference: RawReference,
    snippets: []SnippetCheck,
    ok: bool,

    /// Frees all owned snippet checks.
    pub fn deinit(self: DocExampleCheckResult, allocator: std.mem.Allocator) void {
        for (self.snippets) |snippet| snippet.deinit(allocator);
        allocator.free(self.snippets);
    }
};

/// Parses one snippet with std.zig.Ast and reports syntax status.
/// The parse is purely syntactic; the snippet is never executed.
/// The result owns `label`; `content` is borrowed only during the call.
pub fn snippetCheck(allocator: std.mem.Allocator, label: []const u8, content: []const u8) !SnippetCheck {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const source = try allocator.dupeSentinel(u8, content, 0);
    defer allocator.free(source);
    if (syntax_nesting.scan(source).too_deep) {
        // The recursive parser would exhaust the native stack on this input,
        // so there is no parser verdict: the snippet is reported unchecked.
        return .{
            .label = try allocator.dupe(u8, label),
            .parse_status = "nesting_too_deep",
            .ok = false,
            .parse_error_count = 0,
            .confidence = "low",
            .source_bytes = content.len,
        };
    }
    var tree = try std.zig.Ast.parse(allocator, source, .{ .mode = .zig });
    defer tree.deinit(allocator);
    return .{
        .label = try allocator.dupe(u8, label),
        .parse_status = if (tree.errors.len == 0) "ok" else "syntax_errors",
        .ok = tree.errors.len == 0,
        .parse_error_count = tree.errors.len,
        .source_bytes = content.len,
    };
}

/// Extracts fenced Zig snippets and parse-checks them without executing code.
/// Only ``` zig ``` and ``` zig,no_run ``` fences are checked; other languages are skipped.
/// `ok` is true only when all extracted snippets are individually syntax-valid.
pub fn docExampleCheck(allocator: std.mem.Allocator, source_kind: []const u8, path: ?[]const u8, bytes: []const u8, limit: usize) !DocExampleCheckResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var snippets: std.ArrayList(SnippetCheck) = .empty;
    errdefer {
        for (snippets.items) |snippet| snippet.deinit(allocator);
        snippets.deinit(allocator);
    }
    try collectFencedZigSnippets(allocator, bytes, &snippets, @max(limit, 1));
    var ok = true;
    for (snippets.items) |snippet| {
        if (!snippet.ok) ok = false;
    }
    return .{
        .raw_reference = rawReference(source_kind, path, bytes),
        .snippets = try snippets.toOwnedSlice(allocator),
        .ok = ok,
    };
}

/// Collects fenced Zig snippets into owned check records; allocation failures are returned.
fn collectFencedZigSnippets(allocator: std.mem.Allocator, text: []const u8, snippets: *std.ArrayList(SnippetCheck), limit: usize) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var lines = std.mem.splitScalar(u8, text, '\n');
    var in_zig = false;
    var fence_line: usize = 0;
    var line_no: usize = 1;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);
    while (lines.next()) |line| : (line_no += 1) {
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (std.mem.startsWith(u8, trimmed, "```")) {
            if (!in_zig) {
                const lang = std.mem.trim(u8, trimmed[3..], " \t");
                in_zig = std.mem.eql(u8, lang, "zig") or std.mem.eql(u8, lang, "zig,no_run");
                if (in_zig) {
                    fence_line = line_no;
                    body.clearRetainingCapacity();
                }
            } else {
                if (snippets.items.len < limit) {
                    const label = try std.fmt.allocPrint(allocator, "fence:{d}", .{fence_line});
                    defer allocator.free(label);
                    const check = try snippetCheck(allocator, label, body.items);
                    errdefer check.deinit(allocator);
                    try snippets.append(allocator, check);
                }
                in_zig = false;
                body.clearRetainingCapacity();
            }
            continue;
        }
        if (in_zig) {
            try body.appendSlice(allocator, line);
            try body.append(allocator, '\n');
        }
    }
}

/// Shell command discovered in README-style fenced blocks.
pub const ReadmeCommand = struct {
    line: usize,
    command: []const u8,
    classification: []const u8,

    /// Frees the owned command text.
    fn deinit(self: ReadmeCommand, allocator: std.mem.Allocator) void {
        allocator.free(self.command);
    }
};

/// Owned README command extraction result.
pub const ReadmeCommandCheckResult = struct {
    raw_reference: RawReference,
    commands: []ReadmeCommand,

    /// Frees all owned commands.
    pub fn deinit(self: ReadmeCommandCheckResult, allocator: std.mem.Allocator) void {
        for (self.commands) |command| command.deinit(allocator);
        allocator.free(self.commands);
    }
};

/// Extracts README shell commands for review without running them.
/// Collects "zig …" lines from fenced shell blocks and bare "zig …" lines outside fences.
/// Commands containing "build" or "test" are classified as zig_validation_command.
pub fn readmeCommandCheck(allocator: std.mem.Allocator, source_kind: []const u8, path: ?[]const u8, bytes: []const u8, limit: usize) !ReadmeCommandCheckResult {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var commands: std.ArrayList(ReadmeCommand) = .empty;
    errdefer {
        for (commands.items) |command| command.deinit(allocator);
        commands.deinit(allocator);
    }
    var in_shell = false;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var line_no: usize = 1;
    while (lines.next()) |line| : (line_no += 1) {
        if (commands.items.len >= @max(limit, 1)) break;
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (std.mem.startsWith(u8, trimmed, "```")) {
            const lang = std.mem.trim(u8, trimmed[3..], " \t");
            if (in_shell) {
                in_shell = false;
            } else {
                in_shell = std.mem.eql(u8, lang, "sh") or std.mem.eql(u8, lang, "shell") or std.mem.eql(u8, lang, "bash") or std.mem.eql(u8, lang, "console");
            }
            continue;
        }
        if (!in_shell and !std.mem.startsWith(u8, trimmed, "zig ")) continue;
        if (!std.mem.startsWith(u8, trimmed, "zig ")) continue;
        const command = try allocator.dupe(u8, trimmed);
        errdefer allocator.free(command);
        try commands.append(allocator, .{
            .line = line_no,
            .command = command,
            .classification = if (std.mem.indexOf(u8, trimmed, "build") != null or std.mem.indexOf(u8, trimmed, "test") != null) "zig_validation_command" else "zig_command",
        });
    }
    return .{
        .raw_reference = rawReference(source_kind, path, bytes),
        .commands = try commands.toOwnedSlice(allocator),
    };
}

test "langref bundled and installed indexes handle headings anchors and snippets" {
    const allocator = std.testing.allocator;

    try std.testing.expect(!looksLikeLangref("docs/index.html", "Zig Language Reference"));
    try std.testing.expect(looksLikeLangref("langref.html", "Zig"));
    try std.testing.expect(looksLikeLangref("anything.html", "Language Reference"));
    try std.testing.expect(!looksLikeLangref("readme.html", "plain"));
    try std.testing.expectEqual(@as(usize, 5), (LangrefProbe{ .rejected_candidates = 2, .unreadable_candidates = 3 }).skippedCandidates());

    var bundled = try langrefBundled(allocator, "sentinel-terminated", 2, ReleaseContext.forVersion("0.16.0", "zig_env"), .{
        .installed_doc_available = true,
        .candidate_count = 3,
        .skipped_candidate_count = 2,
        .rejected_candidate_count = 1,
        .unreadable_candidate_count = 1,
        .parse_failure_count = 1,
        .fallback_reason = "parse_failed",
    });
    defer bundled.deinit(allocator);
    try std.testing.expectEqualStrings("bundled_curated_langref_index", bundled.metadata.strategy);
    try std.testing.expect(bundled.matches.len >= 1);
    try std.testing.expectEqualStrings("body", bundled.matches[0].match_pass);
    try std.testing.expectEqualStrings("0.16", bundled.source.version.?);
    try std.testing.expectEqualStrings("0.16.0", bundled.metadata.project_version.?);
    try std.testing.expectEqual(ReleaseMatch.exact, bundled.metadata.release_match);

    const html =
        \\<html><body>
        \\<hr>
        \\<h2></h2><p>skip docs</p>
        \\<h2 id="Pointers">Pointers</h2><p>Pointer docs &lt;data&gt;. More text.</p>
        \\<h3><a href="#Slices">Slices</a></h3><p>Slice docs after the first match.</p>
        \\<h4 name='Errors'>Errors</h4><p>No query here.</p>
        \\</body></html>
    ;
    var installed = try langrefInstalled(allocator, "/zig/doc/langref.html", html, "docs", 1, .{ .candidates_checked = 4, .rejected_candidates = 1, .unreadable_candidates = 1 }, ReleaseContext.forVersion("0.17.1", "zig_env"));
    defer installed.deinit(allocator);
    try std.testing.expectEqualStrings("installed_html_heading_scan", installed.metadata.strategy);
    try std.testing.expectEqual(@as(usize, 4), installed.metadata.heading_count);
    try std.testing.expectEqual(@as(usize, 1), installed.metadata.skipped_heading_count);
    try std.testing.expectEqual(@as(usize, 1), installed.matches.len);
    try std.testing.expectEqualStrings("Pointers", installed.matches[0].anchor);
    try std.testing.expectEqualStrings("0.17.1", installed.source.version.?);
    try std.testing.expectEqual(Release.@"0.17", installed.metadata.release);
    try std.testing.expect(std.mem.indexOf(u8, installed.matches[0].snippet.?, "<data>") != null);

    const no_hit = snippetForQuery("prefix body", "prefix body", "absent");
    try std.testing.expectEqualStrings("prefix body", no_hit);
    try std.testing.expect(attrValue("id = bad", "id") == null);
    try std.testing.expect(attrValue("id = \"ok\"", "id") != null);
    try std.testing.expect(anchorHrefFragment("href='plain'") == null);
}

test "workspace docs index query autodoc ingest and command checks cover edge cases" {
    const allocator = std.testing.allocator;
    const docs_files = [_]TextFile{
        .{ .path = "README.md", .bytes = "# Title\nNeedle in readme\n" },
        .{ .path = "docs/guide.md", .bytes = "plain guide\n" },
        .{ .path = "src/lib.zig", .bytes = "pub fn needle() void {}\n" },
        .{ .path = ".hidden.md", .bytes = "Needle hidden\n" },
        .{ .path = "zig-cache/tmp.zig", .bytes = "Needle cache\n" },
        .{ .path = "zig-out/tmp.zig", .bytes = "Needle out\n" },
    };

    var index = try docsIndex(allocator, "docs", docs_files[0..], 2, 10);
    defer index.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), index.files_scanned);
    try std.testing.expectEqualStrings("# Title", index.entries[0].first_heading.?);
    try std.testing.expect(index.entries[1].first_heading == null);

    var query = try docsQuery(allocator, "needle", "all", docs_files[0..], "autodoc needle", 1, 2);
    defer query.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), query.matches.len);
    try std.testing.expectEqualStrings("workspace_text", query.matches[0].source_family);

    var autodoc_query = try docsQuery(allocator, "autodoc", "src", docs_files[0..], "autodoc needle", 0, 4);
    defer autodoc_query.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), autodoc_query.matches.len);
    try std.testing.expectEqualStrings("inline_autodoc", autodoc_query.matches[0].path);

    try std.testing.expect(isDocsScopePath("docs", "README.md"));
    try std.testing.expect(!isDocsScopePath("docs", "src/lib.zig"));
    try std.testing.expect(isDocsScopePath("src", "src/lib.zig"));
    try std.testing.expect(isDocsScopePath("all", "docs/guide.md"));
    try std.testing.expect(!isDocsScopePath("default", ".zig-cache/file.zig"));

    var json_ingest = try autodocIngest(allocator, "autodoc_json", "autodoc.json",
        \\{"children":[{"name":"Thing","path":"src/lib.zig","doc":"Thing docs"},{"docs":"extra"}]}
    , 4);
    defer json_ingest.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), json_ingest.entries.len);
    try std.testing.expectEqualStrings("Thing", json_ingest.entries[0].name.?);
    try std.testing.expectEqualStrings("Thing docs", json_ingest.entries[0].docs.?);

    var text_ingest = try autodocIngest(allocator, "autodoc_text", null,
        \\first line
        \\
        \\second line that is deliberately long enough to be truncated by the short string helper when called directly below
    , 2);
    defer text_ingest.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), text_ingest.entries.len);
    const shortened = try shortString(allocator, "  abcdef  ", 3);
    defer allocator.free(shortened);
    try std.testing.expectEqualStrings("abc...", shortened);

    var examples = try docExampleCheck(allocator, "readme", "README.md",
        \\```zig
        \\pub fn ok() void {}
        \\```
        \\```text
        \\not zig
        \\```
        \\```zig,no_run
        \\pub fn bad( void {}
        \\```
    , 4);
    defer examples.deinit(allocator);
    try std.testing.expect(!examples.ok);
    try std.testing.expectEqual(@as(usize, 2), examples.snippets.len);

    var commands = try readmeCommandCheck(allocator, "readme", "README.md",
        \\zig version
        \\```sh
        \\zig build test
        \\echo ignored
        \\```
        \\```console
        \\zig fmt src/main.zig
        \\```
    , 3);
    defer commands.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), commands.commands.len);
    try std.testing.expectEqualStrings("zig_command", commands.commands[0].classification);
    try std.testing.expectEqualStrings("zig_validation_command", commands.commands[1].classification);
}

test "docs index domain covers parser sort and documentation edge cases" {
    const allocator = std.testing.allocator;
    const files = [_]TextFile{
        .{ .path = "same.zig", .bytes = "pub const Needle = 1;\n" },
        .{
            .path = "same.zig",
            .bytes =
            \\intro
            \\pub const Needle = 2;
            ,
        },
        .{
            .path = "mem.zig",
            .bytes =
            \\/// first doc
            \\/// second doc
            \\pub fn Allocator() void {}
            ,
        },
    };
    var search = try stdSearch(allocator, "/zig/lib/std", "Needle", files[0..], .{}, 4);
    defer search.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), search.matches[0].line);
    try std.testing.expectEqual(@as(usize, 2), search.matches[1].line);

    var docs_search = try stdSearch(allocator, "/zig/lib/std", "Allocator", files[0..], .{}, 4);
    defer docs_search.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), docs_search.matches[0].doc_comment_count);
    try std.testing.expectEqualStrings("first doc\nsecond doc", docs_search.matches[0].doc_comments);

    const html =
        \\<h2 id="Unknown">Unknown &bogus; entity</h2>
        \\<p>Text with query inside a sentence. Tail.</p>
    ;
    var installed = try langrefInstalled(allocator, "/zig/doc/langref.html", html, "query", 2, .{}, .{});
    defer installed.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), installed.matches.len);

    const lower = try asciiLowerAlloc(allocator, "One. Two query words. Three.");
    defer allocator.free(lower);
    try std.testing.expectEqualStrings(" Two query words.", snippetForQuery("One. Two query words. Three.", lower, "query"));
    try std.testing.expect(consumeEntity("&bogus;") == null);

    const commented =
        \\/// first
        \\/// second
        \\pub fn Thing() void {}
    ;
    const decl_index = std.mem.indexOf(u8, commented, "Thing").?;
    const comments = try docCommentsBefore(allocator, commented, decl_index);
    defer allocator.free(comments);
    try std.testing.expectEqualStrings("first\nsecond", comments);

    var fail_index: usize = 0;
    while (fail_index < 8) : (fail_index += 1) {
        var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer backing.deinit();
        var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
        if (docCommentsBefore(failing.allocator(), commented, decl_index)) |owned| {
            failing.allocator().free(owned);
        } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
    }
}
