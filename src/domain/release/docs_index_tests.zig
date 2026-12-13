//! Behavioral tests for docs_index: version-keyed builtin lists and drift
//! detection, stdlib source scan, langref search (bundled and installed HTML),
//! workspace docs querying, autodoc ingest, fenced-snippet parse verification,
//! and allocation-failure cleanup.

const std = @import("std");

const docs_index = @import("docs_index.zig");
const builtin_catalog = @import("builtin_catalog.zig");

/// Writes a BuiltinFn.zig-shaped list holding every catalog name of `release`
/// plus `extra` names.
fn appendBuiltinSource(allocator: std.mem.Allocator, out: *std.ArrayList(u8), release: docs_index.Release, extra: []const []const u8) !void {
    try out.appendSlice(allocator, "pub const list = list: { break :list std.StaticStringMap(BuiltinFn).initComptime([_]struct { []const u8, BuiltinFn }{\n");
    for (builtin_catalog.entries) |entry| {
        if (!builtin_catalog.availableIn(entry, release)) continue;
        try out.print(allocator, ".{{ \"{s}\", .{{ .param_count = 1 }} }},\n", .{entry.name});
    }
    for (extra) |name| try out.print(allocator, ".{{ \"{s}\", .{{ .param_count = 0 }} }},\n", .{name});
    try out.appendSlice(allocator, "}); };\n");
}

test "builtin drift matches when the active source equals the bundled release" {
    const allocator = std.testing.allocator;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(allocator);
    try appendBuiltinSource(allocator, &source, .@"0.17", &.{});

    const input = try docs_index.buildBuiltinIndexInput(allocator, .{ .toolchain_version = "0.17.1", .active_source_path = "/zig/std/zig/BuiltinFn.zig", .active_source = source.items });
    defer docs_index.deinitBuiltinIndexInput(input, allocator);
    const drift = input.drift.?;
    try std.testing.expectEqualStrings("bundled_release_matches_active_builtin_source", drift.status);
    try std.testing.expectEqualStrings("source_backed", drift.confidence);
    try std.testing.expectEqual(@as(usize, 128), drift.active_count);
    try std.testing.expectEqual(@as(usize, 0), drift.bundled_missing_count);
    try std.testing.expectEqual(@as(usize, 0), drift.active_extra_count);
    try std.testing.expectEqual(docs_index.Release.@"0.17", input.release);
    try std.testing.expectEqual(docs_index.ReleaseMatch.exact, input.release_match);
    try std.testing.expectEqualStrings("zig_env", input.version_source);
    try std.testing.expect(input.fromToolchainSource());
    try std.testing.expectEqualStrings("toolchain_builtin_source", input.source().id);
    try std.testing.expectEqualStrings("0.17.1", input.source().version.?);
    // Names are sorted case-insensitively without the @.
    try std.testing.expectEqualStrings("@abs", input.active_names[0]);
}

test "builtin drift reports names the bundled release lacks and misses" {
    const allocator = std.testing.allocator;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(allocator);
    // A Zig 0.17 builtin list read while the project version says 0.16.
    try appendBuiltinSource(allocator, &source, .@"0.17", &.{"@newBuiltin"});

    const input = try docs_index.buildBuiltinIndexInput(allocator, .{ .toolchain_version = "0.16.0", .active_source_path = "/zig/std/zig/BuiltinFn.zig", .active_source = source.items });
    defer docs_index.deinitBuiltinIndexInput(input, allocator);
    const drift = input.drift.?;
    try std.testing.expectEqualStrings("bundled_release_differs_from_active_builtin_source", drift.status);
    try std.testing.expectEqual(docs_index.Release.@"0.16", input.release);
    // 0.16 has @cDefine, @cImport, @cInclude, @cUndef; the source has the four 0.17 additions plus one.
    try std.testing.expectEqual(@as(usize, 4), drift.bundled_missing_count);
    try std.testing.expectEqual(@as(usize, 5), drift.active_extra_count);
    try std.testing.expectEqual(@as(usize, 129), drift.active_count);

    var list = try docs_index.builtinList(allocator, try docs_index.buildBuiltinIndexInput(allocator, .{ .toolchain_version = "0.16.0", .active_source_path = "/zig/std/zig/BuiltinFn.zig", .active_source = source.items }));
    defer list.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 129), list.items.len);
    var saw_backing = false;
    var saw_new = false;
    for (list.items) |item| {
        if (std.mem.eql(u8, item.name, "@backingInt")) {
            saw_backing = true;
            // Documented from the 0.17 catalog because the active toolchain has it.
            try std.testing.expectEqualStrings("0.17", item.doc_release.?);
            try std.testing.expectEqualStrings("available", item.status);
            try std.testing.expect(item.documented);
        }
        if (std.mem.eql(u8, item.name, "@newBuiltin")) {
            saw_new = true;
            try std.testing.expect(!item.documented);
            try std.testing.expect(item.signature == null);
        }
    }
    try std.testing.expect(saw_backing and saw_new);
}

test "builtin list falls back to the bundled catalog of the selected release" {
    const allocator = std.testing.allocator;

    const zig16 = try docs_index.buildBuiltinIndexInput(allocator, .{ .fallback_version = "0.16.0", .fallback_version_source = "build_zon_minimum" });
    var list16 = try docs_index.builtinList(allocator, zig16);
    defer list16.deinit(allocator);
    try std.testing.expectEqualStrings("build_zon_minimum", list16.input.version_source);
    try std.testing.expectEqualStrings("0.16.0", list16.input.projectVersion().?);
    try std.testing.expectEqualStrings("toolchain_version_unavailable", list16.input.drift.?.status);
    try std.testing.expectEqualStrings("bundled_zig_builtins", list16.input.source().id);
    try std.testing.expectEqualStrings("0.16", list16.input.source().version.?);
    try std.testing.expect(list16.input.source().bundled);
    try std.testing.expectEqual(@as(usize, 128), list16.items.len);
    var has_int_from_enum = false;
    var has_backing_int = false;
    for (list16.items) |item| {
        has_int_from_enum = has_int_from_enum or std.mem.eql(u8, item.name, "@intFromEnum");
        has_backing_int = has_backing_int or std.mem.eql(u8, item.name, "@backingInt");
    }
    try std.testing.expect(has_int_from_enum and !has_backing_int);

    var list_unknown = try docs_index.builtinList(allocator, .{});
    defer list_unknown.deinit(allocator);
    try std.testing.expectEqual(docs_index.Release.@"0.17", list_unknown.input.release);
    try std.testing.expectEqual(docs_index.ReleaseMatch.project_version_unknown, list_unknown.input.release_match);
    var deprecated: usize = 0;
    for (list_unknown.items) |item| {
        if (std.mem.eql(u8, item.status, "deprecated_alias")) deprecated += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), deprecated);
}

test "builtin doc ranks exact names first and reports other-release matches" {
    const allocator = std.testing.allocator;

    var backing = try docs_index.builtinDoc(allocator, "backingInt", 5, .{ .release = .@"0.17", .release_match = .exact });
    defer backing.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), backing.matches.len);
    try std.testing.expectEqualStrings("@backingInt", backing.matches[0].item.name);
    try std.testing.expectEqualStrings("@intFromEnum", backing.matches[0].item.previous_name.?);
    try std.testing.expectEqualStrings("@fromBackingInt", backing.matches[1].item.name);

    var import_doc = try docs_index.builtinDoc(allocator, "IMPORT", 0, .{});
    defer import_doc.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), import_doc.limit);
    try std.testing.expectEqualStrings("@import", import_doc.matches[0].item.name);

    var int_doc = try docs_index.builtinDoc(allocator, "@Int", 3, .{});
    defer int_doc.deinit(allocator);
    try std.testing.expectEqualStrings("@Int", int_doc.matches[0].item.name);

    var on_016 = try docs_index.builtinDoc(allocator, "backingInt", 5, .{ .release = .@"0.16", .release_match = .exact });
    defer on_016.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), on_016.matches.len);
    try std.testing.expectEqual(@as(usize, 2), on_016.other_release_matches.len);
    try std.testing.expectEqualStrings("@backingInt", on_016.other_release_matches[0].name);
    try std.testing.expectEqualStrings("0.17", on_016.other_release_matches[0].release);

    var c_import = try docs_index.builtinDoc(allocator, "cImport", 5, .{ .release = .@"0.17" });
    defer c_import.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), c_import.matches.len);
    try std.testing.expectEqualStrings("0.16", c_import.other_release_matches[0].release);

    var no_doc = try docs_index.builtinDoc(allocator, "definitely-not-a-builtin", 3, .{});
    defer no_doc.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), no_doc.matches.len);
    try std.testing.expectEqual(@as(usize, 0), no_doc.other_release_matches.len);
}

test "docs index source metadata covers provenance contracts" {
    const allocator = std.testing.allocator;

    try std.testing.expectEqualStrings("partial_curated", docs_index.bundledBuiltinsSource(.@"0.16").completeness.text());
    try std.testing.expectEqualStrings("source_scan", docs_index.toolchainBuiltinsSource("/zig/lib/std/zig/BuiltinFn.zig", "0.17.1").completeness.text());
    try std.testing.expectEqualStrings("source_scan", docs_index.stdlibSource("/zig/lib/std", "0.16.0").completeness.text());
    try std.testing.expectEqualStrings("installed_complete", docs_index.installedLangrefSource("/zig/doc/langref.html", null).completeness.text());
    try std.testing.expectEqualStrings("bundled_langref_index", docs_index.bundledLangrefSource(.@"0.17").id);
    try std.testing.expectEqualStrings("0.17", docs_index.bundledLangrefSource(.@"0.17").version.?);

    const failed_parse = try docs_index.buildBuiltinIndexInput(allocator, .{ .active_source_path = "/zig/std/zig/BuiltinFn.zig", .active_source = "pub const other = .{};" });
    defer docs_index.deinitBuiltinIndexInput(failed_parse, allocator);
    try std.testing.expectEqualStrings("active_builtin_source_parse_failed", failed_parse.drift.?.status);
    try std.testing.expectEqualStrings("source_backed", failed_parse.drift.?.confidence);
    try std.testing.expect(!failed_parse.fromToolchainSource());
    try std.testing.expectEqualStrings("bundled_zig_builtins", failed_parse.source().id);

    const odd_source =
        \\pub const list = list: {
        \\    break :list std.StaticStringMap(BuiltinFn).initComptime([_]struct { []const u8, BuiltinFn }{
        \\        .{ "@import", .{ .param_count = 1 } },
        \\        .{ "@not_bundled", .{ .param_count = 0 } },
        \\        .{ "not_builtin", .{ .param_count = 0 } },
        \\        .{ "@bad-name", .{ .param_count = 0 } },
        \\    });
        \\};
    ;
    const odd = try docs_index.buildBuiltinIndexInput(allocator, .{ .toolchain_version = "0.16.0", .active_source = odd_source });
    defer docs_index.deinitBuiltinIndexInput(odd, allocator);
    try std.testing.expectEqualStrings("bundled_release_differs_from_active_builtin_source", odd.drift.?.status);
    try std.testing.expectEqual(@as(usize, 127), odd.drift.?.bundled_missing_count);
    try std.testing.expectEqual(@as(usize, 1), odd.drift.?.active_extra_count);
    try std.testing.expectEqual(@as(usize, 2), odd.active_names.len);
    // Without a source path the name set cannot be attributed to a file.
    try std.testing.expectEqualStrings("bundled_zig_builtins", odd.source().id);

    try std.testing.expectEqual(@as(usize, 21), docs_index.sectionCount(.@"0.16"));
    try std.testing.expectEqual(@as(usize, 21), docs_index.sectionCount(.@"0.17"));
}

test "bundled langref sections follow the selected release" {
    const allocator = std.testing.allocator;
    var zig16 = try docs_index.langrefBundled(allocator, "repetition", 3, docs_index.ReleaseContext.forVersion("0.16.0", "zig_env"), .{});
    defer zig16.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), zig16.matches.len);
    var zig16_arrays = try docs_index.langrefBundled(allocator, "arrays", 3, docs_index.ReleaseContext.forVersion("0.16.0", "zig_env"), .{});
    defer zig16_arrays.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), zig16_arrays.matches.len);
    try std.testing.expect(std.mem.indexOf(u8, zig16_arrays.matches[0].body.?, "** repeats") != null);

    var zig17 = try docs_index.langrefBundled(allocator, "repetition", 3, docs_index.ReleaseContext.forVersion("0.17.1", "zig_version"), .{});
    defer zig17.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), zig17.matches.len);
    try std.testing.expectEqualStrings("Arrays", zig17.matches[0].title);
    try std.testing.expectEqualStrings("0.17", zig17.source.version.?);
    try std.testing.expectEqualStrings("zig_version", zig17.metadata.version_source);

    var backing = try docs_index.langrefBundled(allocator, "@backingInt", 3, .{}, .{});
    defer backing.deinit(allocator);
    try std.testing.expectEqualStrings("Enums", backing.matches[0].title);
    try std.testing.expectEqual(docs_index.ReleaseMatch.project_version_unknown, backing.metadata.release_match);
    try std.testing.expect(backing.metadata.project_version == null);

    const none = docs_index.ReleaseContext.forVersion(null, "zig_env");
    try std.testing.expectEqualStrings("none", none.version_source);
}

test "std source search and item lookup parse declarations docs and ranking" {
    const allocator = std.testing.allocator;
    const files = [_]docs_index.TextFile{
        .{
            .path = "mem.zig",
            .source_path = "/zig/lib/std/mem.zig",
            .bytes =
            \\/// Allocator docs
            \\/// second line
            \\pub fn Allocator() void {}
            \\plain alpha text
            \\
            ,
        },
        .{
            .path = "other.zig",
            .bytes =
            \\pub const alpha_value = 1;
            \\pub extern fn Allocator() void;
            \\pub inline fn helper() void {}
            \\
            ,
        },
    };

    var search = try docs_index.stdSearch(allocator, "/zig/lib/std", "alpha", files[0..], .{ .files_scanned = 2, .skipped_files = 1, .walk_errors = 1 }, 1);
    defer search.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), search.total_match_count);
    try std.testing.expectEqual(@as(usize, 1), search.matches.len);
    try std.testing.expectEqualStrings("mem.zig", search.matches[0].path);
    try std.testing.expectEqualStrings("source_line", search.matches[0].match_kind);
    try std.testing.expectEqual(@as(usize, 1), search.metadata.skipped_files);

    var decl_search = try docs_index.stdSearch(allocator, "/zig/lib/std", "alpha_value", files[0..], .{}, 4);
    defer decl_search.deinit(allocator);
    try std.testing.expectEqualStrings("const", decl_search.matches[0].match_kind);
    try std.testing.expectEqualStrings("std.other.alpha_value", decl_search.matches[0].qualified_name.?);

    var item = try docs_index.stdItem(allocator, "/zig/lib/std", "std.mem.Allocator", files[0..], .{}, 1);
    defer item.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), item.total_match_count);
    try std.testing.expectEqualStrings("mem.zig", item.matches[0].path);
    try std.testing.expect(item.matches[0].preferred_path);
    try std.testing.expectEqual(@as(usize, 2), item.matches[0].doc_comment_count);
    try std.testing.expectEqualStrings("std.mem.Allocator", item.matches[0].qualified_name);

    var empty_item = try docs_index.stdItem(allocator, "/zig/lib/std", "   ", files[0..], .{}, 0);
    defer empty_item.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), empty_item.total_match_count);
    try std.testing.expect(empty_item.qualified_path_hint == null);
}

test "docs index domain cleans partial allocations on builder failures" {
    const builtin_source =
        \\pub const list = list: {
        \\    break :list std.StaticStringMap(BuiltinFn).initComptime([_]struct { []const u8, BuiltinFn }{
        \\        .{ "@import", .{ .param_count = 1 } },
        \\        .{ "@not_curated", .{ .param_count = 0 } },
        \\    });
        \\};
    ;
    const std_files = [_]docs_index.TextFile{
        .{
            .path = "mem.zig",
            .bytes =
            \\/// Allocator docs
            \\pub fn Allocator() void {}
            \\pub const needle = 1;
            ,
        },
        .{ .path = "other.zig", .bytes = "pub const needle = 2;\n" },
    };
    const docs_files = [_]docs_index.TextFile{
        .{ .path = "README.md", .bytes = "# Title\nneedle\n" },
        .{ .path = "src/lib.zig", .bytes = "pub fn needle() void {}\n" },
    };
    const html =
        \\<h2 id="Needle">Needle</h2>
        \\<p>Needle docs &amp; details.</p>
    ;
    const fenced =
        \\```zig
        \\pub fn ok() void {}
        \\```
    ;
    const shell =
        \\```sh
        \\zig build test
        \\```
    ;

    var fail_index: usize = 0;
    while (fail_index < 128) : (fail_index += 1) {
        {
            var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer backing.deinit();
            var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            if (docs_index.builtinDoc(allocator, "import", 2, .{})) |result| {
                var owned = result;
                owned.deinit(allocator);
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
            }
        }
        {
            var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer backing.deinit();
            var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            if (docs_index.buildBuiltinIndexInput(allocator, .{ .toolchain_version = "0.16.0", .active_source_path = "/zig/std/zig/BuiltinFn.zig", .active_source = builtin_source })) |input| {
                docs_index.deinitBuiltinIndexInput(input, allocator);
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
            }
        }
        {
            var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer backing.deinit();
            var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            if (docs_index.stdSearch(allocator, "/zig/lib/std", "needle", std_files[0..], .{}, 2)) |result| {
                var owned = result;
                owned.deinit(allocator);
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
            }
        }
        {
            var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer backing.deinit();
            var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            if (docs_index.stdItem(allocator, "/zig/lib/std", "std.mem.Allocator", std_files[0..], .{}, 2)) |result| {
                var owned = result;
                owned.deinit(allocator);
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
            }
        }
        {
            var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer backing.deinit();
            var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            if (docs_index.langrefBundled(allocator, "pointer", 2, docs_index.ReleaseContext.forVersion("0.17.1", "zig_env"), .{})) |result| {
                var owned = result;
                owned.deinit(allocator);
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
            }
        }
        {
            var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer backing.deinit();
            var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            if (docs_index.langrefInstalled(allocator, "/zig/doc/langref.html", html, "needle", 2, .{}, docs_index.ReleaseContext.forVersion("0.17.1", "zig_env"))) |result| {
                var owned = result;
                owned.deinit(allocator);
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
            }
        }
        {
            var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer backing.deinit();
            var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            if (docs_index.docsIndex(allocator, "all", docs_files[0..], 0, 2)) |result| {
                var owned = result;
                owned.deinit(allocator);
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
            }
        }
        {
            var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer backing.deinit();
            var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            if (docs_index.docsQuery(allocator, "needle", "all", docs_files[0..], "needle autodoc", 0, 3)) |result| {
                var owned = result;
                owned.deinit(allocator);
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
            }
        }
        {
            var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer backing.deinit();
            var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            if (docs_index.autodocIngest(allocator, "autodoc_json", "autodoc.json", "{\"name\":\"Needle\",\"docs\":\"Docs\"}", 2)) |result| {
                var owned = result;
                owned.deinit(allocator);
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
            }
        }
        {
            var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer backing.deinit();
            var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            if (docs_index.docExampleCheck(allocator, "readme", "README.md", fenced, 2)) |result| {
                var owned = result;
                owned.deinit(allocator);
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
            }
        }
        {
            var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer backing.deinit();
            var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            if (docs_index.readmeCommandCheck(allocator, "readme", "README.md", shell, 2)) |result| {
                var owned = result;
                owned.deinit(allocator);
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
            }
        }
    }
}

test "docs index builders avoid double-free and leaks under testing allocator" {
    const builtin_source =
        \\pub const list = list: {
        \\    break :list std.StaticStringMap(BuiltinFn).initComptime([_]struct { []const u8, BuiltinFn }{
        \\        .{ "@import", .{ .param_count = 1 } },
        \\    });
        \\};
    ;
    const std_files = [_]docs_index.TextFile{
        .{ .path = "mem.zig", .bytes = "pub const needle = 1;\npub fn Allocator() void {}\n" },
        .{ .path = "other.zig", .bytes = "pub const needle = 2;\n" },
    };
    const docs_files = [_]docs_index.TextFile{
        .{ .path = "README.md", .bytes = "# Title\nneedle\n" },
        .{ .path = "src/lib.zig", .bytes = "pub fn needle() void {}\n" },
    };
    const html =
        \\<h2 id="Needle">Needle</h2>
        \\<p>Needle docs.</p>
    ;

    var fail_index: usize = 0;
    while (fail_index < 96) : (fail_index += 1) {
        {
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            if (docs_index.stdSearch(allocator, "/zig/lib/std", "needle", std_files[0..], .{}, 1)) |result| {
                var owned = result;
                owned.deinit(allocator);
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
            }
        }
        {
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            if (docs_index.stdItem(allocator, "/zig/lib/std", "std.mem.Allocator", std_files[0..], .{}, 2)) |result| {
                var owned = result;
                owned.deinit(allocator);
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
            }
        }
        {
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            if (docs_index.langrefInstalled(allocator, "/zig/doc/langref.html", html, "needle", 2, .{}, docs_index.ReleaseContext.forVersion("0.17.1", "zig_env"))) |result| {
                var owned = result;
                owned.deinit(allocator);
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
            }
        }
        {
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            if (docs_index.docsIndex(allocator, "all", docs_files[0..], 0, 2)) |result| {
                var owned = result;
                owned.deinit(allocator);
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
            }
        }
        {
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            if (docs_index.docsQuery(allocator, "needle", "all", docs_files[0..], "needle autodoc", 0, 3)) |result| {
                var owned = result;
                owned.deinit(allocator);
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
            }
        }
        {
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            if (docs_index.buildBuiltinIndexInput(allocator, .{ .toolchain_version = "0.16.0", .active_source_path = "/zig/std/zig/BuiltinFn.zig", .active_source = builtin_source })) |input| {
                docs_index.deinitBuiltinIndexInput(input, allocator);
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
            }
        }
        {
            // builtinDoc and builtinList own the input, so a failure inside
            // them must still free the parsed active names.
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            if (docs_index.buildBuiltinIndexInput(allocator, .{ .toolchain_version = "0.17.1", .active_source_path = "/zig/std/zig/BuiltinFn.zig", .active_source = builtin_source })) |input| {
                if (docs_index.builtinDoc(allocator, "cImport", 2, input)) |result| {
                    result.deinit(allocator);
                } else |err| {
                    try std.testing.expectEqual(error.OutOfMemory, err);
                }
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
            }
        }
        {
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            if (docs_index.buildBuiltinIndexInput(allocator, .{ .fallback_version = "0.16.0", .fallback_version_source = "zig_version", .active_source_path = "/zig/std/zig/BuiltinFn.zig", .active_source = builtin_source })) |input| {
                if (docs_index.builtinList(allocator, input)) |result| {
                    result.deinit(allocator);
                } else |err| {
                    try std.testing.expectEqual(error.OutOfMemory, err);
                }
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
            }
        }
        {
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
            const allocator = failing.allocator();
            if (docs_index.langrefBundled(allocator, "arrays", 3, docs_index.ReleaseContext.forVersion("0.16.0", "zig_env"), .{})) |result| {
                result.deinit(allocator);
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
            }
        }
    }
}

test "snippet check refuses source nested too deeply to parse in-process" {
    const allocator = std.testing.allocator;
    // 3000 levels overflowed a Debug server's stack, 20000 a ReleaseSafe one.
    for ([_]usize{ 3000, 20_000 }) |depth| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(allocator);
        try text.appendSlice(allocator, "const x = ");
        try text.appendNTimes(allocator, '(', depth);
        try text.append(allocator, '1');
        try text.appendNTimes(allocator, ')', depth);
        try text.appendSlice(allocator, ";\n");

        const result = try docs_index.snippetCheck(allocator, "deep", text.items);
        defer result.deinit(allocator);
        try std.testing.expectEqualStrings("nesting_too_deep", result.parse_status);
        try std.testing.expect(!result.ok);
        try std.testing.expectEqualStrings("low", result.confidence);
        try std.testing.expectEqual(text.items.len, result.source_bytes);
    }

    const shallow = try docs_index.snippetCheck(allocator, "shallow", "const x = ((((1))));\n");
    defer shallow.deinit(allocator);
    try std.testing.expectEqualStrings("ok", shallow.parse_status);
    try std.testing.expect(shallow.ok);
}

test "autodoc ingest walks very deep JSON without native recursion" {
    const allocator = std.testing.allocator;

    // 200,000 nested arrays crashed the recursive walk.
    var arrays: std.ArrayList(u8) = .empty;
    defer arrays.deinit(allocator);
    try arrays.appendNTimes(allocator, '[', 200_000);
    try arrays.appendSlice(allocator, "{\"name\":\"Deep\",\"docs\":\"found\"}");
    try arrays.appendNTimes(allocator, ']', 200_000);
    const deep = try docs_index.autodocIngest(allocator, "autodoc_json", "autodoc.json", arrays.items, 10);
    defer deep.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), deep.entries.len);
    try std.testing.expectEqualStrings("Deep", deep.entries[0].name.?);

    // Objects nest the same way, and entries keep document order.
    var objects: std.ArrayList(u8) = .empty;
    defer objects.deinit(allocator);
    try objects.appendSlice(allocator, "{\"name\":\"Outer\",\"items\":[{\"name\":\"First\"},");
    for (0..60_000) |_| try objects.appendSlice(allocator, "{\"child\":");
    try objects.appendSlice(allocator, "{\"name\":\"Second\"}");
    try objects.appendNTimes(allocator, '}', 60_000);
    try objects.appendSlice(allocator, ",{\"name\":\"Third\"}]}");
    const ordered = try docs_index.autodocIngest(allocator, "autodoc_json", "autodoc.json", objects.items, 10);
    defer ordered.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 4), ordered.entries.len);
    for ([_][]const u8{ "Outer", "First", "Second", "Third" }, ordered.entries) |want, entry| {
        try std.testing.expectEqualStrings(want, entry.name.?);
    }

    // The entry limit still stops the walk.
    const limited = try docs_index.autodocIngest(allocator, "autodoc_json", "autodoc.json", objects.items, 2);
    defer limited.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), limited.entries.len);
}

/// Runs one docs builder over `bytes` and frees its result.
fn runDocsBuilder(allocator: std.mem.Allocator, builder: enum { autodoc, examples, commands }, bytes: []const u8) !void {
    switch (builder) {
        .autodoc => (try docs_index.autodocIngest(allocator, "autodoc", "autodoc.txt", bytes, 8)).deinit(allocator),
        .examples => (try docs_index.docExampleCheck(allocator, "readme", "README.md", bytes, 8)).deinit(allocator),
        .commands => (try docs_index.readmeCommandCheck(allocator, "readme", "README.md", bytes, 8)).deinit(allocator),
    }
}

test "docs builders free every entry copy when an allocation fails" {
    // Run against the leak-checking allocator itself (not an arena): an
    // entry whose later field copy or list grow fails must free the copies
    // it already made.
    const allocator = std.testing.allocator;
    try std.testing.checkAllAllocationFailures(allocator, runDocsBuilder, .{ .autodoc, "[{\"name\":\"A\",\"path\":\"a.zig\",\"docs\":\"x\"},{\"name\":\"B\",\"doc\":\"y\"},{\"path\":\"c.zig\"}]" });
    try std.testing.checkAllAllocationFailures(allocator, runDocsBuilder, .{ .autodoc, "# A\nline two\nline three\n" });
    try std.testing.checkAllAllocationFailures(allocator, runDocsBuilder, .{ .examples, "```zig\npub fn ok() void {}\n```\n```zig\npub fn bad( void {}\n```\n```zig\nconst x = 1;\n```\n" });
    try std.testing.checkAllAllocationFailures(allocator, runDocsBuilder, .{ .commands, "```sh\nzig build test\nzig fmt .\n```\nzig build\n" });
}
