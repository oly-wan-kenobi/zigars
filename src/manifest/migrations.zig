//! Retired tool ids and the call that replaces each one.
//!
//! Tools were merged into selector-driven tools (`mode`, `engine`, `format`)
//! or removed outright. This table is the machine-readable side of
//! docs/tool-migration.md: manifest tests pin every `old` id as unregistered
//! and every `replacement` as registered, and the artifact-hygiene gate checks
//! that the doc lists every `old` id. Metadata only; no runtime behavior.
const std = @import("std");

/// One retired tool id and where its callers should go instead.
pub const Migration = struct {
    /// Tool id that is no longer registered.
    old: []const u8,
    /// Registered tool that replaces it, or null when nothing does.
    replacement: ?[]const u8,
    /// Selector arguments to pass to `replacement`, as compact JSON (`{}` when none).
    replacement_args: []const u8 = "{}",
    /// One-line guidance for callers, also returned for unknown-tool calls.
    note: []const u8,
};

/// Every retired tool id, in docs/tool-migration.md order.
pub const retired_tools = [_]Migration{
    .{ .old = "zig_code_action_batch", .replacement = null, .note = "Removed: it never applied edits. Inspect actions with zig_code_actions and preview them one at a time with zig_code_action_preview." },
    .{ .old = "zig_pkg_search", .replacement = null, .note = "Removed: zigars never queries package registries. Preview a known dependency URL with zig_deps_add (no apply)." },
    .{ .old = "zig_pkg_info", .replacement = null, .note = "Removed: zigars never queries package registries. Preview a known dependency URL with zig_deps_add (no apply)." },
    .{ .old = "zig_pkg_versions", .replacement = null, .note = "Removed: zigars never queries package registries. Preview a known dependency URL with zig_deps_add (no apply)." },
    .{ .old = "zig_pkg_readme", .replacement = null, .note = "Removed: zigars never queries package registries or fetches READMEs." },
    .{ .old = "zig_zlint_sarif", .replacement = "zig_zlint", .replacement_args = "{\"format\":\"sarif\"}", .note = "Merged: zig_zlint returns SARIF 2.1.0 with format=sarif; the result kind is zig_zlint." },
    .{ .old = "zig_lint", .replacement = "zig_zwanzig", .replacement_args = "{\"format\":\"json\"}", .note = "Renamed: the zwanzig runner is zig_zwanzig so zig_lint_* stays the backend-agnostic lint family." },
    .{ .old = "zig_lint_sarif", .replacement = "zig_zwanzig", .replacement_args = "{\"format\":\"sarif\"}", .note = "Merged: zig_zwanzig runs zwanzig --format sarif with format=sarif." },
    .{ .old = "zig_lint_rules", .replacement = "zig_zwanzig_rules", .note = "Renamed: zwanzig rule listing is zig_zwanzig_rules." },
    .{ .old = "zig_semantic_index_refresh", .replacement = "zig_semantic_index_build", .replacement_args = "{\"refresh\":true}", .note = "Merged: zig_semantic_index_build rebuilds the cached parser-backed index with refresh=true." },
    .{ .old = "zig_import_graph", .replacement = "zig_imports", .replacement_args = "{\"mode\":\"graph\"}", .note = "Merged: zig_imports with mode=graph (the default without file or import) returns the heuristic workspace import graph; output_format=json still selects the JSON graph." },
    .{ .old = "zig_ast_imports", .replacement = "zig_imports", .replacement_args = "{\"mode\":\"file\"}", .note = "Merged: zig_imports with mode=file (implied by file) returns one file's parser-backed @import calls." },
    .{ .old = "zig_import_resolve", .replacement = "zig_imports", .replacement_args = "{\"mode\":\"resolve\"}", .note = "Merged: zig_imports with mode=resolve (implied by import) classifies one import name; the classification moved from kind to import_kind." },
    .{ .old = "zig_ast_tests", .replacement = "zig_test_discover", .replacement_args = "{\"engine\":\"ast\"}", .note = "Merged: zig_test_discover with engine=ast (implied by file) returns one file's parser-backed test declarations." },
    .{ .old = "zig_test_map", .replacement = "zig_test_discover", .replacement_args = "{\"engine\":\"heuristic\"}", .note = "Merged: zig_test_discover with engine=heuristic (the default without file) returns the workspace test map." },
    .{ .old = "zig_test_select_semantic", .replacement = "zig_test_select", .replacement_args = "{\"mode\":\"semantic\"}", .note = "Merged: zig_test_select with mode=semantic (the default without symbol) selects tests from parser-backed semantic impact." },
    .{ .old = "zig_test_for_symbol", .replacement = "zig_test_select", .replacement_args = "{\"mode\":\"symbol\"}", .note = "Merged: zig_test_select with mode=symbol (implied by symbol) ranks likely tests for one symbol." },
    .{ .old = "zig_impact_semantic", .replacement = "zigars_impact", .replacement_args = "{\"mode\":\"semantic\"}", .note = "Merged: zigars_impact defaults to the parser-backed semantic impact mode." },
    .{ .old = "zig_change_risk_audit", .replacement = "zigars_impact", .replacement_args = "{\"mode\":\"risk\"}", .note = "Merged: zigars_impact with mode=risk ranks the change with static scoring weights." },
    .{ .old = "zig_ast_decl_summary", .replacement = "zig_decl_summary", .replacement_args = "{\"engine\":\"ast\"}", .note = "Merged: zig_decl_summary defaults to the parser-backed std.zig.Ast engine." },
    .{ .old = "zig_public_api", .replacement = "zig_decl_summary", .replacement_args = "{\"engine\":\"heuristic\",\"public_only\":true}", .note = "Merged: zig_decl_summary with public_only=true lists only pub declarations; engine=heuristic keeps the old text output, engine=ast gives parser-backed results." },
    .{ .old = "zig_public_api_diff", .replacement = "zig_api_check", .replacement_args = "{\"mode\":\"git\"}", .note = "Merged: zig_api_check with mode=git compares a file at baseline_ref (or inline before text) with the workspace file (or inline after text)." },
    .{ .old = "zig_api_diff_baseline", .replacement = "zig_api_check", .replacement_args = "{\"mode\":\"baseline\"}", .note = "Merged: it was zig_api_check under another name; mode=baseline is the default." },
    .{ .old = "zig_workspace_symbol_cache", .replacement = "zig_semantic_index_build", .replacement_args = "{\"engine\":\"heuristic\"}", .note = "Merged: zig_semantic_index_build with engine=heuristic returns the line-scan declaration/import index; query still filters it." },
    .{ .old = "zig_diagnostics_all", .replacement = "zig_diagnostics", .note = "Merged: it was zig_diagnostics under another name (the same ZLS pull diagnostics with the ast-check fallback)." },
    .{ .old = "zig_failure_history", .replacement = "zigars_validation_history", .replacement_args = "{\"view\":\"failures\"}", .note = "Merged: zigars_validation_history with view=failures groups recurring validation failures from the same history records." },
    .{ .old = "zig_test_flake_history", .replacement = "zigars_validation_history", .replacement_args = "{\"view\":\"flakes\"}", .note = "Merged: zigars_validation_history with view=flakes lists recurrence-based flake candidates with the same confidence limits." },
    .{ .old = "zigars_profile_guidance", .replacement = "zigars_setup_guidance", .replacement_args = "{\"topic\":\"profile\"}", .note = "Merged: zigars_setup_guidance with topic=profile asks the same profile and toolchain-pin questions; the content and mode arguments were never read." },
    .{ .old = "zigars_backend_guidance", .replacement = "zigars_setup_guidance", .replacement_args = "{\"topic\":\"backend\"}", .note = "Merged: zigars_setup_guidance with topic=backend asks the same optional-backend questions; the backend and mode arguments were never read." },
    .{ .old = "zig_debug_frame_summary", .replacement = "zig_panic_trace_analyze", .replacement_args = "{\"mode\":\"frames\"}", .note = "Merged: zig_panic_trace_analyze with mode=frames summarizes the same debugger or symbolized stack frames." },
    .{ .old = "zig_sanitizer_fusion", .replacement = "zig_panic_trace_analyze", .replacement_args = "{\"mode\":\"sanitizer\"}", .note = "Merged: zig_panic_trace_analyze with mode=sanitizer fuses the same sanitizer or crash logs." },
    .{ .old = "zig_std_signature", .replacement = "zig_std_item", .replacement_args = "{\"mode\":\"signature\"}", .note = "Merged: zig_std_item with mode=signature returns the same stdlib signature evidence envelope from the same declaration scan." },
    .{ .old = "zig_langref_item", .replacement = "zig_lang_ref_search", .replacement_args = "{\"mode\":\"item\"}", .note = "Merged: zig_lang_ref_search with mode=item returns the same language-reference item evidence envelope." },
    .{ .old = "zig_project_docs_query", .replacement = "zig_docs_query", .note = "Merged: it was zig_docs_query under another name (same scope, autodoc, and limit arguments)." },
    .{ .old = "zigars_project_profile_v2", .replacement = "zigars_project_profile", .replacement_args = "{\"mode\":\"generate\"}", .note = "Merged: zigars_project_profile (mode=generate, the default) previews or writes the same validated profile v2 with apply=true." },
    .{ .old = "zigars_profile_read", .replacement = "zigars_project_profile", .replacement_args = "{\"mode\":\"read\"}", .note = "Merged: zigars_project_profile with mode=read reads a profile file with validation and preimage identity; path still selects the file." },
    .{ .old = "zigars_agent_guide_v2", .replacement = "zigars_agent_guide", .replacement_args = "{\"topic\":\"runtime\"}", .note = "Merged: zigars_agent_guide with topic=runtime returns the same runtime principles, core sequences, and next tools; client takes codex, claude, gemini, hermes, or generic." },
    .{ .old = "zigars_client_guide", .replacement = "zigars_agent_guide", .replacement_args = "{\"topic\":\"mcp\"}", .note = "Merged: zigars_agent_guide with topic=mcp returns the same MCP surface guidance; client takes codex, claude, gemini, hermes, or generic." },
    .{ .old = "zigars_metrics_v2", .replacement = "zigars_metrics", .replacement_args = "{\"view\":\"full\"}", .note = "Merged: zigars_metrics with view=full returns the same runtime metrics report with observability rings; the default view=summary is the counter summary." },
    .{ .old = "zigars_tool_index", .replacement = "zigars_capabilities", .replacement_args = "{\"view\":\"index\"}", .note = "Merged: zigars_capabilities with view=index (the default) returns the compact searchable index of groups, intents, and keywords." },
    .{ .old = "zigars_schema", .replacement = "zigars_capabilities", .replacement_args = "{\"view\":\"full\"}", .note = "Merged: zigars_capabilities with view=full returns the same full catalog; view=arguments returns only the argument schemas and risk metadata." },
    .{ .old = "zigars_capability_match", .replacement = "zigars_next_action", .replacement_args = "{\"mode\":\"match\"}", .note = "Merged: zigars_next_action with mode=match ranks manifest tools for the goal; pass error or diff text as goal." },
    .{ .old = "zigars_tool_sequence_plan", .replacement = "zigars_next_action", .replacement_args = "{\"mode\":\"sequence\"}", .note = "Merged: zigars_next_action with mode=sequence returns the ordered tool sequence and stop condition; pass error or diff text as goal." },
    .{ .old = "zigars_handoff_pack", .replacement = "zigars_session_snapshot", .replacement_args = "{\"handoff\":true}", .note = "Merged: zigars_session_snapshot with handoff=true wraps the same snapshot in the portable handoff pack with recommended next steps." },
    .{ .old = "zigars_project_notes", .replacement = "zigars_project_memory", .replacement_args = "{\"include_builtins\":false}", .note = "Merged: zigars_project_memory with include_builtins=false returns the same filtered project notes without the built-in policies." },
    .{ .old = "zigars_run_stream", .replacement = "zigars_job_start", .replacement_args = "{\"include_events\":true}", .note = "Merged: zigars_job_start runs the same allow-listed command and returns the first page of run events with include_events=true." },
    .{ .old = "zig_command_plan", .replacement = "zig_tool_plan", .note = "Merged: zig_tool_plan returns the same exact argv/cwd/timeout plan for command-backed tools (argv_exact=true) and the dispatch policy for every other tool instead of an unsupported answer." },
    .{ .old = "zig_code_action_apply", .replacement = "zig_code_action_preview", .note = "Renamed: it only ever previewed the selected ZLS code action and never wrote source." },
    .{ .old = "zig_builtin_list_json", .replacement = "zig_builtin_list", .replacement_args = "{\"output_format\":\"json\"}", .note = "Merged: zig_builtin_list with output_format=json returns the same structured builtin list." },
    .{ .old = "zig_builtin_doc_json", .replacement = "zig_builtin_doc", .replacement_args = "{\"output_format\":\"json\"}", .note = "Merged: zig_builtin_doc with output_format=json returns the same structured builtin search result; query and limit are unchanged." },
    .{ .old = "zig_std_search_json", .replacement = "zig_std_search", .replacement_args = "{\"output_format\":\"json\"}", .note = "Merged: zig_std_search with output_format=json returns the same structured stdlib source-scan result; query and limit are unchanged." },
    .{ .old = "zig_std_item_json", .replacement = "zig_std_item", .replacement_args = "{\"output_format\":\"json\"}", .note = "Merged: zig_std_item with output_format=json (and the default mode=matches) returns the same structured stdlib match list; name and limit are unchanged." },
    .{ .old = "zig_lang_ref_search_json", .replacement = "zig_lang_ref_search", .replacement_args = "{\"output_format\":\"json\"}", .note = "Merged: zig_lang_ref_search with output_format=json (and the default mode=search) returns the same structured language-reference result; query and limit are unchanged." },
    .{ .old = "zig_import_graph_json", .replacement = "zig_imports", .replacement_args = "{\"mode\":\"graph\",\"output_format\":\"json\"}", .note = "Merged: zig_imports with mode=graph and output_format=json returns the same heuristic workspace import graph as JSON; limit is unchanged." },
    .{ .old = "zig_decl_summary_json", .replacement = "zig_decl_summary", .replacement_args = "{\"engine\":\"heuristic\",\"output_format\":\"json\"}", .note = "Merged: zig_decl_summary with engine=heuristic and output_format=json returns the same line-scan declaration list as JSON; the default engine=ast returns parser-backed declarations instead." },
    .{ .old = "zig_coverage_map", .replacement = "zig_coverage", .replacement_args = "{\"mode\":\"map\"}", .note = "Merged: zig_coverage with mode=map (the default) normalizes the same coverage evidence; the result kind is still zig_coverage_map." },
    .{ .old = "zig_coverage_diff", .replacement = "zig_coverage", .replacement_args = "{\"mode\":\"diff\"}", .note = "Merged: zig_coverage with mode=diff compares the same current and baseline coverage; the result kind is still zig_coverage_diff." },
    .{ .old = "zig_coverage_budget_check", .replacement = "zig_coverage", .replacement_args = "{\"mode\":\"budget\"}", .note = "Merged: zig_coverage with mode=budget checks the same line-rate and changed-file budgets; the result kind is still zig_coverage_budget_check." },
    .{ .old = "zigars_setup_elicit", .replacement = "zigars_setup_guidance", .replacement_args = "{\"topic\":\"setup\"}", .note = "Removed alias: zigars_setup_guidance with topic=setup (the default) asks the same full setup question set; mode was never read." },
    .{ .old = "zigars_profile_elicit", .replacement = "zigars_setup_guidance", .replacement_args = "{\"topic\":\"profile\"}", .note = "Removed alias: zigars_setup_guidance with topic=profile asks the same profile and toolchain-pin questions; the content and mode arguments were never read." },
    .{ .old = "zigars_backend_elicit", .replacement = "zigars_setup_guidance", .replacement_args = "{\"topic\":\"backend\"}", .note = "Removed alias: zigars_setup_guidance with topic=backend asks the same optional-backend questions; the backend and mode arguments were never read." },
};

/// Returns the migration record for a retired tool id, or null when `name`
/// was never retired.
pub fn find(name: []const u8) ?Migration {
    for (retired_tools) |migration| {
        if (std.mem.eql(u8, migration.old, name)) return migration;
    }
    return null;
}
