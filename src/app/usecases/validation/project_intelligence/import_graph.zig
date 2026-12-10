//! Import relationships for semantic impact. Turns the semantic index's
//! `@import` records into file-to-file edges: relative imports are resolved
//! against the importing file, and named modules are followed only where
//! `build.zig` states the module's root file literally. Answers the two
//! questions impact needs: which files reach a changed file, and which files
//! can only be compiled through the build graph. Pure: it reads JSON and
//! source text and never touches a port.
const std = @import("std");
const support = @import("support.zig");

const stringField = support.stringField;

/// A named module and the root source file `build.zig` gives it. Both slices
/// point into the build source the roots were read from.
pub const ModuleRoot = struct {
    name: []const u8,
    path: []const u8,
};

/// One resolved import: `importer` imports the file `imported`.
pub const Edge = struct {
    /// Borrowed from the semantic index.
    importer: []const u8,
    /// Owned workspace-relative path.
    imported: []u8,
    /// True when the edge was resolved through a named module in build.zig.
    through_module: bool,
};

/// One `@import("name")` of a module that is not a file path.
pub const NamedImport = struct {
    /// Borrowed from the semantic index.
    importer: []const u8,
    /// Borrowed from the semantic index.
    name: []const u8,
    /// True when build.zig gave the module a root file, so an edge exists.
    resolved: bool,
};

/// A file that reaches a changed file through imports.
pub const Importer = struct {
    file: []const u8,
    /// The file this importer imports on the way to the target; equals the
    /// target for a direct importer.
    via: []const u8,
    direct: bool,
    /// True when any import on the way was a named module resolved from
    /// build.zig text rather than a relative path read by the parser.
    through_module: bool,
};

/// Reports whether an import string names a file (relative path) rather than
/// a module.
pub fn isFileImport(imported: []const u8) bool {
    return std.mem.endsWith(u8, imported, ".zig") or std.mem.endsWith(u8, imported, ".zon");
}

/// Modules every compilation has without a build graph.
pub fn isBuiltinModule(name: []const u8) bool {
    return std.mem.eql(u8, name, "std") or std.mem.eql(u8, name, "builtin") or std.mem.eql(u8, name, "root");
}

/// Resolves a relative import against the importing file's directory into a
/// normalized workspace-relative path. Returns null when the import climbs out
/// of the workspace root. The caller owns the returned path.
pub fn resolveRelative(allocator: std.mem.Allocator, importer: []const u8, imported: []const u8) error{OutOfMemory}!?[]u8 {
    var parts = std.ArrayList([]const u8).empty;
    defer parts.deinit(allocator);
    if (std.fs.path.dirnamePosix(importer)) |dir| {
        var dir_parts = std.mem.tokenizeScalar(u8, dir, '/');
        while (dir_parts.next()) |part| {
            if (std.mem.eql(u8, part, ".")) continue;
            try parts.append(allocator, part);
        }
    }
    var import_parts = std.mem.tokenizeAny(u8, imported, "/\\");
    while (import_parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (parts.items.len == 0) return null;
            _ = parts.pop();
            continue;
        }
        try parts.append(allocator, part);
    }
    if (parts.items.len == 0) return null;
    return try std.mem.join(allocator, "/", parts.items);
}

/// Strips a leading `./` so a caller-supplied path compares equal to the
/// workspace-relative paths of the semantic index.
pub fn normalizeTarget(path: []const u8) []const u8 {
    var out = path;
    while (std.mem.startsWith(u8, out, "./")) out = out[2..];
    return out;
}

/// Reads the module roots `build.zig` states literally. A statement counts
/// when it contains `root_source_file = b.path("file")` and names the module
/// either directly (`addModule("name", ...)`) or through a local that is later
/// passed to `addImport("name", local)` or `.{ .name = "name", .module = local }`.
/// Computed roots (dependency modules, generated options, helper functions)
/// are not resolved; the caller reports those imports as unknown. The returned
/// slice is owned by the caller and its strings point into `source`.
pub fn moduleRoots(allocator: std.mem.Allocator, source: []const u8) error{OutOfMemory}![]ModuleRoot {
    var roots = std.ArrayList(ModuleRoot).empty;
    errdefer roots.deinit(allocator);
    var locals = std.ArrayList(ModuleRoot).empty;
    defer locals.deinit(allocator);

    // Commented-out code states no module root. The search runs over a copy
    // with comments blanked; offsets are kept, so results map back to `source`.
    const clean = try allocator.dupe(u8, source);
    defer allocator.free(clean);
    blankLineComments(clean);

    var statements = StatementIterator{ .source = clean };
    while (statements.next()) |statement| {
        const path = rootSourcePath(statement) orelse continue;
        if (quotedAfter(statement, "addModule(")) |name| try appendRoot(allocator, &roots, name, path);
        if (bindingName(statement)) |local| try locals.append(allocator, .{ .name = local, .path = path });
    }

    try appendBoundRoots(allocator, &roots, locals.items, clean, "addImport(\"", ",");
    try appendBoundRoots(allocator, &roots, locals.items, clean, ".name = \"", ", .module =");
    for (roots.items) |*root| {
        root.name = rebase(source, clean, root.name);
        root.path = rebase(source, clean, root.path);
    }
    return roots.toOwnedSlice(allocator);
}

/// Replaces every `//` comment (outside string and character literals) with
/// spaces up to its line end, keeping every other byte where it was.
fn blankLineComments(text: []u8) void {
    var i: usize = 0;
    while (i < text.len) {
        const byte = text[i];
        if (byte == '\\' and i + 1 < text.len and text[i + 1] == '\\') {
            // Multiline string literal line: its text is not a comment.
            i = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse text.len;
            continue;
        }
        if (byte == '"' or byte == '\'') {
            i = StatementIterator.skipQuoted(text, i, byte);
            continue;
        }
        if (byte == '/' and i + 1 < text.len and text[i + 1] == '/') {
            const end = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse text.len;
            @memset(text[i..end], ' ');
            i = end;
            continue;
        }
        i += 1;
    }
}

/// Maps a slice of `copy` to the same bytes of `original`, which has the same
/// length and the same bytes at every offset the slice covers.
fn rebase(original: []const u8, copy: []const u8, slice: []const u8) []const u8 {
    const offset = @intFromPtr(slice.ptr) - @intFromPtr(copy.ptr);
    return original[offset..][0..slice.len];
}

fn appendRoot(allocator: std.mem.Allocator, roots: *std.ArrayList(ModuleRoot), name: []const u8, path: []const u8) error{OutOfMemory}!void {
    if (name.len == 0 or path.len == 0) return;
    for (roots.items) |root| {
        if (std.mem.eql(u8, root.name, name) and std.mem.eql(u8, root.path, path)) return;
    }
    try roots.append(allocator, .{ .name = name, .path = normalizeTarget(path) });
}

/// Adds a root for every `<opener>NAME"<separator> LOCAL` in `source` whose
/// LOCAL was bound to a statement with a literal root file.
fn appendBoundRoots(
    allocator: std.mem.Allocator,
    roots: *std.ArrayList(ModuleRoot),
    locals: []const ModuleRoot,
    source: []const u8,
    opener: []const u8,
    separator: []const u8,
) error{OutOfMemory}!void {
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, source, cursor, opener)) |found| {
        const name_start = found + opener.len;
        cursor = name_start;
        const name_end = std.mem.indexOfScalarPos(u8, source, name_start, '"') orelse return;
        const name = source[name_start..name_end];
        var rest = std.mem.trimStart(u8, source[name_end + 1 ..], " \t\r\n");
        if (!std.mem.startsWith(u8, rest, separator)) continue;
        rest = std.mem.trimStart(u8, rest[separator.len..], " \t\r\n");
        var ident_len: usize = 0;
        while (ident_len < rest.len and isIdentifierByte(rest[ident_len])) ident_len += 1;
        const ident = rest[0..ident_len];
        if (ident.len == 0) continue;
        // `local.module("x")` or a call is a computed module, not the local.
        const after = std.mem.trimStart(u8, rest[ident_len..], " \t\r\n");
        if (after.len == 0 or (after[0] != ')' and after[0] != '}' and after[0] != ',')) continue;
        for (locals) |local| {
            if (std.mem.eql(u8, local.name, ident)) try appendRoot(allocator, roots, name, local.path);
        }
    }
}

fn isIdentifierByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

/// Returns the path literal of `root_source_file = <b>.path("...")` in one
/// statement, or null when the root is not a path literal.
fn rootSourcePath(statement: []const u8) ?[]const u8 {
    const key = std.mem.indexOf(u8, statement, "root_source_file") orelse return null;
    var rest = std.mem.trimStart(u8, statement[key + "root_source_file".len ..], " \t\r\n");
    if (rest.len == 0 or rest[0] != '=') return null;
    rest = std.mem.trimStart(u8, rest[1..], " \t\r\n");
    // Accept `b.path("x")` for any builder name; reject everything else.
    var ident_len: usize = 0;
    while (ident_len < rest.len and isIdentifierByte(rest[ident_len])) ident_len += 1;
    if (ident_len == 0) return null;
    rest = rest[ident_len..];
    const call = ".path(\"";
    if (!std.mem.startsWith(u8, rest, call)) return null;
    rest = rest[call.len..];
    const end = std.mem.indexOfScalar(u8, rest, '"') orelse return null;
    return rest[0..end];
}

/// Returns the string literal that directly follows `opener` in a statement.
fn quotedAfter(statement: []const u8, opener: []const u8) ?[]const u8 {
    const found = std.mem.indexOf(u8, statement, opener) orelse return null;
    const rest = std.mem.trimStart(u8, statement[found + opener.len ..], " \t\r\n");
    if (rest.len == 0 or rest[0] != '"') return null;
    const end = std.mem.indexOfScalarPos(u8, rest, 1, '"') orelse return null;
    return rest[1..end];
}

/// Returns the name a statement binds with `const` or `var`, if any.
fn bindingName(statement: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, statement, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimStart(u8, raw, " \t\r");
        const rest = if (std.mem.startsWith(u8, line, "const "))
            line["const ".len..]
        else if (std.mem.startsWith(u8, line, "var "))
            line["var ".len..]
        else
            continue;
        var len: usize = 0;
        while (len < rest.len and isIdentifierByte(rest[len])) len += 1;
        if (len == 0) return null;
        return rest[0..len];
    }
    return null;
}

/// Splits Zig source into `;`-terminated statements, ignoring `;` inside
/// string literals, character literals, and line comments.
const StatementIterator = struct {
    source: []const u8,
    index: usize = 0,

    fn next(self: *StatementIterator) ?[]const u8 {
        if (self.index >= self.source.len) return null;
        const start = self.index;
        var i = start;
        while (i < self.source.len) {
            const byte = self.source[i];
            if (byte == '/' and i + 1 < self.source.len and self.source[i + 1] == '/') {
                i = std.mem.indexOfScalarPos(u8, self.source, i, '\n') orelse self.source.len;
                continue;
            }
            if (byte == '\\' and i + 1 < self.source.len and self.source[i + 1] == '\\') {
                // Multiline string literal line: runs to the end of the line.
                i = std.mem.indexOfScalarPos(u8, self.source, i, '\n') orelse self.source.len;
                continue;
            }
            if (byte == '"' or byte == '\'') {
                i = skipQuoted(self.source, i, byte);
                continue;
            }
            if (byte == ';') {
                self.index = i + 1;
                return self.source[start..i];
            }
            i += 1;
        }
        self.index = self.source.len;
        return self.source[start..];
    }

    /// Returns the index just past the literal that opens at `open`. An
    /// unterminated literal ends at the end of its line.
    fn skipQuoted(source: []const u8, open: usize, quote: u8) usize {
        var i = open + 1;
        while (i < source.len) : (i += 1) {
            const byte = source[i];
            if (byte == '\\') {
                i += 1;
                continue;
            }
            if (byte == quote) return i + 1;
            if (byte == '\n') return i;
        }
        return source.len;
    }
};

/// File-level import graph of one semantic index.
pub const Graph = struct {
    allocator: std.mem.Allocator,
    edges: std.ArrayList(Edge) = .empty,
    named: std.ArrayList(NamedImport) = .empty,

    /// Builds the graph from the semantic index `imports` array. Records that
    /// are not objects, or lack `file`/`import`, are ignored.
    pub fn init(allocator: std.mem.Allocator, imports_value: std.json.Value, roots: []const ModuleRoot) error{OutOfMemory}!Graph {
        var graph = Graph{ .allocator = allocator };
        errdefer graph.deinit();
        const imports = switch (imports_value) {
            .array => |array| array,
            else => return graph,
        };
        for (imports.items) |item| {
            const obj = switch (item) {
                .object => |o| o,
                else => continue,
            };
            const importer = stringField(obj, "file") orelse continue;
            const imported = stringField(obj, "import") orelse continue;
            if (isFileImport(imported)) {
                const resolved = try resolveRelative(allocator, importer, imported) orelse continue;
                errdefer allocator.free(resolved);
                try graph.edges.append(allocator, .{ .importer = importer, .imported = resolved, .through_module = false });
                continue;
            }
            var resolved_any = false;
            for (roots) |root| {
                if (!std.mem.eql(u8, root.name, imported)) continue;
                // A module's own files may import the module by name; that is
                // not an edge between two files.
                if (std.mem.eql(u8, root.path, importer)) continue;
                const path = try allocator.dupe(u8, root.path);
                errdefer allocator.free(path);
                try graph.edges.append(allocator, .{ .importer = importer, .imported = path, .through_module = true });
                resolved_any = true;
            }
            try graph.named.append(allocator, .{ .importer = importer, .name = imported, .resolved = resolved_any });
        }
        return graph;
    }

    /// Releases the owned edge paths and both lists.
    pub fn deinit(self: *Graph) void {
        for (self.edges.items) |edge| self.allocator.free(edge.imported);
        self.edges.deinit(self.allocator);
        self.named.deinit(self.allocator);
        self.* = undefined;
    }

    /// Returns every file that reaches `target` through imports, nearest
    /// first. The caller frees the slice; its strings are borrowed.
    pub fn importersOf(self: *const Graph, allocator: std.mem.Allocator, target: []const u8) error{OutOfMemory}![]Importer {
        var found = std.ArrayList(Importer).empty;
        errdefer found.deinit(allocator);
        // Entry 0 is the target; entry n+1 corresponds to found[n].
        var visited = std.ArrayList([]const u8).empty;
        defer visited.deinit(allocator);
        try visited.append(allocator, target);
        var next: usize = 0;
        while (next < visited.items.len) : (next += 1) {
            const current = visited.items[next];
            const inherited = next > 0 and found.items[next - 1].through_module;
            for (self.edges.items) |edge| {
                if (!std.mem.eql(u8, edge.imported, current)) continue;
                if (containsString(visited.items, edge.importer)) continue;
                try visited.append(allocator, edge.importer);
                try found.append(allocator, .{
                    .file = edge.importer,
                    .via = current,
                    .direct = next == 0,
                    .through_module = inherited or edge.through_module,
                });
            }
        }
        return found.toOwnedSlice(allocator);
    }

    /// Returns the named modules `file` needs, directly or through the files
    /// it imports by relative path. A non-empty result means `zig test file`
    /// cannot compile on its own: only the build graph provides those
    /// modules. The caller frees the slice; its strings are borrowed.
    pub fn modulesNeededBy(self: *const Graph, allocator: std.mem.Allocator, file: []const u8) error{OutOfMemory}![]const []const u8 {
        var reached = std.ArrayList([]const u8).empty;
        defer reached.deinit(allocator);
        try reached.append(allocator, file);
        var next: usize = 0;
        while (next < reached.items.len) : (next += 1) {
            const current = reached.items[next];
            for (self.edges.items) |edge| {
                // A named module is compiled as its own module; only relative
                // imports become part of this file's compilation.
                if (edge.through_module) continue;
                if (!std.mem.eql(u8, edge.importer, current)) continue;
                if (containsString(reached.items, edge.imported)) continue;
                try reached.append(allocator, edge.imported);
            }
        }
        var names = std.ArrayList([]const u8).empty;
        errdefer names.deinit(allocator);
        for (self.named.items) |import| {
            if (isBuiltinModule(import.name)) continue;
            if (!containsString(reached.items, import.importer)) continue;
            if (containsString(names.items, import.name)) continue;
            try names.append(allocator, import.name);
        }
        return names.toOwnedSlice(allocator);
    }

    /// Returns the distinct named modules that no build.zig root resolved, in
    /// first-seen order. The caller frees the slice; its strings are borrowed.
    pub fn unresolvedModules(self: *const Graph, allocator: std.mem.Allocator) error{OutOfMemory}![]const []const u8 {
        var names = std.ArrayList([]const u8).empty;
        errdefer names.deinit(allocator);
        for (self.named.items) |import| {
            if (import.resolved or isBuiltinModule(import.name)) continue;
            if (containsString(names.items, import.name)) continue;
            try names.append(allocator, import.name);
        }
        return names.toOwnedSlice(allocator);
    }

    /// Returns the files that import the unresolved module `name`, in index
    /// order. The caller frees the slice; its strings are borrowed.
    pub fn importersOfModule(self: *const Graph, allocator: std.mem.Allocator, name: []const u8) error{OutOfMemory}![]const []const u8 {
        var files = std.ArrayList([]const u8).empty;
        errdefer files.deinit(allocator);
        for (self.named.items) |import| {
            if (!std.mem.eql(u8, import.name, name)) continue;
            if (containsString(files.items, import.importer)) continue;
            try files.append(allocator, import.importer);
        }
        return files.toOwnedSlice(allocator);
    }
};

fn containsString(items: []const []const u8, needle: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}
