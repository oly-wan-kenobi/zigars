//! Release gate: tool-migration doc contract.
//! docs/tool-migration.md tells clients how to rewrite calls to retired tool
//! ids. This module confirms the doc's table lists every id in the manifest
//! migration table (and nothing else), that no listed id is still registered,
//! and that every tool id the "Replacement call" column names is registered.
//! The orchestrator in release_checks.zig runs it as part of artifact-hygiene.
const std = @import("std");
const zigars = @import("zigars");

const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Path of the user-facing migration guide checked by this gate.
pub const doc_path = "docs/tool-migration.md";

/// Reads docs/tool-migration.md and reports every drift from the manifest
/// migration table to stderr. Returns false when any check fails.
pub fn checkToolMigrationDoc(allocator: Allocator, io: Io) !bool {
    const bytes = Io.Dir.cwd().readFileAlloc(io, doc_path, allocator, .limited(1024 * 1024)) catch |err| {
        try stderrPrint(io, "tool migration doc check could not read {s}: {s}\n", .{ doc_path, @errorName(err) });
        return false;
    };
    defer allocator.free(bytes);
    var diagnostics: std.ArrayList(u8) = .empty;
    defer diagnostics.deinit(allocator);
    const ok = try checkDocBytes(allocator, bytes, &diagnostics);
    if (!ok) try stderrPrint(io, "{s}", .{diagnostics.items});
    return ok;
}

/// Checks one migration-doc body; appends one diagnostic line per problem.
fn checkDocBytes(allocator: Allocator, bytes: []const u8, diagnostics: *std.ArrayList(u8)) !bool {
    var ok = true;
    var listed: std.StringHashMapUnmanaged(void) = .empty;
    defer listed.deinit(allocator);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \r");
        if (!std.mem.startsWith(u8, line, "| `")) continue;
        var cells = std.mem.splitScalar(u8, line[1..], '|');
        const old_cell = cells.next() orelse continue;
        const replacement_cell = cells.next() orelse "";
        const old = firstToolToken(old_cell) orelse continue;
        try listed.put(allocator, old, {});
        if (zigars.manifest.migrations.find(old) == null) {
            try diagnostics.print(allocator, "{s} lists `{s}`, which is not in src/manifest/migrations.zig\n", .{ doc_path, old });
            ok = false;
        }
        if (zigars.manifest.find(old) != null) {
            try diagnostics.print(allocator, "{s} lists `{s}` as retired, but it is still registered\n", .{ doc_path, old });
            ok = false;
        }
        var tokens = ToolTokens{ .text = replacement_cell };
        while (tokens.next()) |token| {
            if (zigars.manifest.find(token) == null) {
                try diagnostics.print(allocator, "{s} replacement for `{s}` names unregistered tool `{s}`\n", .{ doc_path, old, token });
                ok = false;
            }
        }
    }
    for (zigars.manifest.migrations.retired_tools) |migration| {
        if (listed.contains(migration.old)) continue;
        try diagnostics.print(allocator, "{s} is missing a row for retired tool `{s}`\n", .{ doc_path, migration.old });
        ok = false;
    }
    return ok;
}

/// Returns the first backtick-quoted tool-id token in `text`.
fn firstToolToken(text: []const u8) ?[]const u8 {
    var tokens = ToolTokens{ .text = text };
    return tokens.next();
}

/// Iterates backtick-quoted `zig_*`/`zigars_*` tool-id tokens in a cell.
const ToolTokens = struct {
    text: []const u8,
    index: usize = 0,

    fn next(self: *ToolTokens) ?[]const u8 {
        while (std.mem.indexOfScalarPos(u8, self.text, self.index, '`')) |open| {
            const close = std.mem.indexOfScalarPos(u8, self.text, open + 1, '`') orelse return null;
            self.index = close + 1;
            const token = self.text[open + 1 .. close];
            if (tokenIsToolShape(token)) return token;
        }
        return null;
    }
};

/// True when `token` has the `zig_`/`zigars_` tool-id grammar.
fn tokenIsToolShape(token: []const u8) bool {
    if (!std.mem.startsWith(u8, token, "zig_") and !std.mem.startsWith(u8, token, "zigars_")) return false;
    for (token) |c| {
        if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '_') return false;
    }
    return true;
}

fn stderrPrint(io: Io, comptime fmt: []const u8, args: anytype) !void {
    var buffer: [4096]u8 = undefined;
    var writer = Io.File.stderr().writer(io, &buffer);
    try writer.interface.print(fmt, args);
    try writer.interface.flush();
}

test "migration doc check flags missing, stale, and unregistered rows" {
    const allocator = std.testing.allocator;
    var diagnostics: std.ArrayList(u8) = .empty;
    defer diagnostics.deinit(allocator);

    // A doc that lists a registered tool as retired and names an unknown
    // replacement fails, and every retired id it omits is reported.
    const bad =
        \\| Old | New | Notes |
        \\| `zig_build` `{}` | `zig_not_a_tool` `{}` | x |
    ;
    try std.testing.expect(!try checkDocBytes(allocator, bad, &diagnostics));
    try std.testing.expect(std.mem.indexOf(u8, diagnostics.items, "still registered") != null);
    try std.testing.expect(std.mem.indexOf(u8, diagnostics.items, "unregistered tool `zig_not_a_tool`") != null);
    try std.testing.expect(std.mem.indexOf(u8, diagnostics.items, "missing a row for retired tool") != null);

    // A doc with one row per retired id, each naming its registered
    // replacement, passes.
    var good: std.ArrayList(u8) = .empty;
    defer good.deinit(allocator);
    for (zigars.manifest.migrations.retired_tools) |migration| {
        try good.print(allocator, "| `{s}` `{{}}` | ", .{migration.old});
        if (migration.replacement) |replacement| try good.print(allocator, "`{s}`", .{replacement}) else try good.appendSlice(allocator, "none (removed)");
        try good.appendSlice(allocator, " | note |\n");
    }
    diagnostics.clearRetainingCapacity();
    try std.testing.expect(try checkDocBytes(allocator, good.items, &diagnostics));
}

test "tool token iterator skips prose and argument tokens" {
    var tokens = ToolTokens{ .text = " `zig_decl_summary` `{\"engine\":\"ast\"}` and `mode=git` then `zigars_impact` " };
    try std.testing.expectEqualStrings("zig_decl_summary", tokens.next().?);
    try std.testing.expectEqualStrings("zigars_impact", tokens.next().?);
    try std.testing.expect(tokens.next() == null);
}
