//! Tool definitions for the `docs` group: offline Zig builtin, stdlib, and
//! language-reference lookups. All tools are read-only, pure-analysis, and
//! require no network or optional backend — results carry explicit
//! source/completeness metadata so callers know the data's fidelity.
//!
//! They start no process. The toolchain's `lib_dir`, `std_dir`, and `version`
//! come from the `zig env` snapshot the server takes at startup (re-taken
//! after a command when the configured Zig changed; see
//! src/infra/toolchain/env.zig). Without a snapshot for the current Zig, the
//! builtin tools fall back to the bundled catalog and the stdlib and langref
//! tools report the toolchain as unavailable.
const types = @import("../types.zig");

const schema = types.schema;
const schemaWithHints = types.schemaWithHints;
const tool = types.tool;
const fieldHint = types.fieldHint;

/// Shared plan string for every tool in this module: signals to the planner
/// that no network, ZLS session, optional backend, or process is involved.
const docs_plan = "Offline docs lookup; no network, ZLS, or optional backend. Starts no process: toolchain paths come from the `zig env` snapshot taken at server start.";

/// Shared enum hint: every docs lookup returns a text summary by default, or the
/// full structured JSON payload (source/completeness/ranking metadata) when
/// `output_format=json`. This replaces the former `*_json` twin tools.
const output_format_hint = fieldHint("output_format", .{ .description = "Result format: \"text\" summary (default) or structured \"json\" payload with source, completeness, and ranking metadata.", .default_string = "text", .enum_values = &.{ "text", "json" } });

/// List the Zig builtins of the project toolchain (installed names or the bundled release catalog).
pub const zig_builtin_list = tool(.{ .title = "List Builtins", .description = "List the Zig builtins of the project toolchain: names from the installed std/zig/BuiltinFn.zig when readable, else the bundled catalog of the project Zig release (0.16 or 0.17), with curated signatures, renames, and deprecations. Set output_format=json for source, release selection, drift, count, and ranking metadata.", .input_schema = schemaWithHints(&.{.{ "output_format", "string", false }}, &.{output_format_hint}), .read_only = true, .group = .docs, .plan = .{ .pure_analysis = docs_plan } });
/// Search the Zig builtins of the project toolchain by name, with release-aware renames.
pub const zig_builtin_doc = tool(.{ .title = "Builtin Docs", .description = "Search the Zig builtins of the project toolchain (installed BuiltinFn.zig names or the bundled 0.16/0.17 catalog) by name; reports renames such as @intFromEnum to @backingInt and builtins that exist only in another Zig release. Set output_format=json for source, release selection, query, limit, result-count, no-result, and ranking metadata.", .input_schema = schemaWithHints(&.{ .{ "query", "string", true }, .{ "limit", "integer", false }, .{ "output_format", "string", false } }, &.{
    output_format_hint,
    types.fieldHint("query", .{ .description = "Builtin function name, with or without the @ prefix (for example @memcpy)." }),
}), .read_only = true, .group = .docs, .plan = .{ .pure_analysis = docs_plan } });
/// Search local Zig stdlib .zig source files; results note that this is source scanning, not rendered stdlib docs.
pub const zig_std_search = tool(.{ .title = "Search Standard Library", .description = "Search local Zig stdlib .zig source files; this is source scanning, not rendered stdlib documentation. Set output_format=json for source-scan provenance, query, limit, result-count, no-result, and ranking metadata.", .input_schema = schemaWithHints(&.{ .{ "query", "string", true }, .{ "limit", "integer", false }, .{ "output_format", "string", false } }, &.{
    output_format_hint,
    types.fieldHint("query", .{ .description = "Standard library declaration name or substring, such as ArrayList or mem.eql." }),
}), .read_only = true, .group = .docs, .plan = .{ .pure_analysis = docs_plan } });
/// Look up exact Zig stdlib declaration-name matches in local .zig source
/// (mode=matches), or the first match as a signature evidence envelope
/// (mode=signature); not rendered stdlib documentation.
pub const zig_std_item = tool(.{
    .title = "Standard Library Item",
    .description = "Look up exact Zig stdlib declaration-name matches in local .zig source; not rendered stdlib documentation. mode=matches (default) lists the matches (set output_format=json for source-scan provenance, query, limit, result-count, no-result, and ranking metadata); mode=signature returns the first match's signature in a structured evidence envelope with confidence and limitations.",
    .input_schema = schemaWithHints(&.{ .{ "name", "string", true }, .{ "mode", "string", false }, .{ "limit", "integer", false }, .{ "output_format", "string", false } }, &.{
        fieldHint("mode", .{ .description = "Lookup: \"matches\" (default) declaration-name matches; \"signature\" the first match's signature with evidence and limitations (always JSON).", .default_string = "matches", .enum_values = &.{ "matches", "signature" } }),
        output_format_hint,
        types.fieldHint("name", .{ .description = "Fully qualified standard library declaration, such as std.ArrayList or std.mem.eql." }),
    }),
    .read_only = true,
    .group = .docs,
    .plan = .{ .pure_analysis = docs_plan },
});
/// Search installed langref HTML or the bundled langref of the project Zig
/// release (mode=search), or return the matches as a language-reference item
/// evidence envelope (mode=item).
pub const zig_lang_ref_search = tool(.{
    .title = "Search Language Reference",
    .description = "Search the installed langref HTML (including a release archive doc/langref.html) or the bundled partial langref of the project Zig release (0.16 or 0.17). mode=search (default) returns text with source, version, and completeness metadata (set output_format=json for source, release selection, query, limit, result-count, no-result, and ranking metadata); mode=item returns the best language-reference matches under `item` in a structured evidence envelope with confidence and limitations.",
    .input_schema = schemaWithHints(&.{ .{ "query", "string", true }, .{ "mode", "string", false }, .{ "limit", "integer", false }, .{ "output_format", "string", false } }, &.{
        fieldHint("mode", .{ .description = "Lookup: \"search\" (default) ranked langref search; \"item\" language-reference item evidence envelope (always JSON, fewer matches by default).", .default_string = "search", .enum_values = &.{ "search", "item" } }),
        output_format_hint,
        types.fieldHint("query", .{ .description = "Language reference topic or keyword, such as comptime or error union." }),
    }),
    .read_only = true,
    .group = .docs,
    .plan = .{ .pure_analysis = docs_plan },
});
