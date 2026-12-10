//! Regression gate: every structured result of a tool that advertises an MCP
//! `outputSchema` must satisfy that schema. Official MCP SDK clients validate
//! `structuredContent` against `outputSchema` and reject the whole call on a
//! mismatch, so a drifted type is a hard client-facing failure.
//!
//! The table below drives the real manifest handlers (the same
//! `handlers.handlerFor` binding the server registers) against a temporary
//! workspace and checks each declared property's JSON type, array item types,
//! and required presence. A coverage test fails when a new output-schema tool
//! is added without a representative success case here.

const std = @import("std");
const mcp = @import("mcp");
const zigars = @import("../../root.zig");

const handlers = zigars.adapters.mcp.handlers;
const json_result = zigars.adapters.mcp.result;
const mcp_dependencies = zigars.adapters.mcp.dependencies;
const registry = zigars.adapters.mcp.registry;
const schema = zigars.adapters.mcp.schema;
const manifest = zigars.manifest;
const tooling = zigars.manifest.tooling;
const ports = zigars.app.ports;
const runtime_ports_mod = zigars.bootstrap.runtime_ports;
const workspace_mod = zigars.infra.workspace.workspace;

const App = zigars.bootstrap.runtime_state.App;
const RuntimePorts = runtime_ports_mod.RuntimePorts;
const RuntimeOptions = runtime_ports_mod.Options;
const Handler = registry.ToolHandler(*App);

/// Expected outcome of one conformance case. `any` accepts either outcome and
/// still validates the payload (used where the result depends on the host).
const Expect = enum { success, tool_error, any };

/// One handler invocation: tool id, JSON-encoded arguments, expected outcome.
const Case = struct {
    id: manifest.ToolId,
    args: []const u8,
    expect: Expect = .success,
};

/// Representative argument sets for every output-schema tool. Order matters
/// only for the stateful session cases (plan/apply before inspect/close).
const cases = [_]Case{
    .{ .id = .zigars_artifact_read, .args =
    \\{"path":".zigars-cache/artifacts/sample.json"}
    },
    .{ .id = .zigars_artifact_read, .args =
    \\{"path":".zigars-cache/artifacts/sample.json","mode":"compact"}
    },
    .{ .id = .zigars_artifact_read, .args =
    \\{"path":"missing.json"}
    , .expect = .tool_error },
    .{ .id = .zigars_artifact_read, .args =
    \\{"path":"../outside.json"}
    , .expect = .tool_error },
    .{ .id = .zigars_artifact_prune, .args =
    \\{"mode":"compact"}
    },
    .{ .id = .zigars_artifact_prune, .args =
    \\{"apply":true}
    },
    .{ .id = .zig_imports, .args =
    \\{}
    },
    .{ .id = .zig_imports, .args =
    \\{"output_format":"json"}
    },
    .{ .id = .zig_imports, .args =
    \\{"file":"src/main.zig"}
    },
    .{ .id = .zig_imports, .args =
    \\{"mode":"resolve","import":"root.zig","from":"src/main.zig"}
    },
    .{ .id = .zig_imports, .args =
    \\{"import":"std"}
    },
    .{ .id = .zig_imports, .args =
    \\{"mode":"file","file":"missing.zig"}
    , .expect = .tool_error },
    .{ .id = .zig_import_cycles, .args =
    \\{"limit":10}
    },
    .{ .id = .zig_test_name_resolve, .args =
    \\{"filters":"add,missing"}
    },
    .{ .id = .zig_test_fixture_inventory, .args =
    \\{"path":"src"}
    },
    .{ .id = .zig_safety_site_catalog, .args =
    \\{"path":"src/unsafe.zig"}
    },
    .{ .id = .zig_test_select, .args =
    \\{"symbol":"add"}
    },
    .{ .id = .zig_test_select, .args =
    \\{"mode":"symbol"}
    , .expect = .tool_error },
    .{ .id = .zig_test_select, .args =
    \\{"files":"src/root.zig","symbols":"add"}
    },
    .{ .id = .zig_test_select, .args =
    \\{"mode":"heuristic","files":"src/root.zig","symbols":"add"}
    },
    .{ .id = .zig_test_select, .args =
    \\{"mode":"semantic","diff":"--- a/src/root.zig\n+++ b/src/root.zig\n"}
    },
    .{ .id = .zig_module_surface, .args =
    \\{"path":"src/root.zig"}
    },
    .{ .id = .zig_symbol_dossier, .args =
    \\{"symbol":"Packet"}
    },
    .{ .id = .zigars_impact, .args =
    \\{"mode":"risk","files":"src/unsafe.zig","symbols":"cast","diff":"+return @ptrCast(ptr);"}
    },
    .{ .id = .zigars_impact, .args =
    \\{"files":"src/root.zig","symbols":"add"}
    },
    .{ .id = .zigars_impact, .args =
    \\{"mode":"heuristic","files":"src/root.zig","symbols":"add"}
    },
    .{ .id = .zig_insertion_sites, .args =
    \\{"topic":"packet","path":"src"}
    },
    .{ .id = .zig_io_migration_scan, .args =
    \\{"path":"src/unsafe.zig"}
    },
    .{ .id = .zig_io_migration_scan, .args =
    \\{"path":"src/unsafe.zig","migration":"0.16-0.17"}
    },
    .{ .id = .zig_io_migration_scan, .args =
    \\{"path":"src/unsafe.zig","migration":"0.14-0.15"}
    , .expect = .tool_error },
    .{ .id = .zig_io_migration_scan, .args =
    \\{"path":"missing.zig"}
    , .expect = .tool_error },
    .{ .id = .zig_leak_triage, .args =
    \\{"text":"error(gpa): memory address 0x10 leaked:\nsrc/unsafe.zig:19:40: 0x20 in leaky (test)\n"}
    },
    .{ .id = .zig_comptime_diagnose, .args =
    \\{"text":"src/main.zig:3:5: error: unable to evaluate comptime expression"}
    },
    .{ .id = .zig_memory_layout, .args =
    \\{"path":"src/unsafe.zig"}
    },
    .{ .id = .zig_memory_layout, .args =
    \\{"path":"src/unsafe.zig","measure":true,"timeout_ms":5000}
    , .expect = .any },
    .{ .id = .zig_unsafe_operations_audit, .args =
    \\{"path":"src/unsafe.zig"}
    },
    .{ .id = .zig_abi_layout_diff, .args =
    \\{"path":"src/unsafe.zig"}
    },
    .{ .id = .zigars_patch_session_preview, .args =
    \\{"edits":"[{\"file\":\"src/root.zig\",\"content\":\"pub const y = 2;\\n\"}]","goal":"conformance"}
    },
    .{ .id = .zigars_patch_session_preview, .args =
    \\{"edits":"[{\"file\":\"zig-out/generated.zig\",\"content\":\"x\"}]"}
    , .expect = .any },
    .{ .id = .zigars_patch_session_preview, .args =
    \\{"edits":"not json"}
    , .expect = .tool_error },
    .{ .id = .zig_zon_dep_sync, .args =
    \\{"dependency":"remote","timeout_ms":5000}
    },
    .{ .id = .zig_zon_dep_sync, .args =
    \\{"dependency":"absent"}
    , .expect = .tool_error },
    .{ .id = .zig_deps_add, .args =
    \\{"dependency":"newpath","path":"vendor/localdep"}
    },
    .{ .id = .zig_deps_add, .args =
    \\{"dependency":"applied","path":"vendor/localdep","apply":true}
    },
    .{ .id = .zig_deps_add, .args =
    \\{"dependency":"remote","url":"https://example.invalid/remote-1.0.0.tar.gz"}
    , .expect = .tool_error },
    .{ .id = .zig_deps_remove, .args =
    \\{"dependency":"localdep"}
    },
    .{ .id = .zig_deps_remove, .args =
    \\{"dependency":"absent"}
    , .expect = .tool_error },
    .{ .id = .zig_deps_upgrade, .args =
    \\{"dependency":"remote","url":"https://example.invalid/remote-2.0.0.tar.gz"}
    },
    .{ .id = .zig_dependency_migrate, .args =
    \\{"mode":"plan","dependency":"remote","migration_session_id":"conformance-mig","apply":true}
    },
    .{ .id = .zig_dependency_migrate, .args =
    \\{"mode":"inspect","migration_session_id":"conformance-mig"}
    },
    .{ .id = .zig_dependency_migrate, .args =
    \\{"mode":"close","migration_session_id":"conformance-mig","apply":true}
    },
    .{ .id = .zig_dependency_migrate, .args =
    \\{"mode":"inspect","migration_session_id":"missing-session"}
    , .expect = .tool_error },
    .{ .id = .zig_bench_regression_gate, .args =
    \\{"current":"parse: 120 ns\n","baseline":"parse: 100 ns\n","threshold_pct":5,"session_id":"conformance-gate","apply":true}
    },
    .{ .id = .zig_bench_regression_gate, .args =
    \\{"current":"bench-current.txt","baseline":"bench-baseline.txt"}
    },
    .{ .id = .zig_bench_regression_gate, .args =
    \\{"current":"missing.txt","baseline":"bench-baseline.txt"}
    , .expect = .tool_error },
};

/// Real manifest handlers bound exactly as `registration.registerTools` binds
/// them for the production runtime.
const bound_handlers = blk: {
    @setEvalBranchQuota(20_000);
    var out: [cases.len]Handler = undefined;
    for (cases, 0..) |case, index| out[index] = handlers.handlerFor(case.id, *App, RuntimePorts, RuntimeOptions);
    break :blk out;
};

/// Tools whose success payload needs an external command; their success case
/// runs below through the same adapter with a stubbed command-runner port.
const stubbed_success_tools = [_]manifest.ToolId{.zig_zon_dep_sync};

test "every output-schema tool has a conformance success case" {
    var covered: usize = 0;
    for (manifest.entries) |entry| {
        if (entry.meta.output_schema == null) continue;
        covered += 1;
        var found = std.mem.indexOfScalar(manifest.ToolId, &stubbed_success_tools, entry.id) != null;
        for (cases) |case| {
            if (case.id == entry.id and case.expect == .success) found = true;
        }
        if (!found) {
            std.debug.print("no conformance success case for output-schema tool {s}\n", .{entry.name});
            return error.MissingConformanceCase;
        }
    }
    try std.testing.expect(covered > 0);
    for (cases) |case| try std.testing.expect(manifest.entryFor(case.id).meta.output_schema != null);
}

test "real handler results conform to every declared outputSchema" {
    const allocator = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator);
    defer fixture.deinit();

    for (cases, bound_handlers) |case, handler| {
        const spec = manifest.entryFor(case.id).meta;
        // Mirror `handleToolsCall` (server/tool_call.zig): each call gets a fresh arena that is
        // released after the response is serialized. Runtime-owned state (the
        // App caches) still uses the leak-checking testing allocator.
        var call_arena = std.heap.ArenaAllocator.init(allocator);
        defer call_arena.deinit();
        const call_allocator = call_arena.allocator();
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, call_allocator, case.args, .{});
        const result = handler(&fixture.app, call_allocator, parsed) catch |err| {
            std.debug.print("{s} {s}: handler failed with {s}\n", .{ spec.name, case.args, @errorName(err) });
            return err;
        };
        try expectCaseOutcome(spec, case, result);
    }
}

test "argument validation errors conform to every declared outputSchema" {
    const allocator = std.testing.allocator;
    var unknown = std.json.ObjectMap.empty;
    defer unknown.deinit(allocator);
    try unknown.put(allocator, "zigars_conformance_unknown_argument", .{ .bool = true });

    for (manifest.entries) |entry| {
        const output_schema = entry.meta.output_schema orelse continue;
        const result = (try registry.validateToolArgs(allocator, entry.meta, .{ .object = unknown })) orelse {
            std.debug.print("{s}: unknown argument was not rejected\n", .{entry.name});
            return error.ExpectedArgumentError;
        };
        defer json_result.deinitToolResult(allocator, result);
        try std.testing.expect(result.is_error);
        try expectConforms(entry.name, output_schema.shape, result.structuredContent orelse return error.MissingStructuredContent);
    }
}

test "zig_zon_dep_sync success payload conforms with a stubbed zig fetch" {
    const allocator = std.testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator);
    defer fixture.deinit();

    var runtime_ports = RuntimePorts.init(&fixture.app, .{ .record_command_observability = true });
    runtime_ports.refreshDerivedPorts();
    var context = try runtime_ports.releaseWorkflowContext();
    var stub = FetchStub{};
    context.command_runner = stub.port();

    var call_arena = std.heap.ArenaAllocator.init(allocator);
    defer call_arena.deinit();
    const call_allocator = call_arena.allocator();
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, call_allocator,
        \\{"dependency":"remote","url":"https://example.invalid/remote-1.1.0.tar.gz","apply":true}
    , .{});
    const result = try mcp_dependencies.zigZonDepSync(call_allocator, context, parsed);
    try std.testing.expectEqual(@as(usize, 1), stub.calls);
    try std.testing.expectEqualStrings("zig_zon_dep_sync", result.structuredContent.?.object.get("kind").?.string);
    try std.testing.expectEqual(true, result.structuredContent.?.object.get("applied").?.bool);
    // The bare hash zig fetch printed now replaces the old one on disk.
    const zon_after = try fixture.tmp.dir.readFileAlloc(std.testing.io, "ws/build.zig.zon", allocator, .limited(1 << 20));
    defer allocator.free(zon_after);
    try std.testing.expect(std.mem.indexOf(u8, zon_after, ".hash = \"remote-1.1.0-BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB\",") != null);
    try std.testing.expect(std.mem.indexOf(u8, zon_after, "remote-1.0.0-AAAA") == null);
    try expectCaseOutcome(manifest.entryFor(.zig_zon_dep_sync).meta, .{ .id = .zig_zon_dep_sync, .args = "stubbed" }, result);
}

test "conformance checker rejects type drift the MCP SDK would reject" {
    const allocator = std.testing.allocator;
    var obj = std.json.ObjectMap.empty;
    defer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zig_import_cycles" });
    try expectConforms("fixture", .analysis_result, .{ .object = obj });

    // The pre-fix contract: limitations emitted as a scalar string.
    try obj.put(allocator, "limitations", .{ .string = "scalar limitation" });
    try std.testing.expectError(error.OutputFieldTypeMismatch, expectConformsQuiet(.analysis_result, .{ .object = obj }));

    // An array whose items do not match the declared item type.
    var items = std.json.Array.init(allocator);
    defer items.deinit();
    try items.append(.{ .integer = 1 });
    try obj.put(allocator, "limitations", .{ .array = items });
    try std.testing.expectError(error.OutputItemTypeMismatch, expectConformsQuiet(.analysis_result, .{ .object = obj }));

    // Null is not a string, and required fields must be present.
    try obj.put(allocator, "limitations", .{ .array = std.json.Array.init(allocator) });
    try obj.put(allocator, "resolution", .null);
    try std.testing.expectError(error.OutputFieldTypeMismatch, expectConformsQuiet(.analysis_result, .{ .object = obj }));
    _ = obj.orderedRemove("resolution");
    _ = obj.orderedRemove("kind");
    try std.testing.expectError(error.MissingRequiredOutputField, expectConformsQuiet(.analysis_result, .{ .object = obj }));
    try std.testing.expectError(error.StructuredContentNotObject, expectConformsQuiet(.analysis_result, .{ .string = "x" }));
}

/// Checks the success/error flag a case expects, then validates the payload.
fn expectCaseOutcome(spec: manifest.ToolMeta, case: Case, result: mcp.tools.ToolResult) !void {
    const shape = (spec.output_schema orelse return error.MissingOutputSchema).shape;
    switch (case.expect) {
        .success => if (result.is_error) {
            std.debug.print("{s} {s}: expected success, got tool error\n", .{ spec.name, case.args });
            return error.UnexpectedToolError;
        },
        .tool_error => if (!result.is_error) {
            std.debug.print("{s} {s}: expected a tool error, got success\n", .{ spec.name, case.args });
            return error.UnexpectedToolSuccess;
        },
        .any => {},
    }
    const content = result.structuredContent orelse {
        std.debug.print("{s} {s}: missing structuredContent\n", .{ spec.name, case.args });
        return error.MissingStructuredContent;
    };
    try expectConforms(spec.name, shape, content);
}

/// Validates `value` the way an MCP SDK client validates `structuredContent`:
/// object root, required properties present, declared property types, and
/// declared array item types. Prints the first mismatch for diagnosis.
fn expectConforms(tool_name: []const u8, shape: tooling.OutputSchemaShape, value: std.json.Value) !void {
    conformanceError(shape, value) catch |err| {
        std.debug.print("{s}: structuredContent violates {s} outputSchema ({s})\n", .{ tool_name, @tagName(shape), @errorName(err) });
        return err;
    };
}

/// `expectConforms` without diagnostics, for negative checker tests.
fn expectConformsQuiet(shape: tooling.OutputSchemaShape, value: std.json.Value) !void {
    return conformanceError(shape, value);
}

/// Returns the first schema violation in `value`, if any.
fn conformanceError(shape: tooling.OutputSchemaShape, value: std.json.Value) !void {
    if (value != .object) return error.StructuredContentNotObject;
    const obj = value.object;
    for (schema.outputFields(shape)) |field| {
        const present = obj.get(field.name) orelse {
            if (field.required) return error.MissingRequiredOutputField;
            continue;
        };
        if (!jsonTypeMatches(field.type, present)) return error.OutputFieldTypeMismatch;
        if (field.items) |item_type| {
            for (present.array.items) |item| {
                if (!jsonTypeMatches(item_type, item)) return error.OutputItemTypeMismatch;
            }
        }
    }
}

/// Mirrors JSON Schema primitive type matching for the projected type names.
fn jsonTypeMatches(type_name: []const u8, value: std.json.Value) bool {
    return switch (value) {
        .null => std.mem.eql(u8, type_name, "null"),
        .bool => std.mem.eql(u8, type_name, "boolean"),
        .integer => std.mem.eql(u8, type_name, "integer") or std.mem.eql(u8, type_name, "number"),
        .float, .number_string => std.mem.eql(u8, type_name, "number"),
        .string => std.mem.eql(u8, type_name, "string"),
        .array => std.mem.eql(u8, type_name, "array"),
        .object => std.mem.eql(u8, type_name, "object"),
    };
}

/// Command-runner stub that answers any command like a successful `zig fetch`.
const FetchStub = struct {
    calls: usize = 0,

    /// Exposes the stub through the app CommandRunner port.
    fn port(self: *FetchStub) ports.CommandRunner {
        return .{ .ptr = self, .vtable = &.{ .run = run } };
    }

    /// Returns the bare hash line `zig fetch` prints on Zig 0.16; nothing is
    /// owned by the caller.
    fn run(ptr: *anyopaque, _: std.mem.Allocator, _: ports.CommandRequest) ports.PortError!ports.CommandResult {
        const self: *FetchStub = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        return .{ .stdout = "remote-1.1.0-BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB\n" };
    }
};

/// Temporary workspace plus a runtime App wired to it. The configured Zig path
/// deliberately does not exist so no case can spawn a real toolchain or reach
/// the network; command-backed paths surface their structured failure instead.
/// Shared with merged_tool_tests.zig.
pub const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    app: App,

    /// Creates the workspace files and the App; `self` must not move afterward.
    pub fn init(self: *Fixture, allocator: std.mem.Allocator) !void {
        const io = std.testing.io;
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        for (fixture_dirs) |dir| try self.tmp.dir.createDirPath(io, dir);
        for (fixture_files) |file| try self.tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });

        const rel_base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", self.tmp.sub_path[0..] });
        defer allocator.free(rel_base);
        const base = try std.Io.Dir.cwd().realPathFileAlloc(io, rel_base, allocator);
        defer allocator.free(base);
        self.root = try std.fs.path.join(allocator, &.{ base, "ws" });
        errdefer allocator.free(self.root);

        self.app = .{
            .allocator = allocator,
            .io = io,
            .config = .{ .workspace = self.root, .zig_path = "zigars-conformance-missing-zig", .timeout_ms = 5_000 },
            .workspace = try workspace_mod.Workspace.init(allocator, io, self.root, null),
        };
    }

    /// Releases runtime caches, the workspace, and the temporary directory.
    /// Config strings are borrowed literals here, so `App.deinit` is not used.
    pub fn deinit(self: *Fixture) void {
        const allocator = self.app.allocator;
        self.app.analysis_cache.deinit(allocator);
        self.app.semantic_index_cache.deinit(allocator);
        self.app.toolchain_version_cache.deinit(allocator);
        self.app.toolchain_env_cache.deinit(allocator);
        self.app.zls.deinit(allocator);
        self.app.workspace.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

const fixture_dirs = [_][]const u8{
    "ws/src",
    "ws/vendor/localdep",
    "ws/.zigars-cache/artifacts",
};

const fixture_files = [_]struct { []const u8, []const u8 }{
    .{
        "ws/build.zig",
        \\const std = @import("std");
        \\
        \\pub fn build(b: *std.Build) void {
        \\    const exe = b.addExecutable(.{
        \\        .name = "demo",
        \\        .root_module = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = b.graph.host }),
        \\    });
        \\    b.installArtifact(exe);
        \\}
        \\
    },
    .{
        "ws/build.zig.zon",
        \\.{
        \\    .name = .demo,
        \\    .version = "0.0.0",
        \\    .fingerprint = 0x9a1c031b7d1948ea,
        \\    .minimum_zig_version = "0.16.0",
        \\    .dependencies = .{
        \\        .remote = .{
        \\            .url = "https://example.invalid/remote-1.0.0.tar.gz",
        \\            .hash = "remote-1.0.0-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        \\        },
        \\        .localdep = .{
        \\            .path = "vendor/localdep",
        \\        },
        \\    },
        \\    .paths = .{ "build.zig", "build.zig.zon", "src" },
        \\}
        \\
    },
    .{
        "ws/src/main.zig",
        \\const std = @import("std");
        \\const root = @import("root.zig");
        \\
        \\pub fn main() void {
        \\    _ = root.add(1, 2);
        \\}
        \\
    },
    .{
        "ws/src/root.zig",
        \\const std = @import("std");
        \\
        \\pub fn add(a: i32, b: i32) i32 {
        \\    return a + b;
        \\}
        \\
        \\test "add works" {
        \\    try std.testing.expectEqual(@as(i32, 3), add(1, 2));
        \\}
        \\
    },
    .{
        "ws/src/unsafe.zig",
        \\const std = @import("std");
        \\
        \\pub const Packet = extern struct {
        \\    tag: u8,
        \\    len: u32,
        \\    flags: u16,
        \\};
        \\
        \\pub fn cast(ptr: *anyopaque) *Packet {
        \\    return @ptrCast(@alignCast(ptr));
        \\}
        \\
        \\pub fn leaky(allocator: std.mem.Allocator) ![]u8 {
        \\    const buf = try allocator.alloc(u8, 16);
        \\    return buf;
        \\}
        \\
        \\pub fn unwrap(x: ?u8) u8 {
        \\    return x orelse unreachable;
        \\}
        \\
        \\pub fn oldIo() !void {
        \\    const stdout = std.io.getStdOut().writer();
        \\    try stdout.print("hi\n", .{});
        \\}
        \\
        \\test "packet cast" {
        \\    var packet = Packet{ .tag = 1, .len = 2, .flags = 3 };
        \\    try std.testing.expectEqual(@as(u8, 1), cast(&packet).tag);
        \\}
        \\
    },
    .{ "ws/vendor/localdep/root.zig", "pub const x = 1;\n" },
    .{ "ws/bench-baseline.txt", "parse: 100 ns\nrender: 200 ns\n" },
    .{ "ws/bench-current.txt", "parse: 130 ns\nrender: 190 ns\n" },
    .{ "ws/.zigars-cache/artifacts/sample.json", "{\"hello\":\"world\"}\n" },
};
