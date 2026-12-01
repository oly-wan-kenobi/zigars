//! Tests for the release MCP tool adapter projections.
//! Pins the structured output shapes (kind, schema_version, field names) and
//! verifies that all public tool wrappers route through their port contracts.
//! Fake ports are exercised via expectation-driven doubles; verify() asserts
//! that every recorded expectation was consumed exactly once.

const std = @import("std");

const mcp_result = @import("../../../../../adapters/mcp/result.zig");
const release = @import("../../../../../adapters/mcp/tools/release.zig");
const docs_domain = @import("../../../../../domain/release/docs_index.zig");
const app_context = @import("../../../../../app/context.zig");

test "snippet check projection preserves public structured shape" {
    const allocator = std.testing.allocator;
    const fakes = @import("../../../../fakes/root.zig");
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"content":"pub fn main() void {\n}\n"}
    , .{});
    defer parsed.deinit();

    var workspace = fakes.FakeWorkspaceStore.init(allocator);
    defer workspace.deinit();
    var toolchain = fakes.FakeToolchainEnv.init(allocator);
    defer toolchain.deinit();
    var scanner = fakes.FakeDocsScanner.init(allocator);
    defer scanner.deinit();
    // A project on the other minor release than the in-process parser.
    var version: fakes.FakeToolchainVersion = .{ .parser_version = "0.17.1", .version = "0.16.0" };
    const context = app_context.ReleaseDocsContext{
        .workspace = .{ .root = "/workspace" },
        .tool_paths = .{},
        .timeouts = .{},
        .workspace_store = workspace.port(),
        .toolchain_env = toolchain.port(),
        .docs_scanner = scanner.port(),
        .toolchain_version = version.port(),
    };

    const result = try release.zigSnippetCheck(allocator, context, parsed.value);
    defer mcp_result.deinitToolResult(allocator, result);

    const obj = result.structuredContent.?.object;
    try std.testing.expectEqualStrings("zig_snippet_check", obj.get("kind").?.string);
    try std.testing.expectEqual(@as(i64, 1), obj.get("schema_version").?.integer);
    const snippet = obj.get("snippet").?.object;
    try std.testing.expectEqualStrings("ok", snippet.get("parse_status").?.string);
    try std.testing.expect(snippet.get("ok").?.bool);
    try std.testing.expectEqual(@as(i64, 0), snippet.get("parse_error_count").?.integer);

    // Snippet checks are pure analysis: cache-only version lookup, no
    // cross-check, but a release mismatch still lowers confidence.
    try std.testing.expectEqual(@as(usize, 0), version.probe_calls);
    try std.testing.expectEqual(@as(usize, 1), version.cached_only_calls);
    try std.testing.expect(obj.get("toolchain_mismatch").?.bool);
    try std.testing.expectEqualStrings("0.17.1", obj.get("toolchain").?.object.get("parser_zig_version").?.string);
    try std.testing.expectEqualStrings("medium", obj.get("confidence").?.string);
    const crosscheck = obj.get("syntax_crosscheck").?.object;
    try std.testing.expect(!crosscheck.get("ran").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, crosscheck.get("reason").?.string, "parsed in memory") != null);
}

test "autodoc ingest projection renders hash as JSON-safe hex" {
    const allocator = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"content":"{\"name\":\"FixtureSymbol\",\"docs\":\"FixtureSymbol docs\"}","limit":5}
    , .{});
    defer parsed.deinit();

    const result = try release.zigAutodocIngest(allocator, undefined, parsed.value);
    defer mcp_result.deinitToolResult(allocator, result);

    const text = result.content[0].text.text;
    const parsed_text = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
    defer parsed_text.deinit();
    const raw_reference = parsed_text.value.object.get("raw_reference").?.object;
    try std.testing.expectEqual(@as(usize, 64), raw_reference.get("sha256").?.string.len);
    try std.testing.expectEqualStrings("inline_content", raw_reference.get("source_kind").?.string);
    try std.testing.expectEqual(@as(i64, 1), parsed_text.value.object.get("entry_count").?.integer);
}

test "release docs adapters exercise public wrappers through ports" {
    const allocator = std.testing.allocator;
    const fakes = @import("../../../../fakes/root.zig");

    var workspace = fakes.FakeWorkspaceStore.init(allocator);
    defer workspace.deinit();
    var toolchain = fakes.FakeToolchainEnv.init(allocator);
    defer toolchain.deinit();
    var scanner = fakes.FakeDocsScanner.init(allocator);
    defer scanner.deinit();

    const context = app_context.ReleaseDocsContext{
        .workspace = .{ .root = "/workspace" },
        .tool_paths = .{},
        .timeouts = .{},
        .workspace_store = workspace.port(),
        .toolchain_env = toolchain.port(),
        .docs_scanner = scanner.port(),
    };

    try expectNoBuiltinEnv(&toolchain);
    const builtin_list = try release.zigBuiltinList(allocator, context, null);
    defer mcp_result.deinitToolResult(allocator, builtin_list);
    try expectStructuredKind(builtin_list, "zig_builtin_list");
    try std.testing.expect(std.mem.indexOf(u8, builtin_list.structuredContent.?.object.get("text").?.string, "@import") != null);

    var builtin_list_json_args = std.json.ObjectMap.empty;
    defer builtin_list_json_args.deinit(allocator);
    try builtin_list_json_args.put(allocator, "output_format", .{ .string = "json" });
    try expectNoBuiltinEnv(&toolchain);
    const builtin_list_json = try release.zigBuiltinList(allocator, context, .{ .object = builtin_list_json_args });
    defer mcp_result.deinitToolResult(allocator, builtin_list_json);
    try std.testing.expect(builtin_list_json.structuredContent.?.object.get("builtins").?.array.items.len > 0);

    var builtin_args = std.json.ObjectMap.empty;
    defer builtin_args.deinit(allocator);
    try builtin_args.put(allocator, "query", .{ .string = "@import" });
    try builtin_args.put(allocator, "limit", .{ .integer = 2 });
    try expectNoBuiltinEnv(&toolchain);
    const builtin_doc = try release.zigBuiltinDoc(allocator, context, .{ .object = builtin_args });
    defer mcp_result.deinitToolResult(allocator, builtin_doc);
    try expectStructuredKind(builtin_doc, "zig_builtin_doc");

    var builtin_json_args = std.json.ObjectMap.empty;
    defer builtin_json_args.deinit(allocator);
    try builtin_json_args.put(allocator, "query", .{ .string = "missing_builtin" });
    try builtin_json_args.put(allocator, "output_format", .{ .string = "json" });
    try expectNoBuiltinEnv(&toolchain);
    const builtin_doc_json = try release.zigBuiltinDoc(allocator, context, .{ .object = builtin_json_args });
    defer mcp_result.deinitToolResult(allocator, builtin_doc_json);
    try std.testing.expectEqualStrings("no_builtin_match", builtin_doc_json.structuredContent.?.object.get("no_result_reason").?.string);

    const std_source =
        \\/// Allocator docs
        \\pub fn Allocator() void {}
        \\pub const alpha_value = 1;
        \\
    ;
    var std_search_args = std.json.ObjectMap.empty;
    defer std_search_args.deinit(allocator);
    try std_search_args.put(allocator, "query", .{ .string = "Allocator" });
    try std_search_args.put(allocator, "limit", .{ .integer = 3 });
    try expectStdScan(&toolchain, &scanner, "release_docs.std_search", std_source);
    const std_search = try release.zigStdSearch(allocator, context, .{ .object = std_search_args });
    defer mcp_result.deinitToolResult(allocator, std_search);
    try expectStructuredKind(std_search, "zig_std_search");
    try std.testing.expect(std.mem.indexOf(u8, std_search.structuredContent.?.object.get("text").?.string, "Allocator") != null);

    var std_search_json_args = std.json.ObjectMap.empty;
    defer std_search_json_args.deinit(allocator);
    try std_search_json_args.put(allocator, "query", .{ .string = "nope" });
    try std_search_json_args.put(allocator, "output_format", .{ .string = "json" });
    try expectStdScan(&toolchain, &scanner, "release_docs.std_search", std_source);
    const std_search_json = try release.zigStdSearch(allocator, context, .{ .object = std_search_json_args });
    defer mcp_result.deinitToolResult(allocator, std_search_json);
    try std.testing.expectEqualStrings("no_std_source_match", std_search_json.structuredContent.?.object.get("no_result_reason").?.string);

    var std_item_args = std.json.ObjectMap.empty;
    defer std_item_args.deinit(allocator);
    try std_item_args.put(allocator, "name", .{ .string = "std.mem.Allocator" });
    try expectStdScan(&toolchain, &scanner, "release_docs.std_item", std_source);
    const std_item = try release.zigStdItem(allocator, context, .{ .object = std_item_args });
    defer mcp_result.deinitToolResult(allocator, std_item);
    try expectStructuredKind(std_item, "zig_std_item");

    var std_item_json_args = std.json.ObjectMap.empty;
    defer std_item_json_args.deinit(allocator);
    try std_item_json_args.put(allocator, "name", .{ .string = "std.mem.Allocator" });
    try std_item_json_args.put(allocator, "output_format", .{ .string = "json" });
    try expectStdScan(&toolchain, &scanner, "release_docs.std_item", std_source);
    const std_item_json = try release.zigStdItem(allocator, context, .{ .object = std_item_json_args });
    defer mcp_result.deinitToolResult(allocator, std_item_json);
    try std.testing.expectEqualStrings("Allocator", std_item_json.structuredContent.?.object.get("decl_name").?.string);

    var signature_args = std.json.ObjectMap.empty;
    defer signature_args.deinit(allocator);
    try signature_args.put(allocator, "name", .{ .string = "std.mem.Allocator" });
    try signature_args.put(allocator, "mode", .{ .string = "signature" });
    try expectStdScan(&toolchain, &scanner, "release_docs.std_item", std_source);
    const signature = try release.zigStdItem(allocator, context, .{ .object = signature_args });
    defer mcp_result.deinitToolResult(allocator, signature);
    try expectStructuredKind(signature, "zig_std_item");
    try std.testing.expectEqualStrings("signature", signature.structuredContent.?.object.get("mode").?.string);
    try std.testing.expect(signature.structuredContent.?.object.get("source").? == .object);

    const langref_probe = "Zig Language Reference";
    const langref_html =
        \\<html><body><h2 id="Pointers">Pointers</h2><p>Pointer docs are local.</p></body></html>
    ;
    var langref_args = std.json.ObjectMap.empty;
    defer langref_args.deinit(allocator);
    try langref_args.put(allocator, "query", .{ .string = "Pointer" });
    try expectLangref(&toolchain, &scanner, langref_probe, langref_html);
    const langref = try release.zigLangRefSearch(allocator, context, .{ .object = langref_args });
    defer mcp_result.deinitToolResult(allocator, langref);
    try expectStructuredKind(langref, "zig_lang_ref_search");

    var langref_json_args = std.json.ObjectMap.empty;
    defer langref_json_args.deinit(allocator);
    try langref_json_args.put(allocator, "query", .{ .string = "Pointer" });
    try langref_json_args.put(allocator, "output_format", .{ .string = "json" });
    try expectLangref(&toolchain, &scanner, langref_probe, langref_html);
    const langref_json = try release.zigLangRefSearch(allocator, context, .{ .object = langref_json_args });
    defer mcp_result.deinitToolResult(allocator, langref_json);
    try std.testing.expectEqualStrings("installed_html_heading_scan", langref_json.structuredContent.?.object.get("index_metadata").?.object.get("index_strategy").?.string);

    var langref_item_args = std.json.ObjectMap.empty;
    defer langref_item_args.deinit(allocator);
    try langref_item_args.put(allocator, "query", .{ .string = "Pointer" });
    try langref_item_args.put(allocator, "mode", .{ .string = "item" });
    try expectLangref(&toolchain, &scanner, langref_probe, langref_html);
    const langref_item = try release.zigLangRefSearch(allocator, context, .{ .object = langref_item_args });
    defer mcp_result.deinitToolResult(allocator, langref_item);
    try expectStructuredKind(langref_item, "zig_lang_ref_search");
    try std.testing.expectEqualStrings("item", langref_item.structuredContent.?.object.get("mode").?.string);
    try std.testing.expect(langref_item.structuredContent.?.object.get("item").? == .object);

    var index_args = std.json.ObjectMap.empty;
    defer index_args.deinit(allocator);
    try index_args.put(allocator, "scope", .{ .string = "docs" });
    try scanner.expectWorkspaceScan(.{ .max_files = docs_domain.default_path_scan_limit, .provenance = "release_docs.workspace_docs_scan" }, &.{ "README.md", "docs/guide.md" });
    try workspace.expectRead(.{ .path = "README.md", .max_bytes = docs_domain.std_source_read_limit, .provenance = "release_docs.workspace_docs_read" }, "# Title\nNeedle\n");
    try workspace.expectRead(.{ .path = "docs/guide.md", .max_bytes = docs_domain.std_source_read_limit, .provenance = "release_docs.workspace_docs_read" }, "Guide body\n");
    const docs_index = try release.zigDocsIndexBuild(allocator, context, .{ .object = index_args });
    defer mcp_result.deinitToolResult(allocator, docs_index);
    try expectStructuredKind(docs_index, "zig_docs_index_build");

    var docs_query_args = std.json.ObjectMap.empty;
    defer docs_query_args.deinit(allocator);
    try docs_query_args.put(allocator, "query", .{ .string = "Needle" });
    try docs_query_args.put(allocator, "scope", .{ .string = "docs" });
    try scanner.expectWorkspaceScan(.{ .max_files = docs_domain.default_path_scan_limit, .provenance = "release_docs.workspace_docs_scan" }, &.{"README.md"});
    try workspace.expectRead(.{ .path = "README.md", .max_bytes = docs_domain.std_source_read_limit, .provenance = "release_docs.workspace_docs_read" }, "Needle docs\n");
    const docs_query = try release.zigDocsQuery(allocator, context, .{ .object = docs_query_args });
    defer mcp_result.deinitToolResult(allocator, docs_query);
    try expectStructuredKind(docs_query, "zig_docs_query");

    var project_query_args = std.json.ObjectMap.empty;
    defer project_query_args.deinit(allocator);
    try project_query_args.put(allocator, "query", .{ .string = "Autodoc" });
    try project_query_args.put(allocator, "scope", .{ .string = "docs" });
    try project_query_args.put(allocator, "autodoc", .{ .string = "Autodoc match" });
    try scanner.expectWorkspaceScan(.{ .max_files = docs_domain.default_path_scan_limit, .provenance = "release_docs.workspace_docs_scan" }, &.{"README.md"});
    try workspace.expectRead(.{ .path = "README.md", .max_bytes = docs_domain.std_source_read_limit, .provenance = "release_docs.workspace_docs_read" }, "No match\n");
    const project_query = try release.zigDocsQuery(allocator, context, .{ .object = project_query_args });
    defer mcp_result.deinitToolResult(allocator, project_query);
    try expectStructuredKind(project_query, "zig_docs_query");

    var autodoc_args = std.json.ObjectMap.empty;
    defer autodoc_args.deinit(allocator);
    try autodoc_args.put(allocator, "content", .{ .string = "{\"name\":\"Thing\",\"doc\":\"Docs\"}" });
    const autodoc = try release.zigAutodocIngest(allocator, context, .{ .object = autodoc_args });
    defer mcp_result.deinitToolResult(allocator, autodoc);
    try expectStructuredKind(autodoc, "zig_autodoc_ingest");

    var example_args = std.json.ObjectMap.empty;
    defer example_args.deinit(allocator);
    try example_args.put(allocator, "content", .{ .string = "```zig\npub fn ok() void {}\n```\n" });
    const examples = try release.zigDocExampleCheck(allocator, context, .{ .object = example_args });
    defer mcp_result.deinitToolResult(allocator, examples);
    try expectStructuredKind(examples, "zig_doc_example_check");

    var readme_args = std.json.ObjectMap.empty;
    defer readme_args.deinit(allocator);
    try readme_args.put(allocator, "content", .{ .string = "zig build test\n" });
    const readme = try release.zigReadmeCommandCheck(allocator, context, .{ .object = readme_args });
    defer mcp_result.deinitToolResult(allocator, readme);
    try expectStructuredKind(readme, "zig_readme_command_check");

    const missing_builtin = try release.zigBuiltinDoc(allocator, context, null);
    defer mcp_result.deinitToolResult(allocator, missing_builtin);
    try std.testing.expect(missing_builtin.is_error);

    try workspace.verify();
    try toolchain.verify();
    try scanner.verify();
}

/// Asserts that result carries a structuredContent object with the given kind string.
fn expectStructuredKind(result: anytype, kind: []const u8) !void {
    try std.testing.expect(result.structuredContent != null);
    try std.testing.expectEqualStrings(kind, result.structuredContent.?.object.get("kind").?.string);
}

/// Registers expectations that the toolchain env lacks both version and std_dir keys.
/// Simulates an environment where the Zig toolchain is not installed on disk.
fn expectNoBuiltinEnv(toolchain: anytype) !void {
    try toolchain.expectGetError(.{ .key = "version", .provenance = "release_docs.builtin_version" }, error.FileNotFound);
    try toolchain.expectGetError(.{ .key = "std_dir", .provenance = "release_docs.builtin_source" }, error.FileNotFound);
}

/// Registers expectations that the scanner reads one std source file at the given provenance tag.
/// The fake scanner returns source as the file contents for the single discovered mem.zig entry.
fn expectStdScan(toolchain: anytype, scanner: anytype, provenance: []const u8, source: []const u8) !void {
    try toolchain.expectGet(.{ .key = "std_dir", .provenance = provenance }, "/zig/lib/std");
    try scanner.expectAbsoluteScan(.{ .root = "/zig/lib/std", .max_files = docs_domain.default_path_scan_limit, .provenance = "release_docs.std_scan" }, &.{"mem.zig"});
    try scanner.expectRead(.{ .path = "/zig/lib/std/mem.zig", .max_bytes = docs_domain.std_source_read_limit, .provenance = "release_docs.std_read" }, source);
}

/// Registers expectations for a langref probe read followed by the full HTML read.
/// probe is returned for the short probe pass; html is returned for the full scan.
fn expectLangref(toolchain: anytype, scanner: anytype, probe: []const u8, html: []const u8) !void {
    try toolchain.expectGet(.{ .key = "lib_dir", .provenance = "release_docs.langref" }, "/zig/lib");
    try scanner.expectRead(.{ .path = "/zig/lib/doc/langref.html", .max_bytes = docs_domain.langref_probe_read_limit, .provenance = "release_docs.langref_probe" }, probe);
    try scanner.expectRead(.{ .path = "/zig/lib/doc/langref.html", .max_bytes = docs_domain.langref_html_read_limit, .provenance = "release_docs.langref_read" }, html);
}

test "builtin tools report the selected Zig release and release-aware entries" {
    const allocator = std.testing.allocator;
    const fakes = @import("../../../../fakes/root.zig");

    var workspace = fakes.FakeWorkspaceStore.init(allocator);
    defer workspace.deinit();
    var toolchain = fakes.FakeToolchainEnv.init(allocator);
    defer toolchain.deinit();
    var scanner = fakes.FakeDocsScanner.init(allocator);
    defer scanner.deinit();
    const context = app_context.ReleaseDocsContext{
        .workspace = .{ .root = "/workspace" },
        .tool_paths = .{},
        .timeouts = .{},
        .workspace_store = workspace.port(),
        .toolchain_env = toolchain.port(),
        .docs_scanner = scanner.port(),
    };

    // Zig 0.17 toolchain with a readable BuiltinFn.zig: names come from the toolchain.
    try toolchain.expectGet(.{ .key = "version", .provenance = "release_docs.builtin_version" }, "0.17.1");
    try toolchain.expectGet(.{ .key = "std_dir", .provenance = "release_docs.builtin_source" }, "/zig/lib/std");
    try scanner.expectRead(.{ .path = "/zig/lib/std/zig/BuiltinFn.zig", .max_bytes = docs_domain.std_source_read_limit, .provenance = "release_docs.builtin_source" },
        \\pub const list = list: { break :list .{
        \\    .{ "@backingInt", .{} }, .{ "@intFromEnum", .{} }, .{ "@import", .{} },
        \\}); };
    );
    var list_args = std.json.ObjectMap.empty;
    defer list_args.deinit(allocator);
    try list_args.put(allocator, "output_format", .{ .string = "json" });
    const list = try release.zigBuiltinList(allocator, context, .{ .object = list_args });
    defer mcp_result.deinitToolResult(allocator, list);
    const list_obj = list.structuredContent.?.object;
    try std.testing.expectEqualStrings("toolchain_builtin_source", list_obj.get("source").?.object.get("id").?.string);
    try std.testing.expectEqualStrings("0.17.1", list_obj.get("source").?.object.get("version").?.string);
    try std.testing.expectEqualStrings("available", list_obj.get("source").?.object.get("version_status").?.string);
    const metadata = list_obj.get("index_metadata").?.object;
    try std.testing.expectEqualStrings("0.17", metadata.get("selected_release").?.string);
    try std.testing.expectEqualStrings("exact", metadata.get("release_match").?.string);
    try std.testing.expectEqualStrings("zig_env", metadata.get("project_version_source").?.string);
    try std.testing.expectEqual(@as(i64, 3), list_obj.get("count").?.integer);
    const backing = list_obj.get("builtins").?.array.items[0].object;
    try std.testing.expectEqualStrings("@backingInt", backing.get("name").?.string);
    try std.testing.expectEqualStrings("@intFromEnum", backing.get("previous_name").?.string);
    try std.testing.expectEqualStrings("0.17", backing.get("introduced_in").?.string);
    const deprecated = list_obj.get("builtins").?.array.items[2].object;
    try std.testing.expectEqualStrings("@intFromEnum", deprecated.get("name").?.string);
    try std.testing.expectEqualStrings("deprecated_alias", deprecated.get("status").?.string);
    try std.testing.expectEqualStrings("@backingInt", deprecated.get("replacement").?.string);

    // Zig 0.16 toolchain without std_dir: the bundled 0.16 catalog, which lacks @backingInt.
    try toolchain.expectGet(.{ .key = "version", .provenance = "release_docs.builtin_version" }, "0.16.0");
    try toolchain.expectGetError(.{ .key = "std_dir", .provenance = "release_docs.builtin_source" }, error.FileNotFound);
    var doc_args = std.json.ObjectMap.empty;
    defer doc_args.deinit(allocator);
    try doc_args.put(allocator, "query", .{ .string = "backingInt" });
    try doc_args.put(allocator, "output_format", .{ .string = "json" });
    const doc = try release.zigBuiltinDoc(allocator, context, .{ .object = doc_args });
    defer mcp_result.deinitToolResult(allocator, doc);
    const doc_obj = doc.structuredContent.?.object;
    try std.testing.expectEqualStrings("builtin_not_in_selected_release", doc_obj.get("no_result_reason").?.string);
    try std.testing.expectEqualStrings("bundled_zig_builtins", doc_obj.get("source").?.object.get("id").?.string);
    try std.testing.expectEqualStrings("0.16", doc_obj.get("source").?.object.get("version").?.string);
    try std.testing.expectEqualStrings("bundled", doc_obj.get("source").?.object.get("version_status").?.string);
    try std.testing.expectEqualStrings("@backingInt", doc_obj.get("other_release_matches").?.array.items[0].object.get("name").?.string);

    // Text output names the release and the other-release hint.
    try toolchain.expectGet(.{ .key = "version", .provenance = "release_docs.builtin_version" }, "0.16.0");
    try toolchain.expectGetError(.{ .key = "std_dir", .provenance = "release_docs.builtin_source" }, error.FileNotFound);
    var text_args = std.json.ObjectMap.empty;
    defer text_args.deinit(allocator);
    try text_args.put(allocator, "query", .{ .string = "backingInt" });
    const text = try release.zigBuiltinDoc(allocator, context, .{ .object = text_args });
    defer mcp_result.deinitToolResult(allocator, text);
    const body = text.structuredContent.?.object.get("text").?.string;
    try std.testing.expect(std.mem.indexOf(u8, body, "Selected Zig release: 0.16 (exact)") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "`@backingInt` exists in Zig 0.17.") != null);

    try toolchain.verify();
    try scanner.verify();
}
