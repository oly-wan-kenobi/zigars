//! Provenance of docs indexing results: the completeness classes, the
//! `Source` and `Contract` metadata every result carries, and constructors
//! for the bundled, toolchain, stdlib, and installed sources.
//! Leaf layer: it never imports the other docs_index modules.
const parser_toolchain = @import("../../zig/parser_toolchain.zig");

/// A bundled Zig release (`0.16`, `0.17`).
const Release = parser_toolchain.Release;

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
