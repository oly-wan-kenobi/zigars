//! Pins workspace_scans behavior: import-graph and test-discovery scans flow through
//! the scanner and workspace ports, unreadable files are recorded as skipped rather
//! than failing the scan, and the import-graph text keeps its advisory-tier header.
const std = @import("std");

const app_context = @import("../../context.zig");
const usecase = @import("workspace_scans.zig");
const fakes = @import("../../../testing/fakes/root.zig");

test "import graph scan uses scanner and workspace reads" {
    var fake_scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer fake_scanner.deinit();
    var fake_workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer fake_workspace.deinit();

    try fake_scanner.expectScan(.{
        .path_prefix = "",
        .max_files = 3,
        .provenance = "static_analysis.import_graph",
    }, &.{ "src/main.zig", "src/lib.zig", "src/unreadable.zig" });
    try fake_workspace.expectRead(.{
        .path = "src/main.zig",
        .max_bytes = usecase.default_source_read_limit,
        .provenance = "static_analysis.import_graph",
    }, "const a = @import(\"std\");\n");
    try fake_workspace.expectRead(.{
        .path = "src/lib.zig",
        .max_bytes = usecase.default_source_read_limit,
        .provenance = "static_analysis.import_graph",
    }, "pub fn x() void {}\n");
    try fake_workspace.expectReadError(.{
        .path = "src/unreadable.zig",
        .max_bytes = usecase.default_source_read_limit,
        .provenance = "static_analysis.import_graph",
    }, error.AccessDenied);

    const ctx = app_context.StaticAnalysisContext{
        .workspace = .{ .root = "/workspace" },
        .workspace_store = fake_workspace.port(),
        .workspace_scanner = fake_scanner.port(),
    };

    var graph = try usecase.importGraph(std.testing.allocator, ctx, .{ .limit = 3 });
    defer graph.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), graph.files.len);
    try std.testing.expectEqual(@as(usize, 1), graph.files[0].imports.len);
    try std.testing.expectEqualStrings("std", graph.files[0].imports[0].import);
    try std.testing.expectEqual(@as(usize, 1), graph.skipped_files.len);
    const text = try usecase.importGraphText(std.testing.allocator, graph);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "- no string-literal imports found") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Skipped unreadable files: 1") != null);
    try fake_scanner.verify();
    try fake_workspace.verify();
}

test "import graph text output preserves advisory header" {
    var imports = try std.testing.allocator.alloc(usecase.ImportEdge, 1);
    defer std.testing.allocator.free(imports);
    imports[0] = .{ .import = try std.testing.allocator.dupe(u8, "std") };
    defer std.testing.allocator.free(imports[0].import);

    var files = try std.testing.allocator.alloc(usecase.ImportFile, 1);
    defer std.testing.allocator.free(files);
    files[0] = .{
        .file = try std.testing.allocator.dupe(u8, "src/main.zig"),
        .imports = imports,
    };
    defer std.testing.allocator.free(files[0].file);

    const skipped = try std.testing.allocator.alloc(usecase.SkippedFile, 0);
    defer std.testing.allocator.free(skipped);
    const result = usecase.ImportGraphResult{ .files = files, .skipped_files = skipped };
    const text = try usecase.importGraphText(std.testing.allocator, result);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "# Import graph") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "## src/main.zig") != null);
}

test "import graph takes imports from tokens and reports a truncated scan" {
    var fake_scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer fake_scanner.deinit();
    var fake_workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer fake_workspace.deinit();

    try fake_scanner.expectTruncatedScan(.{
        .path_prefix = "",
        .max_files = 2,
        .provenance = "static_analysis.import_graph",
    }, &.{ "a.zig", "b.zig" }, 5);
    // Text that only mentions an import is not one: comments, doc comments,
    // string literals and multiline strings.
    try fake_workspace.expectRead(.{
        .path = "a.zig",
        .max_bytes = usecase.default_source_read_limit,
        .provenance = "static_analysis.import_graph",
    },
        \\// Historical note: this file used to @import("b.zig") before the refactor.
        \\/// See @import("c.zig").
        \\const note = "@import(\"d.zig\")";
        \\const text =
        \\    \\@import("e.zig")
        \\;
        \\pub fn a() void {}
    );
    try fake_workspace.expectRead(.{
        .path = "b.zig",
        .max_bytes = usecase.default_source_read_limit,
        .provenance = "static_analysis.import_graph",
    },
        \\const a = @import("a.zig");
        \\const esc = @import("dir\x2fx.zig");
    );

    const ctx = app_context.StaticAnalysisContext{
        .workspace = .{ .root = "/workspace" },
        .workspace_store = fake_workspace.port(),
        .workspace_scanner = fake_scanner.port(),
    };

    var graph = try usecase.importGraph(std.testing.allocator, ctx, .{ .limit = 2 });
    defer graph.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), graph.files.len);
    try std.testing.expectEqual(@as(usize, 0), graph.files[0].imports.len);
    try std.testing.expectEqual(@as(usize, 2), graph.files[1].imports.len);
    try std.testing.expectEqualStrings("a.zig", graph.files[1].imports[0].import);
    try std.testing.expectEqualStrings("dir/x.zig", graph.files[1].imports[1].import);

    try std.testing.expect(graph.coverage.truncated);
    try std.testing.expect(graph.partial());
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var obj = std.json.ObjectMap.empty;
    try graph.putCoverage(arena.allocator(), &obj);
    try std.testing.expect(obj.get("scan_truncated").?.bool);
    try std.testing.expectEqual(@as(i64, 2), obj.get("scan_limit").?.integer);
    try std.testing.expectEqual(@as(i64, 5), obj.get("matched_file_count").?.integer);
    try std.testing.expectEqual(@as(i64, 3), obj.get("omitted_file_count").?.integer);
    try std.testing.expect(obj.get("partial_result").?.bool);
    try std.testing.expect(!obj.get("result_complete").?.bool);

    const text = try usecase.importGraphText(std.testing.allocator, graph);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "Scan truncated: only the first 2 Zig files in path order were read (5 found)") != null);
    try fake_scanner.verify();
    try fake_workspace.verify();
}

test "import graph over a scan that skipped unreadable directories is partial" {
    var fake_scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer fake_scanner.deinit();
    var fake_workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer fake_workspace.deinit();

    try fake_scanner.expectScanWithUnreadableDirs(.{
        .max_files = 10,
        .provenance = "static_analysis.import_graph",
    }, &.{"a.zig"}, &.{"private"}, 2);
    try fake_workspace.expectRead(.{
        .path = "a.zig",
        .max_bytes = usecase.default_source_read_limit,
        .provenance = "static_analysis.import_graph",
    }, "const b = @import(\"private/b.zig\");\n");

    const ctx = app_context.StaticAnalysisContext{
        .workspace = .{ .root = "/workspace" },
        .workspace_store = fake_workspace.port(),
        .workspace_scanner = fake_scanner.port(),
    };

    var graph = try usecase.importGraph(std.testing.allocator, ctx, .{ .limit = 10 });
    defer graph.deinit(std.testing.allocator);
    try std.testing.expect(!graph.coverage.truncated);
    try std.testing.expect(graph.partial());

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var obj = std.json.ObjectMap.empty;
    try graph.putCoverage(arena.allocator(), &obj);
    try std.testing.expect(!obj.get("scan_truncated").?.bool);
    try std.testing.expectEqual(@as(i64, 2), obj.get("unreadable_dir_count").?.integer);
    try std.testing.expectEqualStrings("private", obj.get("unreadable_dirs").?.array.items[0].string);
    try std.testing.expect(obj.get("partial_result").?.bool);
    try std.testing.expect(!obj.get("result_complete").?.bool);

    const text = try usecase.importGraphText(std.testing.allocator, graph);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "Skipped unreadable directories: 2 (private)") != null);
}

test "import graph frees its coverage copy when an allocation fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, importGraphWithUnreadableDirs, .{});
}

/// Runs one import graph over a scan with skipped directories on `allocator`.
fn importGraphWithUnreadableDirs(allocator: std.mem.Allocator) !void {
    var fake_scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer fake_scanner.deinit();
    var fake_workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer fake_workspace.deinit();
    try fake_scanner.expectScanWithUnreadableDirs(.{ .max_files = 10, .provenance = "static_analysis.import_graph" }, &.{"a.zig"}, &.{ "p", "q" }, 2);
    try fake_workspace.expectRead(.{ .path = "a.zig", .max_bytes = usecase.default_source_read_limit, .provenance = "static_analysis.import_graph" }, "const b = @import(\"b.zig\");\n");
    const ctx = app_context.StaticAnalysisContext{
        .workspace = .{ .root = "/workspace" },
        .workspace_store = fake_workspace.port(),
        .workspace_scanner = fake_scanner.port(),
    };
    var graph = try usecase.importGraph(allocator, ctx, .{ .limit = 10 });
    defer graph.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), graph.coverage.unreadable_dirs.len);
}
