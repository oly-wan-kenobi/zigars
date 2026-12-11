//! Tests for zon_dependencies.zig: manifest parsing, text-preserving edits,
//! injection-safe field validation, and comment/value disambiguation.
const std = @import("std");

const zon = @import("zon_dependencies.zig");

/// Comptime string repetition (the `**` operator was removed in Zig 0.17).
fn repeated(comptime pattern: []const u8, comptime count: usize) *const [pattern.len * count]u8 {
    return comptime blk: {
        var out: [pattern.len * count]u8 = undefined;
        for (0..count) |index| @memcpy(out[index * pattern.len ..][0..pattern.len], pattern);
        const final = out;
        break :blk &final;
    };
}

const manifest =
    \\.{
    \\    .name = .fixture,
    \\    .version = "0.1.0",
    \\    .dependencies = .{
    \\        .alpha = .{
    \\            .url = "https://example.invalid/alpha.tar.gz",
    \\            .hash = "oldhash",
    \\        },
    \\        .beta = .{ .path = "vendor/beta" },
    \\        .@"gamma-dash" = .{ .url = "https://example.invalid/gamma.tar.gz" },
    \\    },
    \\}
    \\
;

test "zon dependency model parses URL path and quoted names" {
    var model = try zon.parse(std.testing.allocator, manifest);
    defer model.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 3), model.entries.len);
    try std.testing.expectEqual(@as(usize, 0), model.diagnostics.len);
    const alpha = model.find("alpha").?;
    try std.testing.expectEqualStrings("url", alpha.kind());
    try std.testing.expectEqualStrings("https://example.invalid/alpha.tar.gz", alpha.url.?.value);
    try std.testing.expectEqualStrings("oldhash", alpha.hash.?.value);
    try std.testing.expectEqualStrings("vendor/beta", model.find("beta").?.path.?.value);
    try std.testing.expect(model.find("gamma-dash") != null);
}

test "zon dependency hash replacement preserves surrounding manifest" {
    var model = try zon.parse(std.testing.allocator, manifest);
    defer model.deinit(std.testing.allocator);

    const updated = try zon.replaceHash(std.testing.allocator, model, "alpha", "newhash");
    defer std.testing.allocator.free(updated);
    try std.testing.expect(std.mem.indexOf(u8, updated, ".hash = \"newhash\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, updated, ".beta = .{ .path = \"vendor/beta\" }") != null);
}

test "zon dependency add remove and upgrade are minimal text edits" {
    var model = try zon.parse(std.testing.allocator, manifest);
    defer model.deinit(std.testing.allocator);

    const added = try zon.addDependency(std.testing.allocator, model, "delta", "https://example.invalid/delta.tar.gz", "dhash", null);
    defer std.testing.allocator.free(added);
    try std.testing.expect(std.mem.indexOf(u8, added, ".delta = .{ .url = \"https://example.invalid/delta.tar.gz\", .hash = \"dhash\" },") != null);

    var added_model = try zon.parse(std.testing.allocator, added);
    defer added_model.deinit(std.testing.allocator);
    const removed = try zon.removeDependency(std.testing.allocator, added_model, "beta");
    defer std.testing.allocator.free(removed);
    try std.testing.expect(std.mem.indexOf(u8, removed, "vendor/beta") == null);

    var removed_model = try zon.parse(std.testing.allocator, removed);
    defer removed_model.deinit(std.testing.allocator);
    const upgraded = try zon.upgradeDependency(std.testing.allocator, removed_model, "alpha", "https://example.invalid/alpha-2.tar.gz", "hash2");
    defer std.testing.allocator.free(upgraded);
    try std.testing.expect(std.mem.indexOf(u8, upgraded, "alpha-2.tar.gz") != null);
    try std.testing.expect(std.mem.indexOf(u8, upgraded, ".hash = \"hash2\"") != null);
}

test "zon dependency edits reject fields that would escape generated literals" {
    var model = try zon.parse(std.testing.allocator, manifest);
    defer model.deinit(std.testing.allocator);

    try std.testing.expectError(error.InvalidDependencyField, zon.addDependency(std.testing.allocator, model, "bad-name", "https://example.invalid/delta.tar.gz", "dhash", null));
    try std.testing.expectError(error.InvalidDependencyField, zon.addDependency(std.testing.allocator, model, "delta", "https://example.invalid/\"}, .evil = .{ .path = \"x", "dhash", null));
    try std.testing.expectError(error.InvalidDependencyField, zon.addDependency(std.testing.allocator, model, "delta", "https://example.invalid/delta.tar.gz", "bad\nhash", null));
    try std.testing.expectError(error.InvalidDependencyField, zon.addDependency(std.testing.allocator, model, "local", null, null, "vendor\\beta"));
    try std.testing.expectError(error.InvalidDependencyField, zon.replaceHash(std.testing.allocator, model, "alpha", "hash\""));
    try std.testing.expectError(error.InvalidDependencyField, zon.upgradeDependency(std.testing.allocator, model, "alpha", "https://example.invalid/new\n.tar.gz", null));
}

test "zon dependency fields ignore lookalikes in comments and other values" {
    const commented =
        \\.{
        \\    .name = .fixture,
        \\    .dependencies = .{
        \\        .alpha = .{
        \\            // legacy mirror was .url = "https://old.invalid/alpha.tar.gz" with .hash = "DO_NOT_TOUCH"
        \\            .url = "https://example.invalid/alpha.tar.gz",
        \\            .hash = "realhash",
        \\        },
        \\    },
        \\}
        \\
    ;

    var model = try zon.parse(std.testing.allocator, commented);
    defer model.deinit(std.testing.allocator);

    // The token-aware scan must locate the real fields, not the commented lookalikes.
    const alpha = model.find("alpha").?;
    try std.testing.expectEqualStrings("https://example.invalid/alpha.tar.gz", alpha.url.?.value);
    try std.testing.expectEqualStrings("realhash", alpha.hash.?.value);

    const updated = try zon.replaceHash(std.testing.allocator, model, "alpha", "newhash");
    defer std.testing.allocator.free(updated);

    // Only the real hash field is rewritten; the comment text stays byte-for-byte intact.
    try std.testing.expect(std.mem.indexOf(u8, updated, ".hash = \"newhash\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, updated, "DO_NOT_TOUCH") != null);
    try std.testing.expect(std.mem.indexOf(u8, updated, "// legacy mirror was .url = \"https://old.invalid/alpha.tar.gz\" with .hash = \"DO_NOT_TOUCH\"") != null);
    // The URL line is untouched and the manifest still re-parses with the new hash.
    try std.testing.expect(std.mem.indexOf(u8, updated, ".url = \"https://example.invalid/alpha.tar.gz\"") != null);

    var reparsed = try zon.parse(std.testing.allocator, updated);
    defer reparsed.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("newhash", reparsed.find("alpha").?.hash.?.value);
}

test "zon dependency model reports unsupported or missing shapes as diagnostics" {
    var missing = try zon.parse(std.testing.allocator, ".{ .name = .fixture }\n");
    defer missing.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), missing.diagnostics.len);
    try std.testing.expectEqualStrings("missing_dependencies", missing.diagnostics[0].code);

    var malformed = try zon.parse(std.testing.allocator,
        \\.{
        \\    .dependencies = .{
        \\        .alpha = b.dependency("alpha", .{}),
        \\    },
        \\}
        \\
    );
    defer malformed.deinit(std.testing.allocator);
    try std.testing.expect(malformed.diagnostics.len >= 1);
    try std.testing.expectEqualStrings("unsupported_dependency_value", malformed.diagnostics[0].code);
}

test "zon dependency braces and block skip braces inside comments and strings" {
    const commented_closing =
        \\.{
        \\    .dependencies = .{
        \\        .alpha = .{
        \\            .url = "https://example.invalid/alpha.tar.gz",
        \\            // the next brace } is inside a comment
        \\            .hash = "realhash",
        \\        },
        \\    },
        \\}
        \\
    ;

    var model = try zon.parse(std.testing.allocator, commented_closing);
    defer model.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), model.entries.len);
    const alpha = model.find("alpha").?;
    try std.testing.expectEqualStrings("https://example.invalid/alpha.tar.gz", alpha.url.?.value);
    try std.testing.expectEqualStrings("realhash", alpha.hash.?.value);

    const string_closing =
        \\.{
        \\    .dependencies = .{
        \\        .alpha = .{
        \\            .url = "https://example.invalid/}alpha{}.tar.gz",
        \\            .hash = "realhash",
        \\        },
        \\    },
        \\}
        \\
    ;
    var str_model = try zon.parse(std.testing.allocator, string_closing);
    defer str_model.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), str_model.entries.len);
    try std.testing.expectEqualStrings("https://example.invalid/}alpha{}.tar.gz", str_model.find("alpha").?.url.?.value);

    const deps_in_string =
        \\.{
        \\    .fingerprint = ".dependencies = .{ .fake = .{ .url = \"x\" } }",
        \\    .dependencies = .{
        \\        .real = .{ .url = "https://example.invalid/real.tar.gz" },
        \\    },
        \\}
        \\
    ;
    var fake_model = try zon.parse(std.testing.allocator, deps_in_string);
    defer fake_model.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), fake_model.entries.len);
    try std.testing.expect(fake_model.find("real") != null);
    try std.testing.expect(fake_model.find("fake") == null);
}

test "zon dependency parse frees partial toOwnedSlice results on allocation failure" {
    var fail_index: usize = 0;
    while (fail_index < 48) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        const allocator = failing.allocator();
        if (zon.parse(allocator, manifest)) |model| {
            var owned = model;
            owned.deinit(allocator);
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }

    const no_deps = ".{ .name = .fixture }\n";
    var fail_index2: usize = 0;
    while (fail_index2 < 16) : (fail_index2 += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index2 });
        const allocator = failing.allocator();
        if (zon.parse(allocator, no_deps)) |model| {
            var owned = model;
            owned.deinit(allocator);
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }
}

test "checkFetchUrl accepts only the schemes zigars forwards to zig fetch" {
    try std.testing.expectEqual(@as(?zon.FetchUrlRejection, null), zon.checkFetchUrl("https://example.invalid/pkg.tar.gz"));
    try std.testing.expectEqual(@as(?zon.FetchUrlRejection, null), zon.checkFetchUrl("http://127.0.0.1:18950/pkg.tar.gz"));
    try std.testing.expectEqual(@as(?zon.FetchUrlRejection, null), zon.checkFetchUrl("git+https://example.invalid/repo#v1"));
    // Zig compares schemes case-insensitively; so does the policy.
    try std.testing.expectEqual(@as(?zon.FetchUrlRejection, null), zon.checkFetchUrl("HTTPS://example.invalid/pkg.tar.gz"));

    try std.testing.expectEqual(@as(?zon.FetchUrlRejection, .empty), zon.checkFetchUrl(""));
    try std.testing.expectEqual(@as(?zon.FetchUrlRejection, .flag_like), zon.checkFetchUrl("--global-cache-dir=/tmp/escape"));
    try std.testing.expectEqual(@as(?zon.FetchUrlRejection, .flag_like), zon.checkFetchUrl("-h"));
    try std.testing.expectEqual(@as(?zon.FetchUrlRejection, .control_character), zon.checkFetchUrl("https://example.invalid/a b"));
    try std.testing.expectEqual(@as(?zon.FetchUrlRejection, .control_character), zon.checkFetchUrl("https://example.invalid/a\nb"));
    try std.testing.expectEqual(@as(?zon.FetchUrlRejection, .missing_scheme), zon.checkFetchUrl("vendor/pkg"));
    try std.testing.expectEqual(@as(?zon.FetchUrlRejection, .missing_scheme), zon.checkFetchUrl("/etc/passwd"));
    try std.testing.expectEqual(@as(?zon.FetchUrlRejection, .missing_scheme), zon.checkFetchUrl("://example.invalid"));
    try std.testing.expectEqual(@as(?zon.FetchUrlRejection, .unsupported_scheme), zon.checkFetchUrl("git+http://example.invalid/repo"));
    try std.testing.expectEqual(@as(?zon.FetchUrlRejection, .unsupported_scheme), zon.checkFetchUrl("ftp://example.invalid/pkg.tar.gz"));
    try std.testing.expectEqual(@as(?zon.FetchUrlRejection, .unsupported_scheme), zon.checkFetchUrl("ssh://git@example.invalid/repo"));
}

test "checkFetchUrl refuses file URLs because zig fetch reads any host path" {
    // zig fetch ignores the URL host and opens the path anywhere on the host,
    // then extracts it into the workspace, so no file:// form is accepted.
    const refused = [_][]const u8{
        "file:///etc/passwd",
        "file:///etc/ssl/certs/ca.tar.gz",
        "file:///tmp/outside/secret.tar.gz",
        "file://localhost/etc/passwd",
        "file://evil.invalid/etc/passwd",
        "FILE:///etc/passwd",
        "File:///workspace/vendor/pkg.tar.gz",
        "file:///%65tc/passwd",
        "file:relative.tar.gz://x",
        "file:/etc/passwd",
    };
    for (refused) |url| {
        try std.testing.expectEqual(@as(?zon.FetchUrlRejection, .local_file), zon.checkFetchUrl(url));
    }
    try std.testing.expect(std.mem.indexOf(u8, zon.FetchUrlRejection.local_file.message(), ".path dependency") != null);
    for (zon.fetch_url_schemes) |scheme| try std.testing.expect(!std.ascii.eqlIgnoreCase(scheme, "file"));
}

test "fetchedHashFromOutput reads the bare hash zig fetch prints" {
    // Zig 0.16 and 0.17 print only the hash, newline-terminated, on stdout.
    try std.testing.expectEqualStrings(
        "foo-1.0.0-AmyDTowAAABb720_VYJS_nSk2fHn88pC2O6US1roYeFT",
        zon.fetchedHashFromOutput("foo-1.0.0-AmyDTowAAABb720_VYJS_nSk2fHn88pC2O6US1roYeFT\n", "").?,
    );
    // A package without a name and version gets the `N-V-__8` prefix.
    try std.testing.expectEqualStrings(
        "N-V-__8AAAoAAAB9IeI0oeqOWQQvRjk6TfeZQLQK300SPBxY",
        zon.fetchedHashFromOutput("N-V-__8AAAoAAAB9IeI0oeqOWQQvRjk6TfeZQLQK300SPBxY\n", "").?,
    );
    // Prerelease versions and base64url digests containing '-' still parse.
    try std.testing.expectEqualStrings(
        "my_pkg-0.2.0-dev.3+abc-Ab-cD_efGhIjKlMnOpQrStUvWxYz0123456789-_AbCd",
        zon.fetchedHashFromOutput("\r\n  my_pkg-0.2.0-dev.3+abc-Ab-cD_efGhIjKlMnOpQrStUvWxYz0123456789-_AbCd  \r\n", "").?,
    );
    // Stderr warnings next to a bare stdout hash do not matter.
    try std.testing.expectEqualStrings(
        "foo-1.0.0-3yMLSbIAAAAso3IwgfvKxBYQHFG82QOH2MvIyE7bBSpK",
        zon.fetchedHashFromOutput(
            "foo-1.0.0-3yMLSbIAAAAso3IwgfvKxBYQHFG82QOH2MvIyE7bBSpK\n",
            "warning(fetch): failed to delete temporary directory /tmp/x: DirNotEmpty\n",
        ).?,
    );
    // Pre-0.14 multihash output.
    const multihash = "1220" ++ comptime repeated("0123456789abcdef", 4);
    try std.testing.expectEqualStrings(multihash, zon.fetchedHashFromOutput(multihash ++ "\n", "").?);
}

test "fetchedHashFromOutput keeps the labelled forms and rejects everything else" {
    const hash = "remote-1.1.0-BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB";
    try std.testing.expectEqualStrings(hash, zon.fetchedHashFromOutput("hash: " ++ hash ++ "\n", "").?);
    try std.testing.expectEqualStrings(hash, zon.fetchedHashFromOutput("", "info: fetched\n.hash = \"" ++ hash ++ "\",\n").?);

    try std.testing.expect(zon.fetchedHashFromOutput("", "") == null);
    try std.testing.expect(zon.fetchedHashFromOutput("\n\n", "") == null);
    // Error text, a bare word, or a bare hash only on stderr are not hashes.
    try std.testing.expect(zon.fetchedHashFromOutput("", "error: unable to connect\n") == null);
    try std.testing.expect(zon.fetchedHashFromOutput("ok\n", "") == null);
    try std.testing.expect(zon.fetchedHashFromOutput("", hash ++ "\n") == null);
    // Only the first non-empty stdout line may hold the bare form.
    try std.testing.expect(zon.fetchedHashFromOutput("note: something\n" ++ hash ++ "\n", "") == null);
    // Wrong digest length, missing name/version, or unsafe characters.
    try std.testing.expect(zon.fetchedHashFromOutput("foo-1.0.0-short\n", "") == null);
    try std.testing.expect(zon.fetchedHashFromOutput("-AmyDTowAAABb720_VYJS_nSk2fHn88pC2O6US1roYeFT\n", "") == null);
    try std.testing.expect(zon.fetchedHashFromOutput("foo-AmyDTowAAABb720_VYJS_nSk2fHn88pC2O6US1roYeFT\n", "") == null);
    try std.testing.expect(zon.fetchedHashFromOutput("foo-1.0.0-AmyDTowAAABb720_VYJS_nSk2fHn88pC2O6US1ro\"eFT\n", "") == null);
    try std.testing.expect(zon.fetchedHashFromOutput("hash: \n", "") == null);
    try std.testing.expect(zon.fetchedHashFromOutput("hash: a\"b\n", "") == null);
    try std.testing.expect(!zon.isPackageHash("1220" ++ comptime repeated("zz", 32)));
    try std.testing.expect(!zon.isPackageHash(comptime repeated("x", 300)));
}

/// Asserts that `text` is what `zig fmt` would write for it: it parses as ZON
/// and the formatter's rendering is byte-identical.
fn expectZigFmtClean(text: []const u8) !void {
    const source = try std.testing.allocator.dupeSentinel(u8, text, 0);
    defer std.testing.allocator.free(source);
    var tree = try std.zig.Ast.parse(std.testing.allocator, source, .{ .mode = .zon });
    defer tree.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), tree.errors.len);
    const rendered = try tree.renderAlloc(std.testing.allocator);
    defer std.testing.allocator.free(rendered);
    try std.testing.expectEqualStrings(rendered, text);
}

/// Applies one edit to `text` and returns the owned result.
const Edit = union(enum) {
    add_url: struct { name: []const u8, url: []const u8, hash: ?[]const u8 },
    add_path: struct { name: []const u8, path: []const u8 },
    remove: []const u8,
    hash: struct { name: []const u8, hash: []const u8 },
};

fn applyEdit(text: []const u8, edit: Edit) ![]u8 {
    var model = try zon.parse(std.testing.allocator, text);
    defer model.deinit(std.testing.allocator);
    return switch (edit) {
        .add_url => |add| zon.addDependency(std.testing.allocator, model, add.name, add.url, add.hash, null),
        .add_path => |add| zon.addDependency(std.testing.allocator, model, add.name, null, null, add.path),
        .remove => |name| zon.removeDependency(std.testing.allocator, model, name),
        .hash => |set| zon.replaceHash(std.testing.allocator, model, set.name, set.hash),
    };
}

fn expectEdit(text: []const u8, edit: Edit, expected: []const u8) !void {
    try expectZigFmtClean(text);
    const edited = try applyEdit(text, edit);
    defer std.testing.allocator.free(edited);
    try std.testing.expectEqualStrings(expected, edited);
    try expectZigFmtClean(edited);
}

test "zon dependency add leaves a formatted manifest formatted" {
    try expectZigFmtClean(manifest);

    // Closing brace on its own line: the entry gets its own line before it.
    try expectEdit(manifest, .{ .add_path = .{ .name = "newdep", .path = "libs/local" } },
        \\.{
        \\    .name = .fixture,
        \\    .version = "0.1.0",
        \\    .dependencies = .{
        \\        .alpha = .{
        \\            .url = "https://example.invalid/alpha.tar.gz",
        \\            .hash = "oldhash",
        \\        },
        \\        .beta = .{ .path = "vendor/beta" },
        \\        .@"gamma-dash" = .{ .url = "https://example.invalid/gamma.tar.gz" },
        \\        .newdep = .{ .path = "libs/local" },
        \\    },
        \\}
        \\
    );

    // Empty one-line block: opened onto three lines.
    try expectEdit(".{\n    .dependencies = .{},\n}\n", .{ .add_url = .{ .name = "dep", .url = "https://example.invalid/d.tar.gz", .hash = "h" } },
        \\.{
        \\    .dependencies = .{
        \\        .dep = .{ .url = "https://example.invalid/d.tar.gz", .hash = "h" },
        \\    },
        \\}
        \\
    );

    // One-line block with a member: the new one joins the line.
    try expectEdit(".{\n    .dependencies = .{ .a = .{ .path = \"a\" } },\n}\n", .{ .add_path = .{ .name = "b", .path = "b" } }, ".{\n    .dependencies = .{ .a = .{ .path = \"a\" }, .b = .{ .path = \"b\" } },\n}\n");
}

test "zon dependency add repairs a missing comma before the new entry" {
    const no_comma =
        \\.{
        \\    .dependencies = .{
        \\        .a = .{ .path = "a" } // kept
        \\    },
        \\}
        \\
    ;
    const edited = try applyEdit(no_comma, .{ .add_path = .{ .name = "b", .path = "b" } });
    defer std.testing.allocator.free(edited);
    try std.testing.expectEqualStrings(
        \\.{
        \\    .dependencies = .{
        \\        .a = .{ .path = "a" }, // kept
        \\        .b = .{ .path = "b" },
        \\    },
        \\}
        \\
    , edited);
    try expectZigFmtClean(edited);
}

test "zon dependency remove leaves a formatted manifest formatted" {
    // An entry on its own line goes with its indentation.
    try expectEdit(manifest, .{ .remove = "beta" },
        \\.{
        \\    .name = .fixture,
        \\    .version = "0.1.0",
        \\    .dependencies = .{
        \\        .alpha = .{
        \\            .url = "https://example.invalid/alpha.tar.gz",
        \\            .hash = "oldhash",
        \\        },
        \\        .@"gamma-dash" = .{ .url = "https://example.invalid/gamma.tar.gz" },
        \\    },
        \\}
        \\
    );
    // A multi-line entry, and the last entry of the block.
    try expectEdit(manifest, .{ .remove = "alpha" },
        \\.{
        \\    .name = .fixture,
        \\    .version = "0.1.0",
        \\    .dependencies = .{
        \\        .beta = .{ .path = "vendor/beta" },
        \\        .@"gamma-dash" = .{ .url = "https://example.invalid/gamma.tar.gz" },
        \\    },
        \\}
        \\
    );
    try expectEdit(manifest, .{ .remove = "gamma-dash" },
        \\.{
        \\    .name = .fixture,
        \\    .version = "0.1.0",
        \\    .dependencies = .{
        \\        .alpha = .{
        \\            .url = "https://example.invalid/alpha.tar.gz",
        \\            .hash = "oldhash",
        \\        },
        \\        .beta = .{ .path = "vendor/beta" },
        \\    },
        \\}
        \\
    );

    // The only entry: the block collapses.
    try expectEdit(".{\n    .dependencies = .{\n        .a = .{ .path = \"a\" },\n    },\n}\n", .{ .remove = "a" }, ".{\n    .dependencies = .{},\n}\n");
    try expectEdit(".{\n    .dependencies = .{ .a = .{ .path = \"a\" } },\n}\n", .{ .remove = "a" }, ".{\n    .dependencies = .{},\n}\n");

    // One-line block: first and last member.
    const one_line = ".{\n    .dependencies = .{ .a = .{ .path = \"a\" }, .b = .{ .path = \"b\" } },\n}\n";
    try expectEdit(one_line, .{ .remove = "a" }, ".{\n    .dependencies = .{ .b = .{ .path = \"b\" } },\n}\n");
    try expectEdit(one_line, .{ .remove = "b" }, ".{\n    .dependencies = .{ .a = .{ .path = \"a\" } },\n}\n");
}

test "zon dependency remove keeps a comment that follows the entry" {
    const commented =
        \\.{
        \\    .dependencies = .{
        \\        .a = .{ .path = "a" }, // why a went away
        \\        .b = .{ .path = "b" },
        \\    },
        \\}
        \\
    ;
    try expectEdit(commented, .{ .remove = "a" },
        \\.{
        \\    .dependencies = .{
        \\        // why a went away
        \\        .b = .{ .path = "b" },
        \\    },
        \\}
        \\
    );
}

test "zon dependency hash insertion is valid and formatted for both entry layouts" {
    // One-line entry: the old insertion dropped the comma between the fields.
    try expectEdit(manifest, .{ .hash = .{ .name = "gamma-dash", .hash = "ghash" } },
        \\.{
        \\    .name = .fixture,
        \\    .version = "0.1.0",
        \\    .dependencies = .{
        \\        .alpha = .{
        \\            .url = "https://example.invalid/alpha.tar.gz",
        \\            .hash = "oldhash",
        \\        },
        \\        .beta = .{ .path = "vendor/beta" },
        \\        .@"gamma-dash" = .{ .url = "https://example.invalid/gamma.tar.gz", .hash = "ghash" },
        \\    },
        \\}
        \\
    );
    try expectEdit(
        \\.{
        \\    .dependencies = .{
        \\        .a = .{
        \\            .url = "https://example.invalid/a.tar.gz",
        \\        },
        \\    },
        \\}
        \\
    , .{ .hash = .{ .name = "a", .hash = "ahash" } },
        \\.{
        \\    .dependencies = .{
        \\        .a = .{
        \\            .url = "https://example.invalid/a.tar.gz",
        \\            .hash = "ahash",
        \\        },
        \\    },
        \\}
        \\
    );
}

test "zon dependency add and upgrade apply the zig fetch URL policy" {
    var model = try zon.parse(std.testing.allocator, manifest);
    defer model.deinit(std.testing.allocator);

    const refused = [_][]const u8{
        "file:///etc/passwd",
        "file:/etc/passwd",
        "ssh://git@example.invalid/x/y",
        "git+http://example.invalid/x/y",
        "example.invalid/no-scheme.tar.gz",
        "--help",
        "",
    };
    for (refused) |url| {
        try std.testing.expect(zon.checkFetchUrl(url) != null);
        try std.testing.expectError(error.InvalidDependencyField, zon.addDependency(std.testing.allocator, model, "delta", url, "dhash", null));
        try std.testing.expectError(error.InvalidDependencyField, zon.upgradeDependency(std.testing.allocator, model, "alpha", url, null));
    }

    const accepted = [_][]const u8{ "https://example.invalid/d.tar.gz", "http://example.invalid/d.tar.gz", "git+https://example.invalid/x/y#v1" };
    for (accepted) |url| {
        const added = try zon.addDependency(std.testing.allocator, model, "delta", url, "dhash", null);
        std.testing.allocator.free(added);
        const upgraded = try zon.upgradeDependency(std.testing.allocator, model, "alpha", url, null);
        std.testing.allocator.free(upgraded);
    }
}

test "checkDependencyPath refuses absolute paths and paths that leave the workspace" {
    try std.testing.expect(zon.checkDependencyPath("", "libs/local") == null);
    try std.testing.expect(zon.checkDependencyPath("", "./libs/../other") == null);
    try std.testing.expect(zon.checkDependencyPath("pkg/app", "../shared") == null);
    try std.testing.expect(zon.checkDependencyPath("pkg/app", "../../shared") == null);

    try std.testing.expectEqual(zon.DependencyPathRejection.empty, zon.checkDependencyPath("", "").?);
    try std.testing.expectEqual(zon.DependencyPathRejection.absolute, zon.checkDependencyPath("", "/etc").?);
    try std.testing.expectEqual(zon.DependencyPathRejection.absolute, zon.checkDependencyPath("", "C:/deps").?);
    try std.testing.expectEqual(zon.DependencyPathRejection.escapes_workspace, zon.checkDependencyPath("", "../outside").?);
    try std.testing.expectEqual(zon.DependencyPathRejection.escapes_workspace, zon.checkDependencyPath("", "libs/../../outside").?);
    try std.testing.expectEqual(zon.DependencyPathRejection.escapes_workspace, zon.checkDependencyPath("pkg/app", "../../../outside").?);

    var model = try zon.parse(std.testing.allocator, manifest);
    defer model.deinit(std.testing.allocator);
    try std.testing.expectError(error.InvalidDependencyField, zon.addDependency(std.testing.allocator, model, "abs", null, null, "/etc"));
}

test "zon dependency parse numbers lines in one pass over a large manifest" {
    // 20,000 entries, about 1.3 MB. Counting lines from the start of the text
    // for every entry took over ten seconds here; one forward pass is linear.
    const entry_count = 20_000;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    try text.appendSlice(std.testing.allocator, ".{\n    .dependencies = .{\n");
    for (0..entry_count) |index| {
        var line_buf: [96]u8 = undefined;
        const line = try std.fmt.bufPrint(&line_buf, "        .dep{d:0>5} = .{{ .path = \"vendor/dependency-number-{d:0>5}\" }},\n", .{ index, index });
        try text.appendSlice(std.testing.allocator, line);
    }
    try text.appendSlice(std.testing.allocator, "    },\n}\n");

    var model = try zon.parse(std.testing.allocator, text.items);
    defer model.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, entry_count), model.entries.len);
    try std.testing.expectEqual(@as(usize, 3), model.entries[0].line);
    try std.testing.expectEqual(@as(usize, 3 + 12_345), model.entries[12_345].line);
    try std.testing.expectEqual(@as(usize, 3 + entry_count - 1), model.entries[entry_count - 1].line);
    try std.testing.expectEqualStrings("dep19999", model.entries[entry_count - 1].name);
}

test "zon dependency add quotes a keyword name so the manifest still parses" {
    for ([_][]const u8{ "test", "error", "fn", "anytype" }) |name| {
        const url_edit = try applyEdit(manifest, .{ .add_url = .{ .name = name, .url = "https://example.invalid/k.tar.gz", .hash = "khash" } });
        defer std.testing.allocator.free(url_edit);
        const path_edit = try applyEdit(manifest, .{ .add_path = .{ .name = name, .path = "vendor/k" } });
        defer std.testing.allocator.free(path_edit);
        for ([_][]const u8{ url_edit, path_edit }) |edited| {
            const quoted = try std.fmt.allocPrint(std.testing.allocator, ".@\"{s}\" = .{{", .{name});
            defer std.testing.allocator.free(quoted);
            try std.testing.expect(std.mem.indexOf(u8, edited, quoted) != null);
            try expectZigFmtClean(edited);

            // Read back under its own name, and removable by it.
            var model = try zon.parse(std.testing.allocator, edited);
            defer model.deinit(std.testing.allocator);
            try std.testing.expect(model.find(name) != null);
            const removed = try zon.removeDependency(std.testing.allocator, model, name);
            defer std.testing.allocator.free(removed);
            try std.testing.expectEqualStrings(manifest, removed);
        }
    }
    // Plain names and primitive type names are valid field names as they are.
    for ([_][]const u8{ "delta", "u8", "_", "type" }) |name| {
        const edited = try applyEdit(manifest, .{ .add_path = .{ .name = name, .path = "vendor/p" } });
        defer std.testing.allocator.free(edited);
        const plain = try std.fmt.allocPrint(std.testing.allocator, "        .{s} = .{{ .path = \"vendor/p\" }},\n", .{name});
        defer std.testing.allocator.free(plain);
        try std.testing.expect(std.mem.indexOf(u8, edited, plain) != null);
        try expectZigFmtClean(edited);
    }
}

/// A manifest whose first field is a `\\` multiline string holding a
/// `.dependencies` lookalike, and whose real dependency is `alpha`.
const multiline_manifest =
    \\.{
    \\    .name = .fixture,
    \\    .notes =
    \\    \\ .dependencies = .{ .ghost = .{ .path = "ghost" } },
    \\    \\ } "
    \\    ,
    \\    .quote = '"',
    \\    .dependencies = .{
    \\        .alpha = .{ .path = "vendor/alpha" },
    \\    },
    \\}
    \\
;

test "zon dependency edits skip multiline strings and character literals" {
    try expectZigFmtClean(multiline_manifest);
    var model = try zon.parse(std.testing.allocator, multiline_manifest);
    defer model.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), model.entries.len);
    try std.testing.expect(model.find("ghost") == null);
    try std.testing.expectEqualStrings("vendor/alpha", model.find("alpha").?.path.?.value);

    try expectEdit(multiline_manifest, .{ .add_path = .{ .name = "beta", .path = "vendor/beta" } },
        \\.{
        \\    .name = .fixture,
        \\    .notes =
        \\    \\ .dependencies = .{ .ghost = .{ .path = "ghost" } },
        \\    \\ } "
        \\    ,
        \\    .quote = '"',
        \\    .dependencies = .{
        \\        .alpha = .{ .path = "vendor/alpha" },
        \\        .beta = .{ .path = "vendor/beta" },
        \\    },
        \\}
        \\
    );
    try expectEdit(multiline_manifest, .{ .remove = "alpha" },
        \\.{
        \\    .name = .fixture,
        \\    .notes =
        \\    \\ .dependencies = .{ .ghost = .{ .path = "ghost" } },
        \\    \\ } "
        \\    ,
        \\    .quote = '"',
        \\    .dependencies = .{},
        \\}
        \\
    );
    try std.testing.expectError(error.DependencyNotFound, applyEdit(multiline_manifest, .{ .remove = "ghost" }));

    // A multiline string inside the block is a value, not an entry.
    const inside =
        \\.{
        \\    .name = .fixture,
        \\    .dependencies = .{
        \\        .alpha = .{ .path = "vendor/alpha" },
        \\        .doc =
        \\        \\ .ghost = .{ .path = "ghost" },
        \\        ,
        \\    },
        \\}
        \\
    ;
    var inside_model = try zon.parse(std.testing.allocator, inside);
    defer inside_model.deinit(std.testing.allocator);
    try std.testing.expect(inside_model.find("ghost") == null);
    try std.testing.expect(inside_model.find("alpha") != null);
}
