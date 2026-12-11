//! Pins semantic_index behavior: parser-backed index build with heuristic fallback,
//! zlint --print-ast reference confirmation that upgrades match confidence, cache
//! signature reuse, apply-gated export writes, and fusion consensus across sources.
const std = @import("std");

const app_context = @import("../../context.zig");
const ports = @import("../../ports.zig");
const semantic_index = @import("semantic_index.zig");
const fakes = @import("../../../testing/fakes/root.zig");

test "zlint ast confirms call references from prefixed output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ast =
        \\Printing AST for main.zig
        \\{"symbols":[{"name":"helper","references":[{"flags":["call"]}]},{"name":"other","references":[]}]}
    ;
    try std.testing.expect(try semantic_index.zlintAstSymbolHasReference(arena.allocator(), ast, "helper", false));
    try std.testing.expect(try semantic_index.zlintAstSymbolHasReference(arena.allocator(), ast, "helper", true));
    try std.testing.expect(!try semantic_index.zlintAstSymbolHasReference(arena.allocator(), ast, "other", false));
    try std.testing.expect(!try semantic_index.zlintAstSymbolHasReference(arena.allocator(), ast, "missing", false));
    try std.testing.expect(!try semantic_index.zlintAstSymbolHasReference(arena.allocator(),
        \\{"symbols":[{"name":"helper","references":[{"flags":[1,"read"]}]}]}
    , "helper", true));
}

/// Returns a typed context backed by this fixture or runtime state.
fn testContext(
    store_fake: *fakes.FakeWorkspaceStore,
    scanner_fake: *fakes.FakeWorkspaceScanner,
    command_fake: ?*fakes.FakeCommandRunner,
) app_context.StaticAnalysisContext {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return .{
        .workspace = .{ .root = "/workspace", .cache_root = "/workspace/.zigars-cache" },
        .tool_paths = .{ .zlint = "zlint-bin" },
        .timeouts = .{ .command_ms = 1000 },
        .command_runner = if (command_fake) |fake| fake.port() else null,
        .workspace_store = store_fake.port(),
        .workspace_scanner = scanner_fake.port(),
    };
}

test "semantic index builds declarations imports and tests through static ports" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var store_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer store_fake.deinit();
    var scanner_fake = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner_fake.deinit();

    try scanner_fake.expectScan(.{ .max_files = 10, .provenance = "static_analysis.semantic_index" }, &.{"src/main.zig"});
    try store_fake.expectRead(.{ .path = "src/main.zig", .max_bytes = semantic_index.default_source_read_limit, .provenance = "static_analysis.semantic_index" },
        \\const std = @import("std");
        \\pub fn main() void {}
        \\test "main" {}
    );

    const value = try semantic_index.semanticIndexValue(arena.allocator(), testContext(&store_fake, &scanner_fake, null), 10, "zig_semantic_index_build");

    try std.testing.expectEqualStrings("zigars.semantic_index", value.object.get("format").?.string);
    try std.testing.expectEqual(@as(i64, 1), value.object.get("file_count").?.integer);
    try std.testing.expect(value.object.get("declaration_count").?.integer >= 1);
    try std.testing.expectEqual(@as(i64, 1), value.object.get("import_count").?.integer);
    try std.testing.expectEqual(@as(i64, 1), value.object.get("test_count").?.integer);
    try scanner_fake.verify();
    try store_fake.verify();
}

test "semantic references use workspace scan and zlint AST confirmation when available" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var store_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer store_fake.deinit();
    var scanner_fake = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner_fake.deinit();
    var command_fake = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command_fake.deinit();

    try scanner_fake.expectScan(.{ .max_files = null, .provenance = "static_analysis.semantic_refs" }, &.{"src/main.zig"});
    try store_fake.expectRead(.{ .path = "src/main.zig", .max_bytes = semantic_index.default_source_read_limit, .provenance = "static_analysis.semantic_refs" },
        \\fn helper() void {}
        \\pub fn main() void {
        \\    helper();
        \\}
    );
    try store_fake.expectResolve(.{ .path = "src/main.zig", .provenance = "static_analysis.zlint_ast" }, "/workspace/src/main.zig");
    try command_fake.expectRun(.{
        .argv = &.{ "zlint-bin", "--print-ast", "/workspace/src/main.zig" },
        .cwd = "/workspace",
        .timeout_ms = 250,
        .provenance = "static_analysis.zlint_ast",
    }, .{
        .stdout = "{\"symbols\":[{\"name\":\"helper\",\"references\":[{\"flags\":[\"call\"]}]}]}",
    });

    const value = try semantic_index.sourceRefs(arena.allocator(), testContext(&store_fake, &scanner_fake, &command_fake), .{
        .symbol = "helper",
        .calls_only = true,
        .limit = 10,
        .timeout_ms = 250,
    });

    const callers = value.object.get("callers").?.array.items;
    try std.testing.expectEqual(@as(i64, 1), value.object.get("count").?.integer);
    try std.testing.expectEqualStrings("zlint", callers[0].object.get("source").?.string);
    try std.testing.expect(callers[0].object.get("semantic_confirmed").?.bool);
    try std.testing.expectEqual(@as(i64, 1), value.object.get("zlint_ast_files").?.integer);
    try scanner_fake.verify();
    try store_fake.verify();
    try command_fake.verify();
}

test "semantic index records skipped reads and heuristic declarations for partial parses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var store_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer store_fake.deinit();
    var scanner_fake = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner_fake.deinit();

    try scanner_fake.expectScan(.{ .max_files = 5, .provenance = "static_analysis.semantic_index" }, &.{ "src/missing.zig", "src/broken.zig" });
    try store_fake.expectReadError(.{ .path = "src/missing.zig", .max_bytes = semantic_index.default_source_read_limit, .provenance = "static_analysis.semantic_index" }, error.FileNotFound);
    try store_fake.expectRead(.{ .path = "src/broken.zig", .max_bytes = semantic_index.default_source_read_limit, .provenance = "static_analysis.semantic_index" },
        \\pub fn fallback() void {
    );

    const value = try semantic_index.semanticIndexValue(arena.allocator(), testContext(&store_fake, &scanner_fake, null), 5, "zig_semantic_index_build");

    try std.testing.expect(value.object.get("partial_result").?.bool);
    try std.testing.expectEqual(@as(i64, 1), value.object.get("skipped_file_count").?.integer);
    try std.testing.expectEqual(@as(i64, 1), value.object.get("file_count").?.integer);
    const decl = value.object.get("declarations").?.array.items[0].object;
    try std.testing.expectEqualStrings("fallback", decl.get("name").?.string);
    try std.testing.expectEqualStrings("heuristic", decl.get("source").?.string);
    const skipped = value.object.get("skipped_files").?.array.items[0].object;
    try std.testing.expectEqualStrings("FileNotFound", skipped.get("error").?.string);
    try scanner_fake.verify();
    try store_fake.verify();
}

test "semantic export applies a cache-hit index write through the workspace port" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var store_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer store_fake.deinit();
    var scanner_fake = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner_fake.deinit();
    var cache_fake = fakes.FakeStaticCache.init(std.testing.allocator);
    defer cache_fake.deinit();

    const source = "pub fn main() void {}\n";
    try cache_fake.seed(signatureOf(&.{.{ "src/main.zig", source }}), "null");

    try scanner_fake.expectScan(.{ .max_files = 1, .provenance = "static_analysis.semantic_signature" }, &.{"src/main.zig"});
    try store_fake.expectRead(.{ .path = "src/main.zig", .max_bytes = semantic_index.default_source_read_limit, .provenance = "static_analysis.semantic_signature" }, source);
    const expected =
        \\{"kind":"zig_semantic_export","format":"json","format_version":1,"index":null}
    ;
    try store_fake.expectWrite(.{
        .path = ".zigars-cache/semantic.json",
        .bytes = expected,
        .provenance = "static_analysis.semantic_export",
    }, .{ .bytes_written = expected.len });

    var context = testContext(&store_fake, &scanner_fake, null);
    context.semantic_index_cache = cache_fake.port();
    const value = try semantic_index.exportIndex(arena.allocator(), context, .{
        .tool_name = "zig_semantic_export",
        .format = "json",
        .output = ".zigars-cache/semantic.json",
        .limit = 1,
        .apply = true,
    });

    try std.testing.expect(value.object.get("wrote").?.bool);
    try std.testing.expectEqual(@as(usize, 1), cache_fake.load_calls);
    try std.testing.expectEqual(@as(usize, 1), cache_fake.hits);
    try scanner_fake.verify();
    try store_fake.verify();
}

test "semantic fusion combines cached parser matches with lint evidence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var store_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer store_fake.deinit();
    var scanner_fake = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner_fake.deinit();
    var cache_fake = fakes.FakeStaticCache.init(std.testing.allocator);
    defer cache_fake.deinit();

    const source = "pub const Widget = struct {};\n";
    try cache_fake.seed(signatureOf(&.{.{ "src/widget.zig", source }}),
        \\{"declarations":[{"file":"src/widget.zig","name":"Widget","signature":"pub const Widget = struct {};"}],"imports":[],"tests":[]}
    );
    try scanner_fake.expectScan(.{ .max_files = 3, .provenance = "static_analysis.semantic_signature" }, &.{"src/widget.zig"});
    try store_fake.expectRead(.{ .path = "src/widget.zig", .max_bytes = semantic_index.default_source_read_limit, .provenance = "static_analysis.semantic_signature" }, source);

    var context = testContext(&store_fake, &scanner_fake, null);
    context.semantic_index_cache = cache_fake.port();
    const value = try semantic_index.staticFusion(arena.allocator(), context, .{
        .query = "Widget",
        .index_limit = 3,
        .match_limit = 5,
        .zlint_findings =
        \\[{"rule":"zlint.widget","severity":"warning","path":"src/widget.zig","line":1,"message":"Widget warning"}]
        ,
        .zwanzig_findings =
        \\{"results":[{"code":"zwanzig.widget","level":"error","location":{"path":"src/widget.zig","line":"1","column":"1"},"detail":"Widget error"}]}
        ,
    });

    try std.testing.expect(value.object.get("consensus").?.bool);
    try std.testing.expectEqualStrings("high", value.object.get("confidence").?.string);
    const evidence = value.object.get("lint_evidence").?.object;
    try std.testing.expectEqual(@as(i64, 1), evidence.get("zlint_related_count").?.integer);
    try std.testing.expectEqual(@as(i64, 1), evidence.get("zwanzig_related_count").?.integer);
    try scanner_fake.verify();
    try store_fake.verify();
}

/// Signature `semanticSignature` computes for readable `files`: each path
/// after its length, a read marker, then the bytes after their length.
fn signatureOf(files: []const [2][]const u8) u64 {
    var hasher = std.hash.Wyhash.init(semantic_index.semantic_format_version);
    for (files) |file| {
        hasher.update(std.mem.asBytes(&std.mem.nativeToLittle(u64, file[0].len)));
        hasher.update(file[0]);
        hasher.update(&.{1});
        hasher.update(std.mem.asBytes(&std.mem.nativeToLittle(u64, file[1].len)));
        hasher.update(file[1]);
    }
    return hasher.final();
}

test "semantic signature keeps path and content bytes apart" {
    var store_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer store_fake.deinit();
    var scanner_fake = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner_fake.deinit();

    const scan: ports.WorkspaceScanRequest = .{ .max_files = 2, .provenance = "static_analysis.semantic_signature" };
    // The same bytes split differently between path and contents, and
    // between two files, used to hash identically.
    const workspaces = [_][]const [2][]const u8{
        &.{.{ "ab.zig", "c" }},
        &.{.{ "ab.zi", "gc" }},
        &.{ .{ "a.zig", "x" }, .{ "b.zig", "y" } },
        &.{ .{ "a.zig", "xb" }, .{ ".zig", "y" } },
    };
    var signatures: [workspaces.len]u64 = undefined;
    for (workspaces, &signatures) |files, *signature| {
        var paths: [2][]const u8 = undefined;
        for (files, 0..) |file, index| paths[index] = file[0];
        try scanner_fake.expectScan(scan, paths[0..files.len]);
        for (files) |file| try store_fake.expectRead(.{ .path = file[0], .max_bytes = semantic_index.default_source_read_limit, .provenance = "static_analysis.semantic_signature" }, file[1]);
        signature.* = try semantic_index.semanticSignature(std.testing.allocator, testContext(&store_fake, &scanner_fake, null), 2);
        try std.testing.expectEqual(signatureOf(files), signature.*);
    }
    try std.testing.expect(signatures[0] != signatures[1]);
    try std.testing.expect(signatures[2] != signatures[3]);
    try scanner_fake.verify();
    try store_fake.verify();
}

test "semantic index cache stores no caller kind and each caller gets its own" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var store_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer store_fake.deinit();
    var scanner_fake = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner_fake.deinit();
    var cache_fake = fakes.FakeStaticCache.init(std.testing.allocator);
    defer cache_fake.deinit();

    const source = "pub fn main() void {}\n";
    const signature_scan: ports.WorkspaceScanRequest = .{ .max_files = 4, .provenance = "static_analysis.semantic_signature" };
    const signature_read: ports.WorkspaceReadRequest = .{ .path = "src/main.zig", .max_bytes = semantic_index.default_source_read_limit, .provenance = "static_analysis.semantic_signature" };
    // First caller: a miss that builds and stores the index.
    try scanner_fake.expectScan(signature_scan, &.{"src/main.zig"});
    try store_fake.expectRead(signature_read, source);
    try scanner_fake.expectScan(.{ .max_files = 4, .provenance = "static_analysis.semantic_index" }, &.{"src/main.zig"});
    try store_fake.expectRead(.{ .path = "src/main.zig", .max_bytes = semantic_index.default_source_read_limit, .provenance = "static_analysis.semantic_index" }, source);
    // Second caller: a hit on the stored index.
    try scanner_fake.expectScan(signature_scan, &.{"src/main.zig"});
    try store_fake.expectRead(signature_read, source);

    var context = testContext(&store_fake, &scanner_fake, null);
    context.semantic_index_cache = cache_fake.port();

    const first = try semantic_index.buildIndex(arena.allocator(), context, .{ .limit = 4, .tool_name = "zig_semantic_query" });
    try std.testing.expectEqualStrings("zig_semantic_query", first.value.object.get("kind").?.string);
    try std.testing.expectEqual(@as(usize, 1), cache_fake.store_calls);
    // Declarations carry their own `kind` ("fn"); the index object has none.
    const stored = try std.json.parseFromSlice(std.json.Value, arena.allocator(), cache_fake.bytes.?, .{});
    try std.testing.expect(stored.value.object.get("kind") == null);
    try std.testing.expect(std.mem.indexOf(u8, cache_fake.bytes.?, "zig_semantic_query") == null);

    const second = try semantic_index.buildIndex(arena.allocator(), context, .{ .limit = 4, .tool_name = "zig_semantic_index_build" });
    try std.testing.expectEqual(@as(usize, 1), cache_fake.hits);
    try std.testing.expectEqualStrings("zig_semantic_index_build", second.value.object.get("kind").?.string);
    try std.testing.expectEqual(first.value.object.get("declaration_count").?.integer, second.value.object.get("declaration_count").?.integer);
    try scanner_fake.verify();
    try store_fake.verify();
}

test "semantic index build over a scan that skipped directories is not complete" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var store_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer store_fake.deinit();
    var scanner_fake = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner_fake.deinit();

    try scanner_fake.expectScanWithUnreadableDirs(.{ .max_files = 5, .provenance = "static_analysis.semantic_index" }, &.{"a.zig"}, &.{"private"}, 1);
    try store_fake.expectRead(.{ .path = "a.zig", .max_bytes = semantic_index.default_source_read_limit, .provenance = "static_analysis.semantic_index" }, "pub fn a() void {}\n");

    const value = try semantic_index.semanticIndexValue(arena.allocator(), testContext(&store_fake, &scanner_fake, null), 5, "zig_semantic_index_build");
    const obj = value.object;
    try std.testing.expect(!obj.get("scan_truncated").?.bool);
    try std.testing.expect(obj.get("partial_result").?.bool);
    try std.testing.expect(!obj.get("result_complete").?.bool);
    try std.testing.expectEqual(@as(i64, 1), obj.get("unreadable_dir_count").?.integer);
    try std.testing.expectEqual(@as(i64, 1), obj.get("walk_errors").?.integer);
    try std.testing.expectEqualStrings("private", obj.get("unreadable_dirs").?.array.items[0].string);
    try scanner_fake.verify();
    try store_fake.verify();
}

test "semantic index build over a truncated scan is not complete" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var store_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer store_fake.deinit();
    var scanner_fake = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner_fake.deinit();

    try scanner_fake.expectTruncatedScan(.{ .max_files = 1, .provenance = "static_analysis.semantic_index" }, &.{"a.zig"}, 601);
    try store_fake.expectRead(.{ .path = "a.zig", .max_bytes = semantic_index.default_source_read_limit, .provenance = "static_analysis.semantic_index" }, "pub fn a() void {}\n");

    const value = try semantic_index.semanticIndexValue(arena.allocator(), testContext(&store_fake, &scanner_fake, null), 1, "zig_semantic_index_build");
    const obj = value.object;
    try std.testing.expect(obj.get("scan_truncated").?.bool);
    try std.testing.expect(obj.get("partial_result").?.bool);
    try std.testing.expect(!obj.get("result_complete").?.bool);
    try std.testing.expectEqual(@as(i64, 1), obj.get("scan_limit").?.integer);
    try std.testing.expectEqual(@as(i64, 601), obj.get("matched_file_count").?.integer);
    try std.testing.expectEqual(@as(i64, 600), obj.get("omitted_file_count").?.integer);
    try std.testing.expectEqual(@as(i64, 1), obj.get("file_count").?.integer);
    try scanner_fake.verify();
    try store_fake.verify();

    // Asking for few records never shrinks the index a lookup searches.
    try std.testing.expectEqual(semantic_index.default_limit, semantic_index.lookupIndexLimit(5));
    try std.testing.expectEqual(semantic_index.default_limit, semantic_index.lookupIndexLimit(null));
    try std.testing.expectEqual(semantic_index.default_limit + 1, semantic_index.lookupIndexLimit(semantic_index.default_limit + 1));
}

test "semantic decl matches declaration names, exact names first, never paths or bodies" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var store_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer store_fake.deinit();
    var scanner_fake = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner_fake.deinit();
    var cache_fake = fakes.FakeStaticCache.init(std.testing.allocator);
    defer cache_fake.deinit();

    const files = [_][2][]const u8{
        .{ "build.zig", "pub fn build(b: *std.Build) void { _ = b.path(\"src/main.zig\"); }\n" },
        .{ "src/main.zig", "pub fn main() void {}\n" },
    };
    // The index lists `main` after declarations whose path or body mention it.
    try cache_fake.seed(signatureOf(&files),
        \\{"declarations":[
        \\{"file":"build.zig","name":"build","signature":"pub fn build(b: *std.Build) void { _ = b.path(\"src/main.zig\"); }"},
        \\{"file":"src/main.zig","name":"std","signature":"const std = @import(\"std\");"},
        \\{"file":"src/main.zig","name":"mainLoop","signature":"fn mainLoop() void { main(); }"},
        \\{"file":"src/main.zig","name":"Main","signature":"const Main = struct {};"},
        \\{"file":"src/main.zig","name":"main","signature":"pub fn main() void {}"}
        \\],"imports":[],"tests":[]}
    );
    for (0..2) |_| {
        try scanner_fake.expectScan(.{ .max_files = 8, .provenance = "static_analysis.semantic_signature" }, &.{ files[0][0], files[1][0] });
        for (files) |file| try store_fake.expectRead(.{ .path = file[0], .max_bytes = semantic_index.default_source_read_limit, .provenance = "static_analysis.semantic_signature" }, file[1]);
    }

    var context = testContext(&store_fake, &scanner_fake, null);
    context.semantic_index_cache = cache_fake.port();

    const all = try semantic_index.decl(arena.allocator(), context, .{ .symbol = "main", .index_limit = 8, .match_limit = 10 });
    const found = all.object.get("declarations").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), found.len);
    const expected = [_]struct { name: []const u8, kind: []const u8, name_match: []const u8 }{
        .{ .name = "main", .kind = "declaration", .name_match = "exact" },
        .{ .name = "Main", .kind = "fuzzy_declaration", .name_match = "case_insensitive" },
        .{ .name = "mainLoop", .kind = "fuzzy_declaration", .name_match = "substring" },
    };
    for (expected, found) |want, item| {
        try std.testing.expectEqualStrings(want.kind, item.object.get("match_kind").?.string);
        try std.testing.expectEqualStrings(want.name_match, item.object.get("name_match").?.string);
        try std.testing.expectEqualStrings(want.name, item.object.get("item").?.object.get("name").?.string);
    }
    try std.testing.expectEqual(@as(i64, 1), all.object.get("exact_match_count").?.integer);
    try std.testing.expectEqual(@as(i64, 2), all.object.get("fuzzy_match_count").?.integer);

    // A record limit keeps the exact match rather than whatever came first.
    const one = try semantic_index.decl(arena.allocator(), context, .{ .symbol = "main", .index_limit = 8, .match_limit = 1 });
    const kept = one.object.get("declarations").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), kept.len);
    try std.testing.expectEqualStrings("main", kept[0].object.get("item").?.object.get("name").?.string);
    try scanner_fake.verify();
    try store_fake.verify();
}

test "semantic refs confirm only references ZLint accounts for, and propagate cancellation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var store_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer store_fake.deinit();
    var scanner_fake = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner_fake.deinit();
    var command_fake = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command_fake.deinit();

    const scan: ports.WorkspaceScanRequest = .{ .max_files = null, .provenance = "static_analysis.semantic_refs" };
    const zlint_run: ports.CommandRequest = .{
        .argv = &.{ "zlint-bin", "--print-ast", "/workspace/src/main.zig" },
        .cwd = "/workspace",
        .timeout_ms = 250,
        .provenance = "static_analysis.zlint_ast",
    };
    const unambiguous =
        \\pub fn foobar() void {}
        \\fn foo_private() void {}
        \\fn foo() void {}
        \\pub fn main() void {
        \\    foo();
        \\    foo_private();
        \\    foobar();
        \\}
    ;
    const one_reference = "{\"symbols\":[{\"name\":\"foo\",\"references\":[{\"flags\":[\"call\"]}]}]}";

    // ZLint's one reference is the one `foo` token outside a declaration name.
    try scanner_fake.expectScan(scan, &.{"src/main.zig"});
    try store_fake.expectRead(.{ .path = "src/main.zig", .max_bytes = semantic_index.default_source_read_limit, .provenance = "static_analysis.semantic_refs" }, unambiguous);
    try store_fake.expectResolve(.{ .path = "src/main.zig", .provenance = "static_analysis.zlint_ast" }, "/workspace/src/main.zig");
    try command_fake.expectRun(zlint_run, .{ .stdout = one_reference });
    const value = try semantic_index.sourceRefs(arena.allocator(), testContext(&store_fake, &scanner_fake, &command_fake), .{ .symbol = "foo", .limit = 20, .timeout_ms = 250 });
    const refs = value.object.get("references").?.array.items;
    try std.testing.expectEqual(@as(usize, 6), refs.len);
    for (refs) |ref| {
        const line = ref.object.get("line").?.integer;
        const confirmed = ref.object.get("semantic_confirmed").?.bool;
        try std.testing.expectEqual(line == 5, confirmed);
        try std.testing.expectEqualStrings(if (line == 5) "zlint" else "heuristic", ref.object.get("source").?.string);
    }
    try std.testing.expectEqual(@as(i64, 1), value.object.get("zlint_confirmed_count").?.integer);

    // Two `foo` tokens but one ZLint reference: which one is unknown, so
    // nothing is confirmed.
    try scanner_fake.expectScan(scan, &.{"src/main.zig"});
    try store_fake.expectRead(.{ .path = "src/main.zig", .max_bytes = semantic_index.default_source_read_limit, .provenance = "static_analysis.semantic_refs" },
        \\fn foo() void {}
        \\pub fn main() void {
        \\    const inner = struct {
        \\        fn foo() void {}
        \\    };
        \\    foo();
        \\    inner.foo();
        \\}
    );
    try store_fake.expectResolve(.{ .path = "src/main.zig", .provenance = "static_analysis.zlint_ast" }, "/workspace/src/main.zig");
    try command_fake.expectRun(zlint_run, .{ .stdout = one_reference });
    const ambiguous = try semantic_index.sourceRefs(arena.allocator(), testContext(&store_fake, &scanner_fake, &command_fake), .{ .symbol = "foo", .limit = 20, .timeout_ms = 250 });
    for (ambiguous.object.get("references").?.array.items) |ref| {
        try std.testing.expect(!ref.object.get("semantic_confirmed").?.bool);
    }
    try std.testing.expectEqual(@as(i64, 0), ambiguous.object.get("zlint_confirmed_count").?.integer);

    // A cancelled ZLint run ends the request instead of degrading it.
    try scanner_fake.expectScan(scan, &.{"src/main.zig"});
    try store_fake.expectRead(.{ .path = "src/main.zig", .max_bytes = semantic_index.default_source_read_limit, .provenance = "static_analysis.semantic_refs" }, unambiguous);
    try store_fake.expectResolve(.{ .path = "src/main.zig", .provenance = "static_analysis.zlint_ast" }, "/workspace/src/main.zig");
    try command_fake.expectRunError(zlint_run, error.Cancelled);
    try std.testing.expectError(error.Cancelled, semantic_index.sourceRefs(arena.allocator(), testContext(&store_fake, &scanner_fake, &command_fake), .{ .symbol = "foo", .limit = 20, .timeout_ms = 250 }));

    try scanner_fake.verify();
    try store_fake.verify();
    try command_fake.verify();
}
