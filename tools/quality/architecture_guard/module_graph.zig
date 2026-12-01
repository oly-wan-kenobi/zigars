//! Import resolution state for the hexagonal architecture guard: the
//! `ModuleMap` that resolves bare `@import("name")` targets through the
//! `addImport` wiring in build.zig (with the build-file line parsers it
//! needs), and the `ImportGraph` that accumulates `src/`-internal production
//! edges and reports the first dependency cycle.
const std = @import("std");
const cli_io = @import("../../common/cli_io.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

// Rule, layer, and token policy extracted to architecture_guard/policy.zig.
const policy = @import("policy.zig");
const ruleName = policy.ruleName;

// Path and source-text classification extracted to architecture_guard/classify.zig.
const classify = @import("classify.zig");
const normalizePath = classify.normalizePath;

/// Resolves bare module names (`@import("name")`) against the wiring declared
/// in `build.zig`. `addImport(name, b.path("…"))` pairs become a name→path map
/// so that named modules — the project's normal wiring idiom — are subject to
/// the same layering walls as relative `.zig` imports. A name that is wired to
/// a module outside `src/` (an external dependency, the generated build-options
/// module, a tests/ fixture) is recorded as `external`, distinct from a name
/// that was never wired at all.
pub const ModuleMap = struct {
    const Resolution = union(enum) {
        /// Wired to a `src/…` source file (already normalized, no `.zig` strip).
        src_path: []const u8,
        /// Wired to a module outside `src/` (external dependency, build options,
        /// tests fixture). Not subject to `src/` layering predicates.
        external,
    };

    /// One named module binding discovered from build wiring.
    const Entry = struct {
        name: []const u8,
        resolution: Resolution,
    };

    arena: std.heap.ArenaAllocator,
    entries: []Entry,

    /// Creates an empty map when `build.zig` cannot be read or parsed.
    pub fn empty(allocator: Allocator) ModuleMap {
        return .{ .arena = std.heap.ArenaAllocator.init(allocator), .entries = &.{} };
    }

    /// Releases all map storage.
    pub fn deinit(self: *ModuleMap) void {
        self.arena.deinit();
    }

    /// Looks up a named module import target.
    pub fn lookup(self: *const ModuleMap, name: []const u8) ?Resolution {
        for (self.entries) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry.resolution;
        }
        return null;
    }

    /// Parse `build.zig`. Two passes: first resolve module-variable bindings
    /// (`const x = b.createModule(.{ .root_source_file = b.path("…") })` and
    /// `addZigarsModule(...)` which wires `src/root.zig`), then resolve every
    /// `addImport("name", …)` to a path — either an inline `b.path("…")` within
    /// the call argument, or a previously-bound module variable.
    pub fn parse(allocator: Allocator, build_src: []const u8) !ModuleMap {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();

        var var_paths: std.ArrayList(Entry) = .empty;
        var entries: std.ArrayList(Entry) = .empty;

        var lines: std.ArrayList([]const u8) = .empty;
        defer lines.deinit(allocator);
        var line_it = std.mem.splitScalar(u8, build_src, '\n');
        while (line_it.next()) |line| try lines.append(allocator, line);

        // Pass 1: module-variable bindings.
        for (lines.items, 0..) |line, idx| {
            if (constBindingName(line)) |var_name| {
                if (lineDefinesZigarsModule(line)) {
                    try var_paths.append(a, .{ .name = try a.dupe(u8, var_name), .resolution = .{ .src_path = "src/root.zig" } });
                    continue;
                }
                if (lineOpensCreateOrAddModule(line)) {
                    if (findRootSourcePath(lines.items, idx)) |raw_path| {
                        try appendResolved(a, &var_paths, var_name, raw_path);
                    }
                }
            }
        }

        // Pass 2: addImport("name", …) targets.
        for (lines.items, 0..) |line, idx| {
            const after = importCallArgs(line) orelse continue;
            const name = after.name;
            if (pathLiteralIn(after.rest)) |raw_path| {
                try appendResolved(a, &entries, name, raw_path);
                continue;
            }
            if (lineOpensCreateOrAddModuleAfter(after.rest)) {
                if (findRootSourcePath(lines.items, idx)) |raw_path| {
                    try appendResolved(a, &entries, name, raw_path);
                    continue;
                }
            }
            if (identifierToken(after.rest)) |ref| {
                if (lookupEntry(var_paths.items, ref)) |res| {
                    try entries.append(a, .{ .name = try a.dupe(u8, name), .resolution = try dupeResolution(a, res) });
                    continue;
                }
            }
            // Wired to something we could not resolve to a src path: external.
            try entries.append(a, .{ .name = try a.dupe(u8, name), .resolution = .external });
        }

        return .{ .arena = arena, .entries = try entries.toOwnedSlice(a) };
    }

    /// Reads and parses `build.zig`, falling back to an empty map on failure.
    pub fn fromBuildFile(allocator: Allocator, io: Io) ModuleMap {
        const bytes = cli_io.readFileAlloc(allocator, io, "build.zig", 8 * 1024 * 1024) catch return ModuleMap.empty(allocator);
        defer allocator.free(bytes);
        return parse(allocator, bytes) catch ModuleMap.empty(allocator);
    }
};

/// Duplicates a module resolution into the arena allocator.
fn dupeResolution(a: Allocator, res: ModuleMap.Resolution) !ModuleMap.Resolution {
    return switch (res) {
        .src_path => |p| .{ .src_path = try a.dupe(u8, p) },
        .external => .external,
    };
}

/// Appends a module binding after normalizing its raw build path.
fn appendResolved(a: Allocator, list: *std.ArrayList(ModuleMap.Entry), name: []const u8, raw_path: []const u8) !void {
    const normalized = try normalizePath(a, raw_path);
    const resolution: ModuleMap.Resolution = if (std.mem.startsWith(u8, normalized, "src/"))
        .{ .src_path = normalized }
    else
        .external;
    try list.append(a, .{ .name = try a.dupe(u8, name), .resolution = resolution });
}

/// Looks up a module binding in a temporary parsed-entry slice.
fn lookupEntry(entries: []const ModuleMap.Entry, name: []const u8) ?ModuleMap.Resolution {
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry.resolution;
    }
    return null;
}

/// `    const foo = ...` → "foo" (the bound identifier), else null.
fn constBindingName(line: []const u8) ?[]const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const trimmed = std.mem.trimStart(u8, line, " \t");
    if (!std.mem.startsWith(u8, trimmed, "const ")) return null;
    const rest = trimmed["const ".len..];
    const end = std.mem.indexOfAny(u8, rest, " \t=:") orelse return null;
    const name = rest[0..end];
    if (name.len == 0) return null;
    return name;
}

/// Reports whether a build line opens the project root module helper.
fn lineDefinesZigarsModule(line: []const u8) bool {
    return std.mem.indexOf(u8, line, "addZigarsModule(") != null;
}

/// Reports whether a line opens a module construction call.
fn lineOpensCreateOrAddModule(line: []const u8) bool {
    return std.mem.indexOf(u8, line, "b.createModule(") != null or
        std.mem.indexOf(u8, line, "b.addModule(") != null;
}

/// Reports whether trailing call text opens an inline module construction.
fn lineOpensCreateOrAddModuleAfter(rest: []const u8) bool {
    return std.mem.indexOf(u8, rest, "b.createModule(") != null or
        std.mem.indexOf(u8, rest, "b.addModule(") != null;
}

/// Extract the `"name"` and the trailing text of an `X.addImport("name", REST)`
/// call. Returns null when the line is not such a call.
fn importCallArgs(line: []const u8) ?struct { name: []const u8, rest: []const u8 } {
    const marker = ".addImport(\"";
    const hit = std.mem.indexOf(u8, line, marker) orelse return null;
    const name_start = hit + marker.len;
    const name_end = std.mem.indexOfScalarPos(u8, line, name_start, '"') orelse return null;
    const name = line[name_start..name_end];
    if (name.len == 0) return null;
    // Skip the `",` after the name to the remaining argument text.
    var rest_start = name_end + 1;
    if (rest_start < line.len and line[rest_start] == ',') rest_start += 1;
    const rest = if (rest_start <= line.len) line[rest_start..] else "";
    return .{ .name = name, .rest = rest };
}

/// First `b.path("…")` literal in `text`, else null.
fn pathLiteralIn(text: []const u8) ?[]const u8 {
    const marker = "b.path(\"";
    const hit = std.mem.indexOf(u8, text, marker) orelse return null;
    const start = hit + marker.len;
    const end = std.mem.indexOfScalarPos(u8, text, start, '"') orelse return null;
    return text[start..end];
}

/// First `.root_source_file = b.path("…")` at or after `start_idx`, scanning
/// until the createModule/addModule argument closes (a line whose trimmed end
/// is `});` or `})` at the same nesting). Bounded look-ahead keeps it simple
/// and matches `zig fmt` output.
fn findRootSourcePath(lines: []const []const u8, start_idx: usize) ?[]const u8 {
    // Normalize and constrain path handling here before any downstream filesystem action.
    var idx = start_idx;
    var scanned: usize = 0;
    while (idx < lines.len and scanned < 8) : ({
        idx += 1;
        scanned += 1;
    }) {
        const line = lines[idx];
        if (std.mem.indexOf(u8, line, ".root_source_file") != null) {
            if (pathLiteralIn(line)) |p| return p;
        }
        if (scanned > 0) {
            const trimmed = std.mem.trim(u8, line, " \t");
            if (std.mem.eql(u8, trimmed, "});") or std.mem.eql(u8, trimmed, "})") or
                std.mem.endsWith(u8, trimmed, "}));"))
            {
                return null;
            }
        }
    }
    return null;
}

/// First bareword identifier token in `text` (used to resolve
/// `addImport("name", some_module_var)`), else null.
fn identifierToken(text: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < text.len and (text[i] == ' ' or text[i] == '\t')) : (i += 1) {}
    var end = i;
    while (end < text.len) : (end += 1) {
        const c = text[end];
        if (!std.ascii.isAlphanumeric(c) and c != '_') break;
    }
    if (end == i) return null;
    const token = text[i..end];
    // A `b` here is the build object (start of `b.path`/`b.createModule`), not
    // a module variable.
    if (std.mem.eql(u8, token, "b")) return null;
    return token;
}

/// Accumulates the `src/`-internal import graph across the whole tree so a
/// dependency cycle (`A → B → … → A`) can be reported. The per-file/per-line
/// walls cannot see cycles; this is the only whole-graph check (MEDIUM-6).
pub const ImportGraph = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    index_of: std.StringHashMapUnmanaged(usize) = .empty,
    nodes: std.ArrayListUnmanaged([]const u8) = .empty,
    edges: std.ArrayListUnmanaged(std.ArrayListUnmanaged(usize)) = .empty,

    /// Initializes an empty import graph.
    pub fn init(allocator: Allocator) ImportGraph {
        return .{ .allocator = allocator, .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    /// Releases graph nodes, edges, and lookup storage.
    pub fn deinit(self: *ImportGraph) void {
        self.arena.deinit();
    }

    /// Returns the stable graph index for `path`, creating a node if needed.
    fn nodeIndex(self: *ImportGraph, path: []const u8) !usize {
        // Keep this logic centralized so callers observe one consistent behavior path.
        if (self.index_of.get(path)) |idx| return idx;
        const a = self.arena.allocator();
        const owned = try a.dupe(u8, path);
        const idx = self.nodes.items.len;
        try self.nodes.append(a, owned);
        try self.edges.append(a, .empty);
        try self.index_of.put(a, owned, idx);
        return idx;
    }

    /// Adds a directed import edge, ignoring self-edges and duplicates.
    pub fn addEdge(self: *ImportGraph, from: []const u8, to: []const u8) !void {
        // Keep this logic centralized so callers observe one consistent behavior path.
        if (std.mem.eql(u8, from, to)) return;
        const a = self.arena.allocator();
        const from_idx = try self.nodeIndex(from);
        const to_idx = try self.nodeIndex(to);
        for (self.edges.items[from_idx].items) |existing| {
            if (existing == to_idx) return;
        }
        try self.edges.items[from_idx].append(a, to_idx);
    }

    /// DFS visitation state used by cycle detection.
    const DfsState = enum { unvisited, on_stack, done };

    /// DFS for a back edge; on the first cycle found, report the path and stop
    /// (one diagnostic is enough to fail CI and point at the loop).
    pub fn reportCycles(self: *ImportGraph, io: Io) !bool {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const n = self.nodes.items.len;
        if (n == 0) return true;
        const a = self.arena.allocator();
        const state = try a.alloc(DfsState, n);
        @memset(state, .unvisited);
        var stack: std.ArrayListUnmanaged(usize) = .empty;

        for (0..n) |start| {
            if (state[start] != .unvisited) continue;
            if (try self.dfs(io, start, state, &stack, a)) return false;
        }
        return true;
    }

    /// Visits one graph node and reports the first back edge encountered.
    fn dfs(
        self: *ImportGraph,
        io: Io,
        node: usize,
        state: []DfsState,
        stack: *std.ArrayListUnmanaged(usize),
        a: Allocator,
    ) !bool {
        // Keep this logic centralized so callers observe one consistent behavior path.
        state[node] = .on_stack;
        try stack.append(a, node);
        for (self.edges.items[node].items) |next| {
            if (state[next] == .on_stack) {
                try self.reportCycle(io, stack.items, next);
                return true;
            }
            if (state[next] == .unvisited) {
                if (try self.dfs(io, next, state, stack, a)) return true;
            }
        }
        _ = stack.pop();
        state[node] = .done;
        return false;
    }

    /// Emits a human-readable cycle path to stderr.
    fn reportCycle(self: *ImportGraph, io: Io, stack: []const usize, loop_start: usize) !void {
        // Keep this logic centralized so callers observe one consistent behavior path.
        var begin: usize = 0;
        for (stack, 0..) |idx, i| {
            if (idx == loop_start) {
                begin = i;
                break;
            }
        }
        var buffer: [4096]u8 = undefined;
        var writer = Io.File.stderr().writer(io, &buffer);
        try writer.interface.print("architecture guard [{s}] dependency cycle: ", .{ruleName(.import_cycle)});
        for (stack[begin..]) |idx| {
            try writer.interface.print("{s} -> ", .{self.nodes.items[idx]});
        }
        try writer.interface.print("{s}. Break the cycle by depending on a shared lower layer or a port. Verification: run `zig build architecture-guard`.\n", .{self.nodes.items[loop_start]});
        try writer.interface.flush();
    }
};
