//! Docs indexing domain: version-keyed builtins, stdlib source scans,
//! language-reference search (bundled fallback and installed HTML), workspace
//! docs querying, and fenced-snippet parse verification. Bundled builtin and
//! langref data is keyed by Zig release (see `builtin_catalog` and
//! `parser_toolchain.Release`), and every result carries provenance metadata
//! naming the source and version actually used.

const std = @import("std");
const builtin_catalog = @import("builtin_catalog.zig");
const parser_toolchain = @import("../zig/parser_toolchain.zig");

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

/// Completeness class for a documentation source.
/// `installed_complete` means full HTML from the local toolchain installation.
/// `partial_curated` means bundled curated data maintained inside zigars.
/// `source_scan` means heuristic extraction from raw .zig source files.
pub const Completeness = enum {
    installed_complete,
    partial_curated,
    source_scan,

    /// Returns the serialized completeness token.
    pub fn text(self: Completeness) []const u8 {
        return switch (self) {
            .installed_complete => "installed_complete",
            .partial_curated => "partial_curated",
            .source_scan => "source_scan",
        };
    }
};

/// Documentation source provenance attached to docs results.
/// All string fields are borrowed from compile-time literals or from the caller;
/// path is owned by the caller when present.
pub const Source = struct {
    id: []const u8,
    label: []const u8,
    provenance: []const u8,
    completeness: Completeness,
    /// Zig version the data belongs to: a toolchain version for local sources,
    /// the bundled release (`0.16`, `0.17`) for bundled data.
    version: ?[]const u8 = null,
    path: ?[]const u8 = null,
    /// True when the data is bundled with zigars rather than read from the toolchain.
    bundled: bool = false,
};

/// Result contract metadata describing ranking and no-result state.
/// Attached to every structured result so clients can interpret empty sets.
pub const Contract = struct {
    query: ?[]const u8 = null,
    limit: ?usize = null,
    result_count: usize,
    no_result_reason: ?[]const u8 = null,
    ranking: []const u8,
};

/// Returns metadata for the bundled builtin catalog of one Zig release.
pub fn bundledBuiltinsSource(release: Release) Source {
    return .{
        .id = "bundled_zig_builtins",
        .label = switch (release) {
            .@"0.16" => "Zig 0.16 builtin catalog bundled with zigars",
            .@"0.17" => "Zig 0.17 builtin catalog bundled with zigars",
        },
        .provenance = switch (release) {
            .@"0.16" => "zigars-bundled catalog: builtin names from Zig 0.16.0 lib/std/zig/BuiltinFn.zig, signatures and summaries curated by zigars",
            .@"0.17" => "zigars-bundled catalog: builtin names from Zig 0.17.1 lib/std/zig/BuiltinFn.zig, signatures and summaries curated by zigars",
        },
        .completeness = .partial_curated,
        .version = release.text(),
        .bundled = true,
    };
}

/// Returns metadata for builtin names read from the active toolchain's
/// std/zig/BuiltinFn.zig; `version` is its `zig env` version.
pub fn toolchainBuiltinsSource(path: []const u8, version: ?[]const u8) Source {
    return .{
        .id = "toolchain_builtin_source",
        .label = "Builtin names from the active Zig toolchain's std/zig/BuiltinFn.zig",
        .provenance = "local Zig installation std/zig/BuiltinFn.zig source scan; signatures and summaries from the zigars-bundled catalog",
        .completeness = .source_scan,
        .version = version,
        .path = path,
    };
}

/// Returns metadata for local stdlib Zig source scans.
pub fn stdlibSource(path: []const u8, version: ?[]const u8) Source {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return .{
        .id = "local_stdlib_zig_source",
        .label = "Local Zig standard-library source files",
        .provenance = "local Zig installation std_dir .zig source scan",
        .completeness = .source_scan,
        .version = version,
        .path = path,
    };
}

/// Returns metadata for an installed Zig language-reference HTML file;
/// `version` is the toolchain version it was installed with, when known.
pub fn installedLangrefSource(path: []const u8, version: ?[]const u8) Source {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return .{
        .id = "installed_langref_html",
        .label = "Installed Zig language reference HTML",
        .provenance = "local Zig installation language reference HTML",
        .completeness = .installed_complete,
        .version = version,
        .path = path,
    };
}

/// Returns metadata for the bundled language-reference fallback index of one Zig release.
pub fn bundledLangrefSource(release: Release) Source {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return .{
        .id = "bundled_langref_index",
        .label = switch (release) {
            .@"0.16" => "Bundled Zig 0.16 language-reference index",
            .@"0.17" => "Bundled Zig 0.17 language-reference index",
        },
        .provenance = "curated zigars fallback data keyed by Zig release",
        .completeness = .partial_curated,
        .version = release.text(),
        .bundled = true,
    };
}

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
fn appendStdSourceMatch(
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
fn appendStdItemMatch(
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
fn stdSourceMatchLessThan(_: void, lhs: StdSourceMatch, rhs: StdSourceMatch) bool {
    const path_order = std.mem.order(u8, lhs.path, rhs.path);
    if (path_order != .eq) return path_order == .lt;
    return lhs.line < rhs.line;
}

/// Orders std item matches by path preference, relative path, and line.
fn stdItemMatchLessThan(_: void, lhs: StdItemMatch, rhs: StdItemMatch) bool {
    if (lhs.preferred_path != rhs.preferred_path) return lhs.preferred_path;
    const path_order = std.mem.order(u8, lhs.path, rhs.path);
    if (path_order != .eq) return path_order == .lt;
    return lhs.line < rhs.line;
}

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
const MatchPass = enum { title, body };

/// Appends bundled langref matches of `release` for one ranking pass;
/// allocation failures are returned without leaking partial matches.
fn appendBundledMatches(allocator: std.mem.Allocator, matches: *std.ArrayList(LangrefMatch), lower_query: []const u8, limit: usize, release: Release, pass: MatchPass) !usize {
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
fn sectionMatches(section: Section, lower_query: []const u8, pass: MatchPass) bool {
    const title_hit = containsLowered(section.title, lower_query) or containsLowered(section.anchor, lower_query);
    return switch (pass) {
        .title => title_hit,
        .body => !title_hit and (containsLowered(section.summary, lower_query) or containsLowered(section.body, lower_query)),
    };
}

/// Performs an ASCII-insensitive containment check against lowercase query text.
fn containsLowered(haystack: []const u8, lower_query: []const u8) bool {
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
const HtmlHeading = struct {
    start: usize,
    end: usize,
    anchor: []const u8,
    title_html: []const u8,
};

/// Finds the next HTML heading and returns borrowed source slices.
fn nextHeading(html: []const u8, start_pos: usize) ?HtmlHeading {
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
fn headingAnchor(open_tag: []const u8, title_html: []const u8) ?[]const u8 {
    return attrValue(open_tag, "id") orelse
        attrValue(open_tag, "name") orelse
        attrValue(title_html, "id") orelse
        attrValue(title_html, "name") orelse
        anchorHrefFragment(title_html);
}

/// Extracts a quoted HTML attribute value from borrowed tag text.
fn attrValue(text: []const u8, name: []const u8) ?[]const u8 {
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
fn anchorHrefFragment(text: []const u8) ?[]const u8 {
    const href = attrValue(text, "href") orelse return null;
    if (href.len < 2 or href[0] != '#') return null;
    return href[1..];
}

/// Strips HTML tags into allocator-owned text; allocation failures are returned.
fn stripHtmlAlloc(allocator: std.mem.Allocator, html: []const u8) ![]u8 {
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
const Entity = struct { char: u8, len: usize };

/// Decodes a supported HTML entity prefix into one ASCII character.
fn consumeEntity(text: []const u8) ?Entity {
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
fn snippetForQuery(text: []const u8, lower_text: []const u8, lower_query: []const u8) []const u8 {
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
fn boundedSummary(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    return trimmed[0..@min(trimmed.len, 360)];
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
fn collectJsonDocEntries(allocator: std.mem.Allocator, value: std.json.Value, entries: *std.ArrayList(AutodocEntry), limit: usize) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (entries.items.len >= limit) return;
    switch (value) {
        .object => |obj| {
            if (stringField(obj, "name") != null or stringField(obj, "docs") != null or stringField(obj, "path") != null) {
                try entries.append(allocator, .{
                    .name = if (stringField(obj, "name")) |field_value| try allocator.dupe(u8, field_value) else null,
                    .path = if (stringField(obj, "path")) |field_value| try allocator.dupe(u8, field_value) else null,
                    .docs = if (stringField(obj, "docs") orelse stringField(obj, "doc")) |field_value| try allocator.dupe(u8, field_value) else null,
                    .source_family = "autodoc_json",
                });
            }
            var it = obj.iterator();
            while (it.next()) |field| try collectJsonDocEntries(allocator, field.value_ptr.*, entries, limit);
        },
        .array => |array| for (array.items) |item| try collectJsonDocEntries(allocator, item, entries, limit),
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
        try entries.append(allocator, .{
            .line = line_no,
            .docs = try shortString(allocator, trimmed, 240),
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
    var tree = try std.zig.Ast.parse(allocator, source, .{ .mode = .zig });
    defer {
        const parsed_source = tree.source;
        tree.deinit(allocator);
        allocator.free(parsed_source);
    }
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
                    try snippets.append(allocator, try snippetCheck(allocator, label, body.items));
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
        try commands.append(allocator, .{
            .line = line_no,
            .command = try allocator.dupe(u8, trimmed),
            .classification = if (std.mem.indexOf(u8, trimmed, "build") != null or std.mem.indexOf(u8, trimmed, "test") != null) "zig_validation_command" else "zig_command",
        });
    }
    return .{
        .raw_reference = rawReference(source_kind, path, bytes),
        .commands = try commands.toOwnedSlice(allocator),
    };
}

/// Reads a string field from a JSON object without taking ownership.
fn stringField(obj: std.json.ObjectMap, field: []const u8) ?[]const u8 {
    return switch (obj.get(field) orelse .null) {
        .string => |value| value,
        else => null,
    };
}

/// Extracts text from a Zig doc-comment line and ignores quadruple-slash comments.
fn docCommentText(trimmed_line: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, trimmed_line, "///")) return null;
    if (std.mem.startsWith(u8, trimmed_line, "////")) return null;
    return std.mem.trim(u8, trimmed_line[3..], " \t\r\n");
}

/// Returns the final dotted name segment after trimming whitespace.
fn lastNameSegment(name: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, name, " \t\r\n");
    if (std.mem.lastIndexOfScalar(u8, trimmed, '.')) |dot| return std.mem.trim(u8, trimmed[dot + 1 ..], " \t\r\n");
    return trimmed;
}

/// Converts a qualified std name into an owned relative stdlib path hint when possible.
fn qualifiedStdPathHint(allocator: std.mem.Allocator, name: []const u8) !?[]const u8 {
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
fn pathMatchesHint(path: []const u8, hint: []const u8) bool {
    return std.mem.eql(u8, path, hint) or std.mem.endsWith(u8, path, hint);
}

/// Borrowed declaration name and kind parsed from a source line.
const ParsedDecl = struct { name: []const u8, kind: []const u8 };

/// Returns the declaration kind for a matching declaration line.
fn declarationKind(line: []const u8, name: []const u8) ?[]const u8 {
    const decl = parseDeclaration(line) orelse return null;
    return if (std.mem.eql(u8, decl.name, name)) decl.kind else null;
}

/// Parses a declaration line into borrowed declaration name and kind slices.
fn parseDeclaration(line: []const u8) ?ParsedDecl {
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
fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// Builds an owned dotted documentation name from path and declaration name.
fn qualifiedNameForDecl(allocator: std.mem.Allocator, path: []const u8, decl_name: []const u8) ![]const u8 {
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
fn docCommentsBefore(allocator: std.mem.Allocator, text: []const u8, index: usize) ![]const u8 {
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
fn countDocCommentLines(comments: []const u8) usize {
    if (comments.len == 0) return 0;
    var count: usize = 1;
    for (comments) |c| {
        if (c == '\n') count += 1;
    }
    return count;
}

/// Returns the byte index where the containing line begins.
fn lineStart(text: []const u8, index: usize) usize {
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
fn shortString(allocator: std.mem.Allocator, input: []const u8, limit: usize) ![]const u8 {
    const trimmed = std.mem.trim(u8, input, " \t\r\n");
    if (trimmed.len <= limit) return allocator.dupe(u8, trimmed);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(allocator, trimmed[0..limit]);
    try out.appendSlice(allocator, "...");
    return out.toOwnedSlice(allocator);
}

/// Returns an allocator-owned ASCII-lowercase copy of input text.
fn asciiLowerAlloc(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, input.len);
    for (input, 0..) |c, i| out[i] = std.ascii.toLower(c);
    return out;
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
