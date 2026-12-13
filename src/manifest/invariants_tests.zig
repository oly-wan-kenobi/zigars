//! Cross-cutting manifest invariant tests.
//!
//! Pins risk-flag consistency, apply-gate wire reachability, planning-policy
//! alignment, and group keyword coverage across every registered tool entry.
//! Each test documents a named finding from the review campaign so regressions
//! are traceable.

const std = @import("std");

test "manifest schema hints target declared fields and matching types" {
    for (manifest.entries) |entry| {
        for (entry.meta.input_schema.field_hints) |override| {
            const field = fieldByName(entry.meta.input_schema, override.field_name) orelse return error.ManifestHintForUnknownField;
            const hint = override.hint;
            if (hint.default_bool != null) try expectFieldType(entry.name, field, "boolean");
            if (hint.default_int != null or hint.minimum != null or hint.maximum != null) try expectFieldType(entry.name, field, "integer");
            if (hint.default_string != null or hint.enum_values.len > 0 or hint.path_kind != null) try expectFieldType(entry.name, field, "string");
        }
    }
}
test "resolved schema hints, including name-based defaults, match their field types" {
    // Regression: the name-based `hash` default (a zflame boolean) leaked a
    // `default: false` and a zflame description onto the string `hash` field
    // of zig_deps_add and zig_deps_upgrade. Check the hint every field
    // actually renders, not only explicit overrides.
    for (manifest.entries) |entry| {
        for (entry.meta.input_schema.fields) |field| {
            const hint = tooling.hintFor(entry.meta.input_schema, field);
            errdefer std.debug.print("{s}.{s} ({s}) has a hint for another type\n", .{ entry.name, field[0], field[1] });
            if (hint.default_bool != null) try expectFieldType(entry.name, field, "boolean");
            if (hint.default_int != null or hint.minimum != null or hint.maximum != null) try expectFieldType(entry.name, field, "integer");
            if (hint.default_string != null or hint.enum_values.len > 0 or hint.path_kind != null) try expectFieldType(entry.name, field, "string");
        }
    }
}

test "dependency hash inputs describe a package hash with no default" {
    const ids = [_]manifest.ToolId{ .zig_deps_add, .zig_deps_upgrade };
    for (ids) |id| {
        const spec = manifest.entryFor(id).meta.input_schema;
        const field = fieldByName(spec, "hash") orelse return error.MissingField;
        try std.testing.expectEqualStrings("string", field[1]);
        const hint = tooling.hintFor(spec, field);
        try std.testing.expect(hint.default_bool == null and hint.default_string == null and hint.default_int == null);
        try std.testing.expect(std.mem.indexOf(u8, hint.description, "zig fetch") != null);
        try std.testing.expect(std.mem.indexOf(u8, hint.description, "zflame") == null);
    }
    // The zflame renderers keep their boolean hash-coloring flag.
    const flame = manifest.entryFor(.zig_flamegraph).meta.input_schema;
    const flame_hash = tooling.hintFor(flame, fieldByName(flame, "hash") orelse return error.MissingField);
    try std.testing.expectEqual(@as(?bool, false), flame_hash.default_bool);
}

test "manifest side-effect metadata stays aligned with planning policy" {
    for (manifest.entries) |entry| {
        const risk = entry.risk;
        switch (entry.plan) {
            .apply_gated_mutation => {
                try std.testing.expect(risk.writes_require_apply);
                try std.testing.expect(risk.preview_by_default);
            },
            .workspace_artifact => try std.testing.expect(risk.writes_artifacts),
            .zls_request => |plan| if (plan.mutates_document_state) try std.testing.expect(risk.mutates_lsp_state),
            else => {},
        }
        if (risk.writes_source) {
            try std.testing.expect(risk.writes_require_apply);
            try std.testing.expect(risk.preview_by_default);
            try std.testing.expect(!manifest.readOnlyHintFor(entry.meta));
            // Idempotency is a per-tool declaration (types.ToolDefinition.idempotent):
            // a formatter is idempotent, an extract-by-line-range is not.
        }
        // A ZLS read request's document sync only refreshes zigars' in-memory
        // ZLS session (annotations.readOnlyHintFor); every other LSP-state
        // change, write, or process spawn rules out readOnlyHint.
        const zls_read = derivations.isZlsReadRequest(entry.plan);
        if (risk.writes_artifacts or risk.executes_project_code or risk.executes_user_command or (risk.mutates_lsp_state and !zls_read) or (risk.executes_backend and !zls_read)) {
            try std.testing.expect(!manifest.readOnlyHintFor(entry.meta));
        }
        if (!risk.writes_require_apply or !risk.preview_by_default) {
            if (risk.writes_source or risk.writes_artifacts or risk.executes_project_code or risk.executes_user_command or (risk.mutates_lsp_state and !zls_read)) {
                try std.testing.expect(manifest.destructiveHintFor(entry.meta));
            }
        }
    }
}
test "command and source execution unconditionally advertises destructiveHint" {
    // Capability dominates the apply-gate: any tool that executes a caller command,
    // executes project code, or writes source MUST advertise destructiveHint=true,
    // even when it is apply-gated and previews by default. The previous guard
    // suppressed this for the 15 gated execution tools, so this assertion fails on
    // pre-fix code (e.g. zig_libfuzzer_run / zig_format reported false).
    for (manifest.entries) |entry| {
        const risk = entry.risk;
        if (risk.executes_user_command or risk.executes_project_code or risk.writes_source) {
            try std.testing.expect(manifest.destructiveHintFor(entry.meta));
        }
    }
}
test "raw read_only never coexists with source writes or user-command execution" {
    // The raw read_only field is internal source-of-truth; keep it consistent with
    // the two capabilities that unambiguously contradict it. validateDefinition
    // enforces this at comptime; this test pins the runtime view across every
    // registered entry. On pre-fix code zig_matrix_check / zig_profile_run declared
    // read_only=true with executes_user_command=true, so this assertion fails there.
    //
    // writes_artifacts / mutates_lsp_state / executes_project_code are intentionally
    // not asserted here: the manifest sets raw read_only=true on tools carrying
    // those flags and the MCP hint is derived correctly by readOnlyHintFor.
    for (manifest.entries) |entry| {
        if (entry.meta.read_only) {
            try std.testing.expect(!entry.risk.writes_source);
            try std.testing.expect(!entry.risk.executes_user_command);
        }
    }
}
test "the 15 reviewed command-execution tools advertise destructiveHint" {
    // Acceptance pin for Finding 1: the exact arbitrary-command-execution tools
    // that previously reported destructiveHint=false (because they are apply-gated
    // and preview by default) must now report true. Named explicitly so a renamed
    // or recategorized tool cannot silently drop out of coverage.
    const reviewed = [_][]const u8{
        "zig_libfuzzer_run",   "zig_afl_run",           "zig_qemu_test",
        "zig_heaptrack_run",   "zig_valgrind_memcheck", "zig_callgrind_report",
        "zig_lldb_backtrace",  "zig_core_inspect",      "zig_objdump_summary",
        "zig_dwarfdump_check", "zig_symbolize",         "zig_coverage_run",
        "zig_bench_run",       "zig_samply_record",     "zig_tracy_capture",
    };
    for (reviewed) |name| {
        const meta = manifest.find(name) orelse return error.MissingReviewedTool;
        try std.testing.expect(manifest.destructiveHintFor(meta));
    }
}
test "caller-chosen output writers declare overwrites_files and advertise destructiveHint" {
    // An artifact writer whose `output` (or diff `intermediate`) is chosen by
    // the caller can replace an existing file there, so it is destructive even
    // when apply-gated. validateDefinition enforces the flag at comptime; this
    // pins the runtime view and names the S4 writers explicitly.
    for (manifest.entries) |entry| {
        if (entry.risk.overwrites_files) {
            try std.testing.expect(entry.risk.writes_artifacts or entry.risk.writes_source);
            try std.testing.expect(manifest.destructiveHintFor(entry.meta));
        }
        if (!(entry.risk.writes_artifacts or entry.risk.writes_source)) continue;
        for (entry.meta.input_schema.fields) |field| {
            if (std.mem.eql(u8, field[0], "output")) try std.testing.expect(entry.risk.overwrites_files);
        }
    }
    const reviewed = [_][]const u8{
        "zig_flamegraph",     "zig_flamegraph_diff",     "zig_analysis_graphs",
        "zig_toolchain_pin",  "zigars_dev_env_generate", "zigars_client_config_generate",
        "zig_sbom",           "zig_api_baseline_init",   "zig_coverage_baseline",
        "zig_bench_baseline", "zig_lint_baseline",       "zig_code_index_export",
    };
    for (reviewed) |name| {
        const meta = manifest.find(name) orelse return error.MissingReviewedTool;
        try std.testing.expect(manifest.riskFor(meta.id).overwrites_files);
        try std.testing.expect(manifest.destructiveHintFor(meta));
    }
}
test "apply-gated tools expose an apply boolean in their input schema" {
    // Acceptance pin for Finding 4: validateDefinition enforces this at comptime;
    // assert it at runtime so the wire-reachable apply gate stays observable.
    for (manifest.entries) |entry| {
        if (!entry.risk.writes_require_apply) continue;
        var has_apply_boolean = false;
        for (entry.meta.input_schema.fields) |field| {
            if (std.mem.eql(u8, field[0], "apply") and std.mem.eql(u8, field[1], "boolean")) has_apply_boolean = true;
        }
        try std.testing.expect(has_apply_boolean);
    }
}
test "manifest free-form args and output fields disclose runtime risk" {
    for (manifest.entries) |entry| {
        if (fieldByName(entry.meta.input_schema, "args") != null and runsFromRuntimeArguments(entry)) {
            try std.testing.expect(entry.risk.executes_backend or entry.risk.executes_project_code or entry.risk.executes_user_command);
        }
        if (fieldByName(entry.meta.input_schema, "output") != null and entry.group != .discovery) {
            try std.testing.expect(entry.risk.writes_artifacts);
        }
    }
}
test "public api diff text snapshots are not advertised as input paths" {
    const entry = manifest.findEntry("zig_api_check") orelse return error.MissingTool;
    const before = fieldByName(entry.meta.input_schema, "before") orelse return error.MissingField;
    const after = fieldByName(entry.meta.input_schema, "after") orelse return error.MissingField;
    try std.testing.expect(tooling.hintFor(entry.meta.input_schema, before).path_kind == null);
    try std.testing.expect(tooling.hintFor(entry.meta.input_schema, after).path_kind == null);
}
test "tool group keyword metadata covers each group once" {
    const field_names = comptime std.meta.fieldNames(manifest.ToolGroup);
    try std.testing.expectEqual(field_names.len, manifest.group_specs.len);
    inline for (field_names) |field_name| {
        var count: usize = 0;
        for (manifest.group_specs) |spec| {
            if (std.mem.eql(u8, manifest.groupName(spec.group), field_name)) {
                count += 1;
                try std.testing.expect(spec.keywords.len > 0);
            }
        }
        try std.testing.expectEqual(@as(usize, 1), count);
    }
}

const manifest = @import("mod.zig");
const tooling = @import("tooling.zig");
const types = @import("types.zig");
const derivations = @import("derivations.zig");

/// Returns the first schema field with the given name, or null when absent.
/// Used to probe optional schema slots (e.g. `apply`, `args`, `output`)
/// without asserting their presence upfront.
fn fieldByName(spec: tooling.SchemaSpec, name: []const u8) ?tooling.SchemaField {
    for (spec.fields) |field| {
        if (std.mem.eql(u8, field[0], name)) return field;
    }
    return null;
}

/// Returns true when the tool's plan executes a command that may be shaped by
/// runtime arguments, which implies the `args` field should be accompanied by
/// an execution risk flag in the tool definition.
fn runsFromRuntimeArguments(entry: manifest.ToolEntry) bool {
    return switch (entry.plan) {
        .exact_command, .dynamic_command, .workspace_artifact => true,
        else => false,
    };
}

/// Asserts that a schema field's JSON type string matches `expected`.
/// `tool_name` is accepted but unused; it remains in the signature so future
/// diagnostics can include the tool name without a signature change.
fn expectFieldType(tool_name: []const u8, field: tooling.SchemaField, expected: []const u8) !void {
    _ = tool_name;
    try std.testing.expectEqualStrings(expected, field[1]);
}

test "manifest timeout_ms fields advertise the one-hour maximum and long-running defaults" {
    const command_timeouts = @import("../domain/command_timeouts.zig");
    for (manifest.entries) |entry| {
        const field = fieldByName(entry.meta.input_schema, "timeout_ms") orelse continue;
        const hint = manifest.tooling.hintFor(entry.meta.input_schema, field);
        try std.testing.expectEqual(@as(?i64, 1), hint.minimum);
        try std.testing.expectEqual(@as(?i64, command_timeouts.max_timeout_ms), hint.maximum);
        switch (entry.timeout_class) {
            // The schema default is exactly the runtime per-tool default.
            .long_running => try std.testing.expectEqual(manifest.defaultTimeoutMsFor(entry.id), hint.default_int),
            .standard => {
                try std.testing.expect(manifest.defaultTimeoutMsFor(entry.id) == null);
                try std.testing.expect(hint.default_int == null);
            },
        }
    }
}

test "manifest timeout classes cover the slow build, test, and fetch tools" {
    const long_running = [_]manifest.ToolId{
        .zig_build,               .zig_test,                      .zig_translate_c,
        .zig_compile_error_index, .zig_explain_errors,            .zigars_validation_run,
        .zigars_validate_patch,   .zigars_patch_session_validate, .zig_build_events,
        .zig_test_events,         .zig_zon_dep_sync,              .zigars_job_start,
    };
    for (long_running) |id| {
        try std.testing.expectEqual(manifest.TimeoutClass.long_running, manifest.timeoutClassFor(id));
        try std.testing.expectEqual(@as(?i64, 300_000), manifest.defaultTimeoutMsFor(id));
    }
    const standard = [_]manifest.ToolId{ .zig_check, .zig_format, .zigars_doctor, .zigars_trust_report, .zig_env };
    for (standard) |id| {
        try std.testing.expectEqual(manifest.TimeoutClass.standard, manifest.timeoutClassFor(id));
        try std.testing.expect(manifest.defaultTimeoutMsFor(id) == null);
    }
    // Every tool that runs project code is long-running unless it opts out explicitly.
    for (manifest.entries) |entry| {
        if (entry.risk.executes_project_code) try std.testing.expectEqual(manifest.TimeoutClass.long_running, entry.timeout_class);
    }
}

test "retired tool ids stay unregistered and point at registered replacements" {
    // docs/tool-migration.md maps each retired id to its replacement call. A
    // retired id must never come back as a second entry point next to the
    // merged tool that replaced it, and its replacement call must be valid.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (manifest.migrations.retired_tools, 0..) |migration, index| {
        try std.testing.expect(manifest.find(migration.old) == null);
        try std.testing.expect(migration.note.len > 0);
        for (manifest.migrations.retired_tools[0..index]) |earlier| {
            try std.testing.expect(!std.mem.eql(u8, earlier.old, migration.old));
        }
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), migration.replacement_args, .{});
        try std.testing.expect(parsed == .object);
        const replacement = migration.replacement orelse {
            try std.testing.expectEqual(@as(usize, 0), parsed.object.count());
            continue;
        };
        const meta = manifest.find(replacement) orelse return error.MissingReplacementTool;
        var it = parsed.object.iterator();
        while (it.next()) |arg| {
            const field = fieldByName(meta.input_schema, arg.key_ptr.*) orelse return error.ReplacementArgumentNotAdvertised;
            if (arg.value_ptr.* == .string) {
                const hint = tooling.hintFor(meta.input_schema, field);
                if (hint.enum_values.len > 0) {
                    var listed = false;
                    for (hint.enum_values) |value| listed = listed or std.mem.eql(u8, value, arg.value_ptr.string);
                    try std.testing.expect(listed);
                }
            }
        }
    }
    try std.testing.expect(manifest.migrations.find("zig_pkg_search") != null);
    try std.testing.expect(manifest.migrations.find("zig_build") == null);
}

test "ids retired before the migration table keep their replacement calls" {
    // These 0.2.0 ids were merged away before the migration table existed, so
    // they once answered with a bare "Tool not found". Pin each replacement
    // call so a retired id never loses its migration again.
    const expected = [_]struct { old: []const u8, replacement: []const u8, args: []const u8 }{
        .{ .old = "zig_builtin_list_json", .replacement = "zig_builtin_list", .args = "{\"output_format\":\"json\"}" },
        .{ .old = "zig_builtin_doc_json", .replacement = "zig_builtin_doc", .args = "{\"output_format\":\"json\"}" },
        .{ .old = "zig_std_search_json", .replacement = "zig_std_search", .args = "{\"output_format\":\"json\"}" },
        .{ .old = "zig_std_item_json", .replacement = "zig_std_item", .args = "{\"output_format\":\"json\"}" },
        .{ .old = "zig_lang_ref_search_json", .replacement = "zig_lang_ref_search", .args = "{\"output_format\":\"json\"}" },
        .{ .old = "zig_import_graph_json", .replacement = "zig_imports", .args = "{\"mode\":\"graph\",\"output_format\":\"json\"}" },
        .{ .old = "zig_decl_summary_json", .replacement = "zig_decl_summary", .args = "{\"engine\":\"heuristic\",\"output_format\":\"json\"}" },
        .{ .old = "zig_coverage_map", .replacement = "zig_coverage", .args = "{\"mode\":\"map\"}" },
        .{ .old = "zig_coverage_diff", .replacement = "zig_coverage", .args = "{\"mode\":\"diff\"}" },
        .{ .old = "zig_coverage_budget_check", .replacement = "zig_coverage", .args = "{\"mode\":\"budget\"}" },
        .{ .old = "zigars_setup_elicit", .replacement = "zigars_setup_guidance", .args = "{\"topic\":\"setup\"}" },
        .{ .old = "zigars_profile_elicit", .replacement = "zigars_setup_guidance", .args = "{\"topic\":\"profile\"}" },
        .{ .old = "zigars_backend_elicit", .replacement = "zigars_setup_guidance", .args = "{\"topic\":\"backend\"}" },
    };
    for (expected) |want| {
        errdefer std.debug.print("retired id {s}\n", .{want.old});
        const migration = manifest.migrations.find(want.old) orelse return error.MissingMigration;
        try std.testing.expectEqualStrings(want.replacement, migration.replacement.?);
        try std.testing.expectEqualStrings(want.args, migration.replacement_args);
    }
}

test "every tool has a unique display title that differs from its id" {
    for (manifest.entries, 0..) |entry, index| {
        const title = entry.meta.title;
        errdefer std.debug.print("{s} has title \"{s}\"\n", .{ entry.name, title });
        try std.testing.expect(title.len > 0);
        try std.testing.expect(!std.mem.eql(u8, title, entry.name));
        for (manifest.entries[0..index]) |previous| {
            try std.testing.expect(!std.mem.eql(u8, previous.meta.title, title));
        }
    }
    // Core-profile tools carry hand-written titles; the rest are generated.
    try std.testing.expectEqualStrings("Go to Definition", manifest.entryFor(.zig_definition).meta.title);
    try std.testing.expectEqualStrings("Zig Build Graph", manifest.entryFor(.zig_build_graph).meta.title);
    try std.testing.expectEqualStrings("Zig I/O Migration Scan", comptime derivations.generatedTitle("zig_io_migration_scan"));
    try std.testing.expectEqualStrings("Zig SBOM", comptime derivations.generatedTitle("zig_sbom"));
}

test "every input field has a real description" {
    // The former name-based fallback ("Tool argument.") and generic selector
    // texts are gone; validateInputFields also rejects an empty description
    // at compile time.
    const generic = [_][]const u8{ "", "Tool argument.", "Tool-specific mode selector.", "Tool-specific format selector.", "Command name or argv text accepted by the specific tool." };
    for (manifest.entries) |entry| {
        for (entry.meta.input_schema.fields) |field| {
            const description = tooling.hintFor(entry.meta.input_schema, field).description;
            errdefer std.debug.print("{s}.{s} has a generic description\n", .{ entry.name, field[0] });
            for (generic) |text| try std.testing.expect(!std.mem.eql(u8, description, text));
        }
    }
}

test "bounded integer arguments advertise their documented bounds" {
    for (manifest.entries) |entry| {
        for (entry.meta.input_schema.fields) |field| {
            const hint = tooling.hintFor(entry.meta.input_schema, field);
            errdefer std.debug.print("{s}.{s} has wrong bounds\n", .{ entry.name, field[0] });
            const name = field[0];
            if (std.mem.eql(u8, name, "limit")) {
                try std.testing.expect(hint.minimum.? >= 1);
                try std.testing.expect(hint.maximum.? <= tooling.max_result_limit);
            }
            if (std.mem.eql(u8, name, "timeout_ms")) try std.testing.expectEqual(@as(?i64, 3_600_000), hint.maximum);
            if (std.mem.eql(u8, name, "max_bytes")) try std.testing.expectEqual(@as(?i64, tooling.max_read_bytes), hint.maximum);
            if (std.mem.eql(u8, name, "port")) {
                try std.testing.expectEqual(@as(?i64, 1), hint.minimum);
                try std.testing.expectEqual(@as(?i64, 65535), hint.maximum);
            }
            for ([_][]const u8{ "seconds", "threshold_pct", "expected_preimage_bytes", "action_index", "max_warnings", "max_regression_pct", "min_line_rate_bp", "min_changed_line_rate_bp" }) |bounded| {
                if (!std.mem.eql(u8, name, bounded)) continue;
                try std.testing.expect(hint.minimum != null);
                try std.testing.expect(hint.maximum != null);
            }
            // Advertised defaults sit inside the advertised bounds and enums.
            if (hint.default_int) |value| {
                if (hint.minimum) |minimum| try std.testing.expect(value >= minimum);
                if (hint.maximum) |maximum| try std.testing.expect(value <= maximum);
            }
            if (hint.default_string) |value| if (hint.enum_values.len > 0) {
                var found = false;
                for (hint.enum_values) |candidate| found = found or std.mem.eql(u8, candidate, value);
                try std.testing.expect(found);
            };
        }
    }
}

test "client and backend selectors share one value set" {
    for (manifest.entries) |entry| {
        for (entry.meta.input_schema.fields) |field| {
            const hint = tooling.hintFor(entry.meta.input_schema, field);
            errdefer std.debug.print("{s}.{s} uses a divergent value set\n", .{ entry.name, field[0] });
            if (std.mem.eql(u8, field[0], "client")) {
                try std.testing.expectEqual(tooling.client_names.len, hint.enum_values.len);
                for (tooling.client_names, hint.enum_values) |want, got| try std.testing.expectEqualStrings(want, got);
            }
            if (std.mem.eql(u8, field[0], "backend") and hint.enum_values.len > 0 and std.mem.eql(u8, hint.enum_values[0], "all")) {
                try std.testing.expectEqual(tooling.backend_selector_names.len, hint.enum_values.len);
                for (hint.enum_values) |value| try std.testing.expect(!std.mem.eql(u8, value, "diff_folded"));
            }
        }
    }
}

test "a pure_analysis plan is never combined with a process-starting risk" {
    // `pure_analysis` promises that calling the tool starts no process; a
    // tool that runs a backend, project code, or a caller command declares
    // that risk and a command plan instead, which also keeps it off the
    // read-only meta-call and the side workers. The handlers themselves are
    // held to the promise by src/testing/mcp/pure_analysis_process_tests.zig,
    // which runs every pure_analysis tool and fails when one spawns.
    for (manifest.entries) |entry| {
        errdefer std.debug.print("{s} declares a process-starting risk with a pure_analysis plan\n", .{entry.name});
        const starts_process = entry.risk.executes_backend or entry.risk.executes_project_code or entry.risk.executes_user_command;
        if (starts_process) try std.testing.expect(entry.plan != .pure_analysis);
    }

    // The reference and call-site scans confirm matches with ZLint.
    for ([_]manifest.ToolId{ .zig_semantic_refs, .zig_semantic_callers }) |id| {
        const entry = manifest.entryFor(id);
        errdefer std.debug.print("{s} must declare the ZLint backend it runs\n", .{entry.name});
        try std.testing.expect(entry.risk.executes_backend);
        try std.testing.expect(entry.plan == .dynamic_command);
        try std.testing.expect(!manifest.readOnlyHintFor(entry.meta));
        try std.testing.expect(!manifest.callableViaToolCall(id));
    }

    // The offline docs tools read the `zig env` snapshot and spawn nothing.
    for ([_]manifest.ToolId{ .zig_builtin_list, .zig_builtin_doc, .zig_std_search, .zig_std_item, .zig_lang_ref_search }) |id| {
        const entry = manifest.entryFor(id);
        errdefer std.debug.print("{s} must stay a process-free read-only tool\n", .{entry.name});
        try std.testing.expect(entry.plan == .pure_analysis);
        try std.testing.expect(!entry.risk.executes_backend and !entry.risk.executes_project_code and !entry.risk.executes_user_command);
        try std.testing.expect(manifest.readOnlyHintFor(entry.meta));
    }
}

test "ZLS tools that sync or query the session never overlap one another" {
    // The stdio dispatcher releases its runtime lock while a ZLS request waits
    // (src/infra/zls/client.zig), so resources/read, tasks/*, and read-only
    // side-worker calls can run meanwhile. That is safe only while every tool
    // that syncs documents, sends a ZLS request, or may restart ZLS is
    // cancellable (executes_backend): the dispatcher runs at most one such
    // call, never on a side worker. The ZLS-group tools a side worker may run
    // read only the diagnostics cache or the tracked-document map (each under
    // its own lock) and never sync, close, or restart; a new one must be
    // checked the same way. zig_document_close sends didClose and drops
    // tracked state, so it is cancellable like the other session-changing tools.
    const side_worker_zls_tools = [_][]const u8{ "zig_document_status", "zig_diagnostics_workspace" };
    for (manifest.entries) |entry| {
        errdefer std.debug.print("{s} breaks the ZLS concurrency invariant\n", .{entry.name});
        switch (entry.plan) {
            .zls_request => try std.testing.expect(entry.risk.executes_backend),
            else => {},
        }
        if (entry.group != .zls) continue;
        const cancellable = entry.risk.executes_backend or entry.risk.executes_project_code or entry.risk.executes_user_command;
        if (cancellable or !manifest.readOnlyHintFor(entry.meta)) continue;
        try std.testing.expect(entry.plan == .pure_analysis);
        for (side_worker_zls_tools) |name| {
            if (std.mem.eql(u8, name, entry.name)) break;
        } else return error.UnreviewedSideWorkerZlsTool;
    }
}
