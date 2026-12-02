//! Selector coverage for merged tools: every `mode`/`engine`/`format`/`view`/
//! `topic` value (or boolean selector) of a tool that replaced several retired
//! tools runs through the real manifest handler (bound as registration binds
//! it) against a temporary workspace, and its result must carry the surviving
//! tool id as `kind`, the selector echo, and the evidence contract of the
//! variant that ran. Unknown selector values must fail as structured argument
//! errors.

const std = @import("std");
const zigars = @import("../../root.zig");
const conformance = @import("output_schema_conformance_tests.zig");

const handlers = zigars.adapters.mcp.handlers;
const registry = zigars.adapters.mcp.registry;
const manifest = zigars.manifest;
const runtime_ports_mod = zigars.bootstrap.runtime_ports;

const App = zigars.bootstrap.runtime_state.App;
const Handler = registry.ToolHandler(*App);

/// One expected string at a dotted result path (`a.b.0.c`).
const Check = struct { []const u8, []const u8 };

/// One merged-tool call and the result fields it must produce.
const Case = struct {
    id: manifest.ToolId,
    args: []const u8,
    /// True when the call must fail as a structured tool error.
    expect_error: bool = false,
    checks: []const Check = &.{},
};

const cases = [_]Case{
    .{ .id = .zig_semantic_index_build, .args = "{}", .checks = &.{
        .{ "kind", "zig_semantic_index_build" },
        .{ "engine", "ast" },
        .{ "capability_tier", "parser_backed" },
    } },
    .{ .id = .zig_semantic_index_build, .args = "{\"engine\":\"ast\",\"refresh\":true}", .checks = &.{
        .{ "engine", "ast" },
        .{ "analysis_kind", "parser_backed_semantic_workspace_index" },
    } },
    .{ .id = .zig_semantic_index_build, .args = "{\"engine\":\"heuristic\",\"query\":\"add\"}", .checks = &.{
        .{ "kind", "zig_semantic_index_build" },
        .{ "engine", "heuristic" },
        .{ "capability_tier", "advisory_orientation" },
        .{ "analysis_kind", "cached_heuristic_symbol_import_scan" },
        .{ "matches.0.declaration.name", "add" },
    } },
    .{ .id = .zig_semantic_index_build, .args = "{\"engine\":\"bogus\"}", .expect_error = true, .checks = &.{
        .{ "field", "engine" },
    } },
    .{ .id = .zig_api_check, .args = "{\"file\":\"src/lib.zig\",\"content\":\"pub fn new() void {}\\n\",\"baseline\":\"{\\\"declarations\\\":[{\\\"name\\\":\\\"old\\\",\\\"kind\\\":\\\"fn\\\",\\\"signature\\\":\\\"pub fn old() void {}\\\"}]}\"}", .checks = &.{
        .{ "kind", "zig_api_check" },
        .{ "mode", "baseline" },
        .{ "removed.0.name", "old" },
    } },
    .{ .id = .zig_api_check, .args = "{\"mode\":\"git\",\"before\":\"pub fn oldName() void {}\\n\",\"after\":\"pub fn newName() void {}\\n\"}", .checks = &.{
        .{ "kind", "zig_api_check" },
        .{ "mode", "git" },
        .{ "analysis_kind", "heuristic_public_api_diff" },
        .{ "removed.0.name", "oldName" },
    } },
    .{ .id = .zig_api_check, .args = "{\"mode\":\"svn\"}", .expect_error = true, .checks = &.{
        .{ "field", "mode" },
    } },
    .{ .id = .zig_decl_summary, .args = "{\"file\":\"src/root.zig\"}", .checks = &.{
        .{ "kind", "zig_decl_summary" },
        .{ "engine", "ast" },
        .{ "capability_tier", "parser_backed" },
        .{ "declarations.1.name", "add" },
    } },
    .{ .id = .zig_decl_summary, .args = "{\"file\":\"src/root.zig\",\"engine\":\"heuristic\"}", .checks = &.{
        .{ "kind", "zig_decl_summary" },
        .{ "engine", "heuristic" },
        .{ "analysis_kind", "heuristic_declaration_scan" },
    } },
    .{ .id = .zig_decl_summary, .args = "{\"file\":\"src/root.zig\",\"engine\":\"heuristic\",\"public_only\":true,\"output_format\":\"json\"}", .checks = &.{
        .{ "kind", "zig_decl_summary" },
        .{ "engine", "heuristic" },
        .{ "analysis_kind", "heuristic_public_decl_scan" },
        .{ "declarations.0.text", "pub fn add(a: i32, b: i32) i32 {" },
    } },
    .{ .id = .zig_decl_summary, .args = "{\"file\":\"src/root.zig\",\"engine\":\"clang\"}", .expect_error = true, .checks = &.{
        .{ "field", "engine" },
    } },
    .{ .id = .zig_imports, .args = "{}", .checks = &.{
        .{ "kind", "zig_imports" },
        .{ "mode", "graph" },
        .{ "analysis_kind", "heuristic_import_graph" },
    } },
    .{ .id = .zig_imports, .args = "{\"file\":\"src/main.zig\"}", .checks = &.{
        .{ "kind", "zig_imports" },
        .{ "mode", "file" },
        .{ "capability_tier", "parser_backed" },
        .{ "imports.1.import", "root.zig" },
    } },
    .{ .id = .zig_imports, .args = "{\"import\":\"std\"}", .checks = &.{
        .{ "kind", "zig_imports" },
        .{ "mode", "resolve" },
        .{ "import_kind", "stdlib" },
        .{ "analysis_kind", "heuristic_import_resolve" },
    } },
    .{ .id = .zig_imports, .args = "{\"mode\":\"graph\",\"file\":\"src/main.zig\"}", .checks = &.{
        .{ "mode", "graph" },
    } },
    .{ .id = .zig_imports, .args = "{\"mode\":\"resolve\"}", .expect_error = true, .checks = &.{
        .{ "field", "import" },
    } },
    .{ .id = .zig_imports, .args = "{\"mode\":\"tree\"}", .expect_error = true, .checks = &.{
        .{ "field", "mode" },
    } },
    .{ .id = .zig_test_discover, .args = "{}", .checks = &.{
        .{ "kind", "zig_test_discover" },
        .{ "engine", "heuristic" },
        .{ "capability_tier", "advisory_orientation" },
        .{ "analysis_kind", "heuristic_test_declaration_scan" },
    } },
    .{ .id = .zig_test_discover, .args = "{\"file\":\"src/root.zig\"}", .checks = &.{
        .{ "kind", "zig_test_discover" },
        .{ "engine", "ast" },
        .{ "capability_tier", "parser_backed" },
        .{ "tests.0.name", "add works" },
    } },
    .{ .id = .zig_test_discover, .args = "{\"engine\":\"ast\"}", .expect_error = true, .checks = &.{
        .{ "field", "file" },
    } },
    .{ .id = .zig_test_discover, .args = "{\"engine\":\"zls\"}", .expect_error = true, .checks = &.{
        .{ "field", "engine" },
    } },
    .{ .id = .zig_test_select, .args = "{\"files\":\"src/root.zig\",\"symbols\":\"add\"}", .checks = &.{
        .{ "kind", "zig_test_select" },
        .{ "mode", "semantic" },
        .{ "capability_tier", "parser_backed" },
        .{ "fallback", "zig build test" },
    } },
    .{ .id = .zig_test_select, .args = "{\"mode\":\"heuristic\",\"files\":\"src/root.zig\",\"symbols\":\"add\"}", .checks = &.{
        .{ "kind", "zig_test_select" },
        .{ "mode", "heuristic" },
        .{ "analysis_kind", "heuristic_test_selection" },
        .{ "commands.0", "zig test src/root.zig" },
    } },
    .{ .id = .zig_test_select, .args = "{\"symbol\":\"add\"}", .checks = &.{
        .{ "kind", "zig_test_select" },
        .{ "mode", "symbol" },
        .{ "symbol", "add" },
        .{ "analysis_kind", "symbol_to_test_candidate_map" },
    } },
    .{ .id = .zig_test_select, .args = "{\"mode\":\"coverage\"}", .expect_error = true, .checks = &.{
        .{ "field", "mode" },
    } },
    .{ .id = .zigars_impact, .args = "{\"files\":\"src/root.zig\",\"symbols\":\"add\"}", .checks = &.{
        .{ "kind", "zigars_impact" },
        .{ "mode", "semantic" },
        .{ "analysis_kind", "parser_backed_semantic_impact" },
        .{ "capability_tier", "parser_backed" },
    } },
    .{ .id = .zigars_impact, .args = "{\"mode\":\"heuristic\",\"files\":\"src/root.zig\",\"symbols\":\"add\"}", .checks = &.{
        .{ "kind", "zigars_impact" },
        .{ "mode", "heuristic" },
        .{ "analysis_kind", "heuristic_import_symbol_test_scan" },
        .{ "limitations.0", "heuristic text/import scan; not semantic dependency proof" },
    } },
    .{ .id = .zigars_impact, .args = "{\"mode\":\"risk\",\"files\":\"src/root.zig\",\"symbols\":\"add\"}", .checks = &.{
        .{ "kind", "zigars_impact" },
        .{ "mode", "risk" },
        .{ "analysis_kind", "architecture_neutral_change_risk_audit" },
    } },
    .{ .id = .zigars_impact, .args = "{\"mode\":\"blast\"}", .expect_error = true, .checks = &.{
        .{ "field", "mode" },
    } },
    .{ .id = .zigars_validation_history, .args = "{\"history\":\"{\\\"ok\\\":true}\\n\"}", .checks = &.{
        .{ "kind", "zigars_validation_history" },
        .{ "view", "runs" },
        .{ "history_available", "true" },
    } },
    .{ .id = .zigars_validation_history, .args = "{\"view\":\"failures\",\"history\":\"{\\\"ok\\\":true}\\n\"}", .checks = &.{
        .{ "kind", "zigars_validation_history" },
        .{ "view", "failures" },
    } },
    .{ .id = .zigars_validation_history, .args = "{\"view\":\"flakes\"}", .checks = &.{
        .{ "kind", "zigars_validation_history" },
        .{ "view", "flakes" },
        .{ "confidence", "low" },
    } },
    .{ .id = .zigars_validation_history, .args = "{\"view\":\"timeline\"}", .expect_error = true, .checks = &.{
        .{ "field", "view" },
    } },
    .{ .id = .zigars_session_snapshot, .args = "{\"goal\":\"resume\"}", .checks = &.{
        .{ "kind", "zigars_session_snapshot" },
        .{ "handoff", "false" },
        .{ "goal", "resume" },
    } },
    .{ .id = .zigars_session_snapshot, .args = "{\"goal\":\"resume\",\"handoff\":true}", .checks = &.{
        .{ "kind", "zigars_session_snapshot" },
        .{ "handoff", "true" },
        .{ "portable", "true" },
        .{ "snapshot.kind", "zigars_session_snapshot" },
        .{ "snapshot.goal", "resume" },
    } },
    .{ .id = .zigars_project_memory, .args = "{\"content\":\"{\\\"category\\\":\\\"architecture\\\",\\\"title\\\":\\\"Gates\\\"}\\n\"}", .checks = &.{
        .{ "kind", "zigars_project_memory" },
        .{ "include_builtins", "true" },
        .{ "notes.0.title", "Gates" },
        .{ "built_in_project_policies.0.name", "generated_paths" },
    } },
    .{ .id = .zigars_project_memory, .args = "{\"include_builtins\":false,\"content\":\"{\\\"category\\\":\\\"architecture\\\",\\\"title\\\":\\\"Gates\\\"}\\n\"}", .checks = &.{
        .{ "kind", "zigars_project_memory" },
        .{ "include_builtins", "false" },
        .{ "notes.0.title", "Gates" },
    } },
    .{ .id = .zigars_next_action, .args = "{\"goal\":\"fix failing test\"}", .checks = &.{
        .{ "kind", "zigars_next_action" },
        .{ "mode", "route" },
        .{ "recommended_steps.0.tool", "zig_test_failure_triage" },
    } },
    .{ .id = .zigars_next_action, .args = "{\"mode\":\"match\",\"goal\":\"format zig code\",\"limit\":2}", .checks = &.{
        .{ "kind", "zigars_next_action" },
        .{ "mode", "match" },
        .{ "goal", "format zig code" },
    } },
    .{ .id = .zigars_next_action, .args = "{\"mode\":\"sequence\",\"goal\":\"resume handoff\"}", .checks = &.{
        .{ "kind", "zigars_next_action" },
        .{ "mode", "sequence" },
        .{ "sequence.0.tool", "zigars_session_snapshot" },
    } },
    .{ .id = .zigars_next_action, .args = "{\"mode\":\"guess\",\"goal\":\"x\"}", .expect_error = true, .checks = &.{
        .{ "field", "mode" },
    } },
    .{ .id = .zig_std_item, .args = "{\"name\":\"std.mem.eql\",\"mode\":\"bogus\"}", .expect_error = true, .checks = &.{
        .{ "field", "mode" },
    } },
    .{ .id = .zig_panic_trace_analyze, .args = "{\"content\":\"thread 1 panic: reached unreachable code\\n#0 0x1 in main src/main.zig:1\\n\"}", .checks = &.{
        .{ "kind", "zig_panic_trace_analyze" },
        .{ "mode", "panic" },
        .{ "failure_kind", "panic" },
        .{ "panic_message", "reached unreachable code" },
    } },
    .{ .id = .zig_panic_trace_analyze, .args = "{\"mode\":\"sanitizer\",\"content\":\"==1==ERROR: AddressSanitizer: heap-use-after-free\\n#0 0x1 in main src/main.zig:1\\n\"}", .checks = &.{
        .{ "kind", "zig_panic_trace_analyze" },
        .{ "mode", "sanitizer" },
        .{ "sanitizer", "asan" },
        .{ "failure_kind", "use_after_free" },
    } },
    .{ .id = .zig_panic_trace_analyze, .args = "{\"mode\":\"frames\",\"text\":\"frame #0: 0x0001 app`main at src/main.zig:4\\nframe #1: start\"}", .checks = &.{
        .{ "kind", "zig_panic_trace_analyze" },
        .{ "mode", "frames" },
    } },
    .{ .id = .zig_panic_trace_analyze, .args = "{\"mode\":\"lldb\",\"text\":\"x\"}", .expect_error = true, .checks = &.{
        .{ "field", "mode" },
    } },
    .{ .id = .zigars_setup_guidance, .args = "{}", .checks = &.{
        .{ "kind", "zigars_setup_guidance" },
        .{ "topic", "setup" },
        .{ "questions.1.id", "optional_backends" },
    } },
    .{ .id = .zigars_setup_guidance, .args = "{\"topic\":\"backend\"}", .checks = &.{
        .{ "kind", "zigars_setup_guidance" },
        .{ "topic", "backend" },
        .{ "questions.1.id", "optional_backends" },
    } },
    .{ .id = .zigars_setup_guidance, .args = "{\"topic\":\"profile\"}", .checks = &.{
        .{ "topic", "profile" },
        .{ "questions.1.id", "toolchain_pin" },
    } },
    .{ .id = .zigars_setup_guidance, .args = "{\"topic\":\"toolchain\"}", .expect_error = true, .checks = &.{
        .{ "field", "topic" },
    } },
    .{ .id = .zigars_metrics, .args = "{}", .checks = &.{
        .{ "kind", "zigars_metrics" },
        .{ "view", "summary" },
    } },
    .{ .id = .zigars_metrics, .args = "{\"view\":\"full\"}", .checks = &.{
        .{ "kind", "zigars_metrics" },
        .{ "view", "full" },
        .{ "backend_health_history.kind", "zigars_backend_health_history" },
    } },
    .{ .id = .zigars_metrics, .args = "{\"view\":\"verbose\"}", .expect_error = true, .checks = &.{
        .{ "field", "view" },
    } },
    .{ .id = .zigars_agent_guide, .args = "{\"client\":\"codex\"}", .checks = &.{
        .{ "kind", "zigars_agent_guide" },
        .{ "topic", "tools" },
        .{ "client", "codex" },
    } },
    .{ .id = .zigars_agent_guide, .args = "{\"topic\":\"runtime\"}", .checks = &.{
        .{ "kind", "zigars_agent_guide" },
        .{ "topic", "runtime" },
        .{ "task", "zig development" },
    } },
    .{ .id = .zigars_agent_guide, .args = "{\"topic\":\"mcp\",\"client\":\"claude\"}", .checks = &.{
        .{ "kind", "zigars_agent_guide" },
        .{ "topic", "mcp" },
        .{ "client", "claude" },
        .{ "supported_surfaces.0", "tools" },
    } },
    .{ .id = .zigars_agent_guide, .args = "{\"topic\":\"prompts\"}", .expect_error = true, .checks = &.{
        .{ "field", "topic" },
    } },
    .{ .id = .zigars_project_profile, .args = "{}", .checks = &.{
        .{ "kind", "zigars_project_profile" },
        .{ "mode", "generate" },
        .{ "applied", "false" },
        .{ "requires_apply", "true" },
        .{ "profile.generated_by", "zigars_project_profile" },
    } },
    .{ .id = .zigars_project_profile, .args = "{\"mode\":\"read\"}", .checks = &.{
        .{ "kind", "zigars_project_profile" },
        .{ "mode", "read" },
        .{ "exists", "false" },
    } },
    .{ .id = .zigars_project_profile, .args = "{\"mode\":\"read\",\"apply\":true}", .expect_error = true, .checks = &.{
        .{ "field", "apply" },
    } },
    .{ .id = .zigars_project_profile, .args = "{\"mode\":\"sync\"}", .expect_error = true, .checks = &.{
        .{ "field", "mode" },
    } },
    // The fixture has no Zig toolchain, so the std and langref lookups
    // themselves are covered by release_tests with fake scanners; only the
    // selector validation runs here.
    .{ .id = .zig_lang_ref_search, .args = "{\"query\":\"defer\",\"mode\":\"bogus\"}", .expect_error = true, .checks = &.{
        .{ "field", "mode" },
    } },
    // The fixture's zig path does not exist, so the job fails to spawn; the
    // result still reports the job, the selector echo, and the events page.
    .{ .id = .zigars_job_start, .args = "{\"command\":\"fmt-check\",\"file\":\"src/root.zig\",\"include_events\":true}", .checks = &.{
        .{ "kind", "zigars_job_start" },
        .{ "include_events", "true" },
        .{ "events.retention", "bounded_ring" },
    } },
    .{ .id = .zigars_job_start, .args = "{\"command\":\"fmt-check\",\"file\":\"src/root.zig\"}", .checks = &.{
        .{ "kind", "zigars_job_start" },
        .{ "include_events", "false" },
    } },
};

const bound_handlers = blk: {
    @setEvalBranchQuota(20_000);
    var out: [cases.len]Handler = undefined;
    for (cases, 0..) |case, index| out[index] = handlers.handlerFor(case.id, *App, runtime_ports_mod.RuntimePorts, runtime_ports_mod.Options);
    break :blk out;
};

test "merged tool selectors run the matching variant" {
    const allocator = std.testing.allocator;
    var fixture: conformance.Fixture = undefined;
    try fixture.init(allocator);
    defer fixture.deinit();

    for (cases, bound_handlers) |case, handler| {
        const name = manifest.entryFor(case.id).name;
        var call_arena = std.heap.ArenaAllocator.init(allocator);
        defer call_arena.deinit();
        const call_allocator = call_arena.allocator();
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, call_allocator, case.args, .{});
        // Handlers are called directly, as after registry argument validation;
        // invalid selector values must still be refused by the handler.
        const result = try handler(&fixture.app, call_allocator, parsed);
        if (result.is_error != case.expect_error) {
            std.debug.print("{s} {s}: is_error={} expected {}\n", .{ name, case.args, result.is_error, case.expect_error });
            return error.UnexpectedOutcome;
        }
        const content = result.structuredContent orelse return error.MissingStructuredContent;
        for (case.checks) |check| {
            const actual = valueAt(content, check[0]) orelse {
                std.debug.print("{s} {s}: missing {s}\n", .{ name, case.args, check[0] });
                return error.MissingResultField;
            };
            if (!matches(actual, check[1])) {
                std.debug.print("{s} {s}: {s} expected {s}\n", .{ name, case.args, check[0], check[1] });
                return error.UnexpectedResultField;
            }
        }
    }
}

test "merged tool selector arguments are advertised enums" {
    // Each selector-driven survivor advertises its selector as an optional
    // string enum, so registry validation rejects unknown values before the
    // handler runs. A selector without a fixed default (zig_imports infers
    // its mode from the other arguments) advertises none.
    const selectors = [_]struct { manifest.ToolId, []const u8, ?[]const u8 }{
        .{ .zig_semantic_index_build, "engine", "ast" },
        .{ .zig_zlint, "format", "json" },
        .{ .zig_zwanzig, "format", "json" },
        .{ .zig_api_check, "mode", "baseline" },
        .{ .zig_decl_summary, "engine", "ast" },
        .{ .zig_imports, "mode", null },
        .{ .zig_test_discover, "engine", null },
        .{ .zig_test_select, "mode", null },
        .{ .zigars_impact, "mode", "semantic" },
        .{ .zigars_validation_history, "view", "runs" },
        .{ .zigars_next_action, "mode", "route" },
        .{ .zig_std_item, "mode", "matches" },
        .{ .zig_lang_ref_search, "mode", "search" },
        .{ .zig_panic_trace_analyze, "mode", "panic" },
        .{ .zigars_setup_guidance, "topic", "setup" },
        .{ .zigars_capabilities, "view", "index" },
        .{ .zigars_metrics, "view", "summary" },
        .{ .zigars_agent_guide, "topic", "tools" },
        .{ .zigars_project_profile, "mode", "generate" },
    };
    for (selectors) |selector| {
        const meta = manifest.entryFor(selector[0]).meta;
        var found = false;
        for (meta.input_schema.fields) |field| {
            if (!std.mem.eql(u8, field[0], selector[1])) continue;
            found = true;
            try std.testing.expectEqualStrings("string", field[1]);
            try std.testing.expect(!field[2]);
            const hint = manifest.tooling.hintFor(meta.input_schema, field);
            try std.testing.expect(hint.enum_values.len >= 2);
            if (selector[2]) |default| {
                try std.testing.expectEqualStrings(default, hint.default_string.?);
            } else {
                try std.testing.expect(hint.default_string == null);
            }
        }
        try std.testing.expect(found);
    }
}

test "merged tool boolean selectors are advertised with their defaults" {
    // Survivors whose selector is a flag advertise it as an optional boolean
    // whose default reproduces the survivor's own former behavior.
    const selectors = [_]struct { manifest.ToolId, []const u8, bool }{
        .{ .zigars_job_start, "include_events", false },
        .{ .zigars_session_snapshot, "handoff", false },
        .{ .zigars_project_memory, "include_builtins", true },
    };
    for (selectors) |selector| {
        const meta = manifest.entryFor(selector[0]).meta;
        var found = false;
        for (meta.input_schema.fields) |field| {
            if (!std.mem.eql(u8, field[0], selector[1])) continue;
            found = true;
            try std.testing.expectEqualStrings("boolean", field[1]);
            try std.testing.expect(!field[2]);
            const hint = manifest.tooling.hintFor(meta.input_schema, field);
            try std.testing.expectEqual(selector[2], hint.default_bool.?);
        }
        try std.testing.expect(found);
    }
}

/// Compares a result value with an expected string; booleans match "true" or
/// "false" so boolean selector echoes can be checked like string selectors.
fn matches(actual: std.json.Value, expected: []const u8) bool {
    return switch (actual) {
        .string => |text| std.mem.eql(u8, text, expected),
        .bool => |flag| std.mem.eql(u8, expected, if (flag) "true" else "false"),
        else => false,
    };
}

/// Returns the value at a dotted path; numeric segments index arrays.
fn valueAt(root: std.json.Value, path: []const u8) ?std.json.Value {
    var current = root;
    var segments = std.mem.splitScalar(u8, path, '.');
    while (segments.next()) |segment| {
        current = switch (current) {
            .object => |obj| obj.get(segment) orelse return null,
            .array => |array| blk: {
                const index = std.fmt.parseInt(usize, segment, 10) catch return null;
                if (index >= array.items.len) return null;
                break :blk array.items[index];
            },
            else => return null,
        };
    }
    return current;
}
