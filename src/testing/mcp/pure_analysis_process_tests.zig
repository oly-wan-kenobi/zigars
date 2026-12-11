//! Regression gate for the manifest's "starts no process" promise.
//!
//! A tool whose plan is `pure_analysis` (and that declares no `executes_*`
//! risk) tells clients and the dispatcher that calling it starts nothing:
//! such a tool is advertised read-only, may be auto-approved, may run on a
//! side worker, and cannot be cancelled. This file drives the real manifest
//! handlers (the `handlers.handlerFor` binding the server registers) against a
//! temporary workspace whose configured executables all exist, and reads the
//! process registry's counter around every call: any process a handler starts
//! through the command runner is counted. A `pure_analysis` tool that starts
//! one fails the sweep; so does a new one that has no reviewed entry here once
//! it spawns. Tools that run a backend by design must declare it instead
//! (`executes_backend` and a command plan), which the last test pins for the
//! reference and call-site scans.

const std = @import("std");
const zigars = @import("../../root.zig");

const handlers = zigars.adapters.mcp.handlers;
const manifest = zigars.manifest;
const registry = zigars.adapters.mcp.registry;
const runtime_ports_mod = zigars.bootstrap.runtime_ports;
const shutdown = zigars.infra.process.shutdown;

const App = zigars.bootstrap.runtime_state.App;
const Fixture = @import("output_schema_conformance_tests.zig").Fixture;
const Handler = registry.ToolHandler(*App);

/// True when the manifest promises that calling the tool starts no process.
fn declaresNoProcess(entry: manifest.ToolEntry) bool {
    return entry.plan == .pure_analysis and
        !entry.risk.executes_backend and
        !entry.risk.executes_project_code and
        !entry.risk.executes_user_command;
}

/// Real handlers for every manifest tool, bound as registration binds them.
const bound_handlers = blk: {
    @setEvalBranchQuota(2_000_000);
    var out: [manifest.entries.len]Handler = undefined;
    for (manifest.entries, 0..) |entry, index| {
        out[index] = handlers.handlerFor(entry.id, *App, runtime_ports_mod.RuntimePorts, runtime_ports_mod.Options);
    }
    break :blk out;
};

/// Arguments that take a tool past its argument checks and into its work.
const Reviewed = struct { id: manifest.ToolId, args: []const u8 };

/// The offline docs tools: before the `zig env` snapshot they ran `zig env`
/// on every call.
const docs_cases = [_]Reviewed{
    .{ .id = .zig_builtin_list, .args = "{}" },
    .{ .id = .zig_builtin_list, .args = "{\"output_format\":\"json\"}" },
    .{ .id = .zig_builtin_doc, .args = "{\"query\":\"@intCast\"}" },
    .{ .id = .zig_std_search, .args = "{\"query\":\"ArrayList\"}" },
    .{ .id = .zig_std_item, .args = "{\"name\":\"std.ArrayList\"}" },
    .{ .id = .zig_lang_ref_search, .args = "{\"query\":\"comptime\"}" },
};

/// The scans that confirm their matches with ZLint.
const backend_scan_cases = [_]Reviewed{
    .{ .id = .zig_semantic_refs, .args = "{\"symbol\":\"add\"}" },
    .{ .id = .zig_semantic_callers, .args = "{\"symbol\":\"add\"}" },
};

/// Temp workspace and App whose configured executables all exist, so a spawn
/// attempt through any of them succeeds and is counted.
const Harness = struct {
    fixture: Fixture,

    fn init(self: *Harness) !void {
        const harmless = try harmlessExecutable();
        try self.fixture.init(std.testing.allocator);
        self.fixture.app.config.zig_path = harmless;
        self.fixture.app.config.zls_path = harmless;
        self.fixture.app.config.zlint_path = harmless;
        self.fixture.app.config.zwanzig_path = harmless;
        self.fixture.app.config.zflame_path = harmless;
        self.fixture.app.config.diff_folded_path = harmless;
    }

    fn deinit(self: *Harness) void {
        self.fixture.deinit();
    }

    /// Calls the tool's registered handler and returns how many processes the
    /// call started. A handler error counts as a call that started none.
    fn spawnsDuring(self: *Harness, id: manifest.ToolId, args_json: []const u8) !u64 {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const args = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), args_json, .{});
        const before = shutdown.registeredTotal();
        _ = bound_handlers[@backingInt(id)](&self.fixture.app, arena.allocator(), args) catch {};
        return shutdown.registeredTotal() - before;
    }
};

/// An executable that exits at once whatever its arguments are.
fn harmlessExecutable() ![]const u8 {
    for ([_][]const u8{ "/bin/true", "/usr/bin/true" }) |candidate| {
        std.Io.Dir.accessAbsolute(std.testing.io, candidate, .{}) catch continue;
        return candidate;
    }
    return error.SkipZigTest;
}

/// Arguments for a tool without a reviewed case: every required field, and
/// the optional ones that name a file, path, or symbol, get a plausible value
/// so the handler does not stop at its first argument check.
fn sampleArgs(allocator: std.mem.Allocator, entry: manifest.ToolEntry) ![]const u8 {
    var obj = std.json.ObjectMap.empty;
    for (entry.meta.input_schema.fields) |field| {
        const name = field[0];
        const value: std.json.Value = if (std.mem.eql(u8, field[1], "string"))
            .{ .string = sampleString(name) orelse if (field[2]) "main" else continue }
        else if (!field[2])
            continue
        else if (std.mem.eql(u8, field[1], "integer") or std.mem.eql(u8, field[1], "number"))
            .{ .integer = 1 }
        else if (std.mem.eql(u8, field[1], "boolean"))
            .{ .bool = false }
        else if (std.mem.eql(u8, field[1], "array"))
            .{ .array = std.json.Array.init(allocator) }
        else
            .{ .object = .empty };
        try obj.put(allocator, name, value);
    }
    return std.json.Stringify.valueAlloc(allocator, std.json.Value{ .object = obj }, .{});
}

/// A value for a well-known string argument name, or null for other names.
fn sampleString(name: []const u8) ?[]const u8 {
    const table = [_]struct { []const u8, []const u8 }{
        .{ "file", "src/main.zig" },
        .{ "path", "src/root.zig" },
        .{ "files", "src/root.zig" },
        .{ "symbol", "add" },
        .{ "symbols", "add" },
        .{ "query", "add" },
        .{ "name", "add" },
        .{ "target", "x86_64-linux" },
    };
    for (table) |pair| {
        if (std.mem.eql(u8, pair[0], name)) return pair[1];
    }
    return null;
}

test "the process counter sees a command a handler runs" {
    if (comptime !shutdown.supported) return error.SkipZigTest;
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();

    // zig_version runs `zig version`; here that is the harmless executable.
    try std.testing.expect(!declaresNoProcess(manifest.entryFor(.zig_version)));
    try std.testing.expect(try harness.spawnsDuring(.zig_version, "{}") > 0);
}

test "the offline docs tools start no process" {
    if (comptime !shutdown.supported) return error.SkipZigTest;
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();

    // Twice over: without any `zig env` snapshot, and after a command-running
    // tool made the server try to take one (the harmless executable prints
    // nothing, so the snapshot records a failure).
    for (0..2) |round| {
        for (docs_cases) |case| {
            const entry = manifest.entryFor(case.id);
            errdefer std.debug.print("{s} {s} started a process (round {d})\n", .{ entry.name, case.args, round });
            try std.testing.expect(declaresNoProcess(entry));
            try std.testing.expect(manifest.readOnlyHintFor(entry.meta));
            try std.testing.expectEqual(@as(u64, 0), try harness.spawnsDuring(case.id, case.args));
        }
        _ = try harness.spawnsDuring(.zig_version, "{}");
    }
}

test "no pure_analysis tool starts a process" {
    if (comptime !shutdown.supported) return error.SkipZigTest;
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var checked: usize = 0;
    var offenders: usize = 0;
    for (manifest.entries) |entry| {
        if (!declaresNoProcess(entry)) continue;
        checked += 1;
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const sampled = try sampleArgs(arena.allocator(), entry);
        for ([_][]const u8{ "{}", sampled }) |args| {
            const spawned = try harness.spawnsDuring(entry.id, args);
            if (spawned == 0) continue;
            offenders += 1;
            std.debug.print("{s} is declared pure_analysis but started {d} process(es) with {s}\n", .{ entry.name, spawned, args });
        }
    }
    try std.testing.expect(checked > 50);
    try std.testing.expectEqual(@as(usize, 0), offenders);
}

test "the ZLint-confirmed scans run their backend and declare it" {
    if (comptime !shutdown.supported) return error.SkipZigTest;
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();

    for (backend_scan_cases) |case| {
        const entry = manifest.entryFor(case.id);
        errdefer std.debug.print("{s} {s}\n", .{ entry.name, case.args });
        // The handler really starts a process ...
        try std.testing.expect(try harness.spawnsDuring(case.id, case.args) > 0);
        // ... so the manifest must say so: not read-only, not callable
        // through the read-only meta-call, never on a side worker.
        try std.testing.expect(entry.risk.executes_backend);
        try std.testing.expect(!declaresNoProcess(entry));
        try std.testing.expect(!manifest.readOnlyHintFor(entry.meta));
        try std.testing.expect(!manifest.callableViaToolCall(case.id));
    }
}
