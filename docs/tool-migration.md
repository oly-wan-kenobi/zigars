# Tool Migration

zigars merged overlapping static-analysis, lint, semantic, test, discovery,
agent-workflow, docs, and runtime tools into fewer tools that take a selector
argument (`mode`, `engine`, `format`, `output_format`, `view`, or `topic`, or a
boolean such as `include_events`), renamed tools whose names misdescribed them,
and removed stub tools that could never return real data. This is a breaking
change to the MCP tool surface: the old tool ids are no longer registered. A
`tools/call` for a retired id still fails with the JSON-RPC `-32602` "Tool not
found" error, but the message names the replacement call and `error.data`
carries it as `retired_tool`, `replacement`, `replacement_arguments`, and
`note`, plus `migration_guide` (`docs/tool-migration.md`, this page), so a
client can retry without reading this page. `zigars_tool_call` with a retired
`name` answers with a `retired_tool` argument error that carries the same
fields.

The manifest tool count drops from 316 at 0.2.0 to 260 (61 ids retired, 5
added); with the `zigars_tool_search` and `zigars_tool_call` meta-tools that
every profile registers, `--profile full` registers 262 tools. Under the
default `core` profile some replacements are
registered only by `standard` or `full`; `zigars_tool_search` names the
smallest profile for each, and `zigars_tool_call` runs the read-only ones.
Use the table below to rewrite each old call. Arguments not listed in the "Replacement call" column
keep their old names and meaning. Every merged tool validates its selector
argument and rejects unknown values with an argument error that names the
accepted values.

## Merged tools at a glance

Each merged tool reports its own id as the result `kind` and echoes the
selector value that ran (`mode`, `engine`, `format`, `view`, `topic`, or the
boolean selector). The default text output of `zig_std_item` and
`zig_lang_ref_search` carries only `kind` and `text`; their JSON and
evidence-envelope results echo `mode`. Selectors marked "inferred" have no
fixed default: an omitted value follows the other arguments.

- `zig_decl_summary` `engine`: `ast` (default), `heuristic`; plus
  `public_only`.
- `zig_imports` `mode` (inferred): `graph`, `file` (when `file` is set),
  `resolve` (when `import` is set).
- `zig_test_discover` `engine` (inferred): `heuristic`, `ast` (when `file` is
  set).
- `zig_test_select` `mode` (inferred): `semantic`, `heuristic`, `symbol` (when
  `symbol` is set).
- `zigars_impact` `mode`: `semantic` (default), `heuristic`, `risk`.
- `zig_api_check` `mode`: `baseline` (default), `git`.
- `zig_semantic_index_build` `engine`: `ast` (default), `heuristic`; plus
  `refresh` and `query`.
- `zig_zlint` and `zig_zwanzig` `format`: `json` (default), `sarif`.
- `zigars_capabilities` `view`: `index` (default), `arguments`, `planning`,
  `contracts`, `full`.
- `zigars_metrics` `view`: `summary` (default), `full`.
- `zigars_agent_guide` `topic`: `tools` (default), `runtime`, `mcp`.
- `zigars_project_profile` `mode`: `generate` (default), `read`.
- `zigars_next_action` `mode`: `route` (default), `match`, `sequence`.
- `zig_std_item` `mode`: `matches` (default), `signature`.
- `zig_lang_ref_search` `mode`: `search` (default), `item`.
- `zigars_validation_history` `view`: `runs` (default), `failures`, `flakes`.
- `zig_panic_trace_analyze` `mode`: `panic` (default), `sanitizer`, `frames`.
- `zigars_setup_guidance` `topic`: `setup` (default), `profile`, `backend`.
- `zig_coverage` `mode`: `map` (default), `diff`, `budget`. Unlike the other
  merged tools, its results keep the per-operation `kind`
  (`zig_coverage_map`, `zig_coverage_diff`, `zig_coverage_budget_check`).
- `output_format`: `text` (default), `json` on `zig_builtin_list`,
  `zig_builtin_doc`, `zig_std_search`, `zig_std_item`, `zig_lang_ref_search`,
  `zig_imports` (`mode: "graph"`), and `zig_decl_summary`
  (`engine: "heuristic"`); `json` returns the payload of the former `*_json`
  tool, which for the five docs tools carries no `kind`.
- `zigars_job_start` `include_events` (default `false`).
- `zigars_session_snapshot` `handoff` (default `false`).
- `zigars_project_memory` `include_builtins` (default `true`).
- `zig_tool_plan` absorbs `zig_command_plan`, `zig_diagnostics` absorbs
  `zig_diagnostics_all`, and `zig_docs_query` absorbs
  `zig_project_docs_query`, with no new argument.
- `zig_code_action_apply` is renamed `zig_code_action_preview`.

## Removed and renamed tools

| Old tool and arguments | Replacement call | Notes |
| --- | --- | --- |
| `zig_code_action_batch` `{}` | none (removed) | It always reported an unavailable or unsupported state and never applied edits. Inspect actions with `zig_code_actions` and preview them one at a time with `zig_code_action_preview`. |
| `zig_pkg_search` `{query, url, provider, offline, limit}` | none (removed) | zigars never contacted a package registry: the `zigistry` provider always answered `unavailable`, and the `direct` provider only echoed the URL it was given. Take candidate URLs from the project and preview them with `zig_deps_add` (no `apply`). |
| `zig_pkg_info` `{name, url, query, provider, offline}` | none (removed) | Same as `zig_pkg_search`. |
| `zig_pkg_versions` `{name, url, query, provider, offline}` | none (removed) | Same as `zig_pkg_search`; the only "version" it returned was the `?ref=` or `#fragment` of the URL you passed. |
| `zig_pkg_readme` `{name, url, query, provider, offline}` | none (removed) | It never fetched a README (`readme` was always empty or null). |
| `zig_zlint_sarif` `{path, config, rules, args, timeout_ms}` | `zig_zlint` `{"format":"sarif", path, config, rules, args, timeout_ms}` | Result `kind` is now `zig_zlint`, with `format: "sarif"` and the same `sarif` object. |
| `zig_lint` `{path, rules_do, rules_skip, config, args, timeout_ms}` | `zig_zwanzig` `{path, rules_do, rules_skip, config, args, timeout_ms}` (`format` defaults to `json`) | Renamed so `zig_lint_*` (`zig_lint_compare`, `zig_lint_gate`, `zig_lint_baseline`, ...) stays the backend-agnostic family. The result `tool` field is now `zig_zwanzig`. |
| `zig_lint_sarif` `{path, rules_do, rules_skip, config, args, timeout_ms}` | `zig_zwanzig` `{"format":"sarif", path, rules_do, rules_skip, config, args, timeout_ms}` | Runs `zwanzig --format sarif` as before. |
| `zig_lint_rules` `{timeout_ms}` | `zig_zwanzig_rules` `{timeout_ms}` | Renamed only. |
| `zig_semantic_index_refresh` `{limit}` | `zig_semantic_index_build` `{"refresh":true, limit}` | Same rebuilt parser-backed index; `kind` is `zig_semantic_index_build` and `engine` is `ast`. |
| `zig_import_graph` `{limit, output_format}` | `zig_imports` `{limit, output_format}` (`mode` resolves to `graph` without `file` or `import`) | Same graph payload or text, now with `kind: "zig_imports"` and `mode: "graph"`. The JSON graph also gained `kind`. |
| `zig_ast_imports` `{file}` | `zig_imports` `{"mode":"file", file}` (`mode` may be omitted when `file` is set) | Same parser-backed payload, now with `kind: "zig_imports"` and `mode: "file"`. |
| `zig_import_resolve` `{import, from}` | `zig_imports` `{"mode":"resolve", import, from}` (`mode` may be omitted when `import` is set) | The classification (`stdlib`, `compiler_builtin`, `build_module`, `package_dependency`, `workspace_file`, `unresolved`) moved from `kind` to `import_kind`; `kind` is now `zig_imports` and `mode` is `resolve`. |
| `zig_ast_tests` `{file}` | `zig_test_discover` `{"engine":"ast", file}` (`engine` may be omitted when `file` is set) | Same parser-backed payload, now with `kind: "zig_test_discover"` and `engine: "ast"`. |
| `zig_test_map` `{limit}` | `zig_test_discover` `{limit}` (`engine` resolves to `heuristic` without `file`) | Same test map (`tests` with names and `likely_symbols`, `test_files`, `commands`, `count`), now with `kind: "zig_test_discover"` and `engine: "heuristic"`. |
| `zig_test_select_semantic` `{files, symbols, diff, limit, refresh}` | `zig_test_select` `{files, symbols, diff, limit}` (`mode` resolves to `semantic` without `symbol`) | Same semantic selection, now with `kind: "zig_test_select"` and `mode: "semantic"`. The old `refresh` argument was never read and is gone. |
| `zig_test_for_symbol` `{symbol, limit}` | `zig_test_select` `{"mode":"symbol", symbol, limit}` (`mode` may be omitted when `symbol` is set) | Same candidate-test ranking, now with `kind: "zig_test_select"` and `mode: "symbol"`. |
| `zig_impact_semantic` `{files, symbols, diff, limit, refresh}` | `zigars_impact` `{files, symbols, diff, limit}` (`mode` defaults to `semantic`) | Same semantic impact payload, now with `kind: "zigars_impact"` and `mode: "semantic"`. The old `refresh` argument was never read and is gone. |
| `zig_change_risk_audit` `{files, symbols, diff, limit}` | `zigars_impact` `{"mode":"risk", files, symbols, diff, limit}` | Same risk ranking (`findings`, scoring weights), now with `kind: "zigars_impact"` and `mode: "risk"`. |
| `zig_ast_decl_summary` `{file}` | `zig_decl_summary` `{file}` (`engine` defaults to `ast`) | Same parser-backed payload, now with `kind: "zig_decl_summary"`, `engine: "ast"`, and `public_only`. |
| `zig_public_api` `{file}` | `zig_decl_summary` `{"engine":"heuristic", "public_only":true, file}` | Same text summary of `pub` declaration lines. With the default `engine: "ast"`, `public_only: true` returns the parser-backed `pub` declarations instead. |
| `zig_public_api_diff` `{file, before, after, baseline_ref}` | `zig_api_check` `{"mode":"git", file, before, after, baseline_ref}` | Same diff payload (`added`, `removed`, `changed`, `breaking_change_risk`), now with `kind: "zig_api_check"` and `mode: "git"`. |
| `zig_api_diff_baseline` `{file, content, baseline, baseline_path, limit}` | `zig_api_check` `{file, content, baseline, baseline_path, limit}` (`mode` defaults to `baseline`) | It ran the same comparison as `zig_api_check`; only the result `kind` differed. Results now carry `mode: "baseline"`. |
| `zig_workspace_symbol_cache` `{refresh, query, limit}` | `zig_semantic_index_build` `{"engine":"heuristic", query, limit}` | Same line-scan payload (`files`, `cache`, `matches`), now with `kind: "zig_semantic_index_build"` and `engine: "heuristic"`. The old `refresh` argument was never read; the heuristic scan always reads current files. |
| `zig_diagnostics_all` `{file, content}` | `zig_diagnostics` `{file, content}` | It called the `zig_diagnostics` handler under another name: the same ZLS pull diagnostics with the `zig ast-check` fallback. |
| `zig_failure_history` `{history, path, limit}` | `zigars_validation_history` `{"view":"failures", history, path, limit}` | Same history parse and `recurring_failures`/`run_count` payload, now with `kind: "zigars_validation_history"` and `view: "failures"`. |
| `zig_test_flake_history` `{history, path, limit}` | `zigars_validation_history` `{"view":"flakes", history, path, limit}` | Same `flakes`, `confidence`, and `limitations` payload, now with `kind: "zigars_validation_history"` and `view: "flakes"`. |
| `zigars_profile_guidance` `{content, mode}` | `zigars_setup_guidance` `{"topic":"profile"}` | Same profile and toolchain-pin questions, now with `kind: "zigars_setup_guidance"` and `topic: "profile"`. `content` and `mode` were never read and are not accepted. |
| `zigars_backend_guidance` `{backend, mode}` | `zigars_setup_guidance` `{"topic":"backend"}` | Same optional-backend questions, now with `kind: "zigars_setup_guidance"` and `topic: "backend"`. `backend` and `mode` were never read and are not accepted. |
| `zig_debug_frame_summary` `{text, content, path, command, target, limit}` | `zig_panic_trace_analyze` `{"mode":"frames", text, content, path, command, target, limit}` | Same frame parse (`source_kind`, `frames`, `frame_count`, `top_frame`), now with `kind: "zig_panic_trace_analyze"` and `mode: "frames"`. |
| `zig_sanitizer_fusion` `{text, content, path, command, target, limit}` | `zig_panic_trace_analyze` `{"mode":"sanitizer", text, content, path, command, target, limit}` | Same sanitizer fusion (`sanitizer`, `failure_kind`, `crash_identity`, `frames`, `repro_command`, `verify_with`), now with `kind: "zig_panic_trace_analyze"` and `mode: "sanitizer"`. |
| `zig_std_signature` `{name, limit}` | `zig_std_item` `{"mode":"signature", name, limit}` | Same evidence envelope (`name`, `signature`, `source`, `confidence`, `limitations`), now with `kind: "zig_std_item"` and `mode: "signature"`. |
| `zig_langref_item` `{query, limit}` | `zig_lang_ref_search` `{"mode":"item", query, limit}` | Same evidence envelope (`query`, `item`, `confidence`, `limitations`) and the same smaller default limit, now with `kind: "zig_lang_ref_search"` and `mode: "item"`. |
| `zig_project_docs_query` `{query, scope, autodoc, limit}` | `zig_docs_query` `{query, scope, autodoc, limit}` | It called the `zig_docs_query` handler under another name; only `kind` changes. |
| `zigars_project_profile_v2` `{apply, content}` | `zigars_project_profile` `{apply, content}` (`mode` defaults to `generate`) | Same generated or supplied profile v2, validation, preimage identity, and apply gate, now with `kind: "zigars_project_profile"` and `mode: "generate"`. The generated profile's `generated_by` is `zigars_project_profile`. |
| `zigars_profile_read` `{path}` | `zigars_project_profile` `{"mode":"read", path}` | Same bounded read with `exists`, `preimage_identity`, `profile`, and `validation`, now with `kind: "zigars_project_profile"` and `mode: "read"`. |
| `zigars_agent_guide_v2` `{client, task}` | `zigars_agent_guide` `{"topic":"runtime", client, task}` | Same principles, core sequences, next tools, and workflow contract, now with `kind: "zigars_agent_guide"` and `topic: "runtime"`. `client` must be one of `codex`, `claude`, `gemini`, `hermes`, `generic` (the old tool echoed any string). |
| `zigars_client_guide` `{client, task}` | `zigars_agent_guide` `{"topic":"mcp", client, task}` | Same supported surfaces, recommended startup, and runtime notes, now with `kind: "zigars_agent_guide"` and `topic: "mcp"`. Same `client` values as above. |
| `zigars_metrics_v2` `{}` | `zigars_metrics` `{"view":"full"}` | Same report (counters, observed calls, artifact registry, backend health history, ZLS timeline, startup timings, latency, command durations), now with `kind: "zigars_metrics"` and `view: "full"`. The default `view: "summary"` is the former `zigars_metrics` payload. |
| `zigars_tool_index` `{}` | `zigars_capabilities` `{"view":"index"}` (the default) | All three catalog tools returned the same full catalog. The index view keeps the catalog identity, groups with their tools and keywords, common intents, and safety notes, and leaves out the per-tool `registry_*` maps and `backend_setup`. Results add `kind: "zigars_capabilities"` and `view`. |
| `zigars_schema` `{}` | `zigars_capabilities` `{"view":"full"}` | Same full catalog payload plus `kind: "zigars_capabilities"` and `view: "full"`. Use `view: "arguments"`, `"planning"`, or `"contracts"` for one registry map. |
| `zigars_capability_match` `{goal, error, diff, limit}` | `zigars_next_action` `{"mode":"match", goal, limit}` | Same ranked `matches`, `confidence`, and `limitations`, now with `kind: "zigars_next_action"` and `mode: "match"`. `goal` is required: pass error or diff text as `goal` (the old tool used `error` or `diff` only when `goal` was absent). |
| `zigars_tool_sequence_plan` `{goal, error, diff, changed_files}` | `zigars_next_action` `{"mode":"sequence", goal, changed_files}` | Same `sequence` and `stop_condition`, now with `kind: "zigars_next_action"` and `mode: "sequence"`. Pass error or diff text as `goal`. |
| `zigars_handoff_pack` `{goal, changed_files, diff, validation, last_error}` | `zigars_session_snapshot` `{"handoff":true, goal, changed_files, diff, validation, last_error}` | Same pack (`snapshot`, `recommended_next_steps`, `portable`, `limitations`), now with `kind: "zigars_session_snapshot"` and `handoff: true`. The embedded `snapshot.kind` is `zigars_session_snapshot` instead of `zigars_handoff_pack`. |
| `zigars_project_notes` `{content, path, query, category, limit}` | `zigars_project_memory` `{"include_builtins":false, content, path, query, category, limit}` | Same filtered notes (`notes`, `note_count`, `memory_available`), now with `kind: "zigars_project_memory"` and `include_builtins: false`. Omit `include_builtins` to also get `built_in_project_policies`. |
| `zigars_run_stream` `{command, file, args, timeout_ms, mode}` | `zigars_job_start` `{"include_events":true, command, file, args, timeout_ms, mode}` | Same run, job record, and fields; `include_events: true` adds the `events` page (up to 50) that `zigars_run_stream` always returned. Results now carry `kind: "zigars_job_start"` and echo `include_events`. |
| `zig_command_plan` `{tool, file, path, args, timeout_ms}` | `zig_tool_plan` `{tool, file, path, args, timeout_ms}` | For command-backed tools both returned the same exact plan (`argv`, `cwd`, `timeout_ms`, `args_policy`, `argv_exact: true`); only `kind` changes to `zig_tool_plan`. For other tools `zig_command_plan` answered `supported: false` with a `supported_tools` list; `zig_tool_plan` returns the dispatch policy with `command_backed` and `argv_exact` instead. |
| `zig_code_action_apply` `{file, content, start_line, start_char, end_line, end_char, action_index}` | `zig_code_action_preview` `{file, content, start_line, start_char, end_line, end_char, action_index}` | Renamed only. It always returned the selected ZLS code action as a preview and never wrote source; the new name says so. |
| `zig_builtin_list_json` `{}` | `zig_builtin_list` `{"output_format":"json"}` | Same structured builtin list (`builtins`, `count`, `source`, and ranking metadata). Without `output_format` the tool returns the text list. |
| `zig_builtin_doc_json` `{query, limit}` | `zig_builtin_doc` `{"output_format":"json", query, limit}` | Same structured builtin search result. |
| `zig_std_search_json` `{query, limit}` | `zig_std_search` `{"output_format":"json", query, limit}` | Same structured stdlib source-scan result. |
| `zig_std_item_json` `{name, limit}` | `zig_std_item` `{"output_format":"json", name, limit}` (`mode` defaults to `matches`) | Same structured stdlib match list. `output_format` applies to `mode: "matches"` only; `mode: "signature"` always returns its evidence envelope. |
| `zig_lang_ref_search_json` `{query, limit}` | `zig_lang_ref_search` `{"output_format":"json", query, limit}` (`mode` defaults to `search`) | Same structured language-reference result. `output_format` applies to `mode: "search"` only. |
| `zig_import_graph_json` `{limit}` | `zig_imports` `{"mode":"graph", "output_format":"json", limit}` (`mode` resolves to `graph` without `file` or `import`) | Same heuristic import graph as JSON, now with `kind: "zig_imports"` and `mode: "graph"`. |
| `zig_decl_summary_json` `{file}` | `zig_decl_summary` `{"engine":"heuristic", "output_format":"json", file}` | Same line-scan declaration list as JSON. The default `engine: "ast"` returns parser-backed declarations instead and ignores `output_format`. |
| `zig_coverage_map` `{coverage, path, content, format, limit}` | `zig_coverage` `{"mode":"map", coverage, path, content, format, limit}` (`mode` defaults to `map`) | Same normalized coverage map; the result `kind` is still `zig_coverage_map`. |
| `zig_coverage_diff` `{current, baseline}` | `zig_coverage` `{"mode":"diff", current, baseline}` | Same current-versus-baseline comparison; the result `kind` is still `zig_coverage_diff`. |
| `zig_coverage_budget_check` `{coverage, min_line_rate_bp, min_changed_line_rate_bp, changed_files}` | `zig_coverage` `{"mode":"budget", coverage, min_line_rate_bp, min_changed_line_rate_bp, changed_files}` | Same line-rate and changed-file budget check; the result `kind` is still `zig_coverage_budget_check`. `changed_files` is now advertised as an array; the old string form is still accepted. |
| `zigars_setup_elicit` `{topic, mode}` | `zigars_setup_guidance` `{"topic":"setup"}` (`topic` defaults to `setup`) | It was an alias of `zigars_setup_guidance`; results now carry `kind: "zigars_setup_guidance"`. `mode` was never read and is not accepted, and `topic` now selects the question set (see below). |
| `zigars_profile_elicit` `{content, mode}` | `zigars_setup_guidance` `{"topic":"profile"}` | It was an alias of `zigars_profile_guidance`: same profile and toolchain-pin questions, now with `kind: "zigars_setup_guidance"` and `topic: "profile"`. `content` and `mode` were never read and are not accepted. |
| `zigars_backend_elicit` `{backend, mode}` | `zigars_setup_guidance` `{"topic":"backend"}` | It was an alias of `zigars_backend_guidance`: same optional-backend questions, now with `kind: "zigars_setup_guidance"` and `topic: "backend"`. `backend` and `mode` were never read and are not accepted. |

## Surviving tools with changed behavior

These tool ids are still registered, but a call that worked before can now
return a different result:

- `zig_decl_summary` now defaults to `engine: "ast"` (parser-backed JSON with
  parse status). Pass `engine: "heuristic"` for the old text summary, or add
  `output_format: "json"` for the old heuristic JSON list; `output_format` only
  applies to that engine. Because the default engine runs the configured
  `zig version` (and `zig ast-check` on a parser/toolchain mismatch), the tool
  is no longer advertised with `readOnlyHint: true`.
- `zig_test_discover` now returns the former `zig_test_map` payload for the
  workspace scan (`engine: "heuristic"`, the default without `file`): each
  test also has `name` and `likely_symbols`, and the result adds `test_files`
  and `commands`. `skipped_files` is now a count instead of a list of
  `{path, error}` objects, and `limit` caps returned tests instead of scanned
  files.
- `zig_test_select` now defaults to `mode: "semantic"` (the former
  `zig_test_select_semantic`). Pass `mode: "heuristic"` for the former
  `zig_test_select` line-scan matching; its result adds `mode` and the
  heuristic evidence contract. Because the semantic mode runs the toolchain
  cross-check, the tool now declares a backend and an `analysis_result`
  output schema.
- `zigars_impact` now defaults to `mode: "semantic"` (the former
  `zig_impact_semantic`). Pass `mode: "heuristic"` for the former text and
  import scan; its result adds `mode`, and `limitations` is now an array of
  strings, as the `analysis_result` output schema the tool now declares
  requires. Because the semantic mode runs the toolchain cross-check, the
  tool is no longer advertised with `readOnlyHint: true`.
- `zig_api_check` gained `mode: "git"`, which may run `git show`, so the tool
  now declares a backend and is no longer advertised with
  `readOnlyHint: true`. Its baseline results add `mode: "baseline"`.
- `zig_zlint`, `zig_zwanzig`, and `zig_semantic_index_build` results add the
  `format` or `engine` that ran; their default behavior is unchanged.
- `zig_tool_plan` no longer advertises `input`, `output`, or `command`. It
  never read them; a call that passes them now fails argument validation as
  an unknown argument.
- `zigars_capabilities` now returns `view: "index"` by default: the compact
  index without the per-tool `registry_tool_arguments`,
  `registry_tool_planning`, and `registry_static_analysis_contracts` maps or
  `backend_setup` (the former payload was about 420 KB). Pass
  `view: "full"` for the previous payload. Every view adds
  `kind: "zigars_capabilities"`, `view`, `active_profile`, and
  `registered_tool_count`, the number of tools the active `--profile`
  registered. The former `registered_tool_count`, which always counted every
  manifest tool, is now `manifest_tool_count`.
- `zigars_project_profile` now generates the validated profile v2
  (`schema_version: 2`) that `zigars_profile_validate`, `zigars_profile_import`,
  and `zigars_profile_diff` use, instead of its former schema-version-1
  profile (`project_type`, `quality`, `generated_dirs`, `agent_entrypoint`).
  `apply: true` now refuses a profile that fails validation, where before it
  wrote any supplied JSON (even one the v2 validator rejects) to the same
  `.zigars/profile.json`. The result is the profile v2 envelope (`mode`,
  `schema_version`, `path`, `applied`, `requires_apply`, `preimage_identity`,
  `validation`, `profile`, `limitations`) instead of `existing` plus
  `profile`. Arguments of the other mode (`path` with `generate`; `apply` or
  `content` with `read`) are argument errors.
- `zigars_metrics` results add `kind: "zigars_metrics"` and `view`. The
  `analysis_cache.signature` and `semantic_index_cache.signature` fields are
  now 16 hex digits instead of an integer: the old integer encoding aborted
  the call whenever the cache hash exceeded the signed 64-bit range.
- `zigars_failure_fusion` no longer accepts `summarize` and never sends
  `sampling/createMessage` (MCP sampling is deprecated in 2026-07-28 and a
  client-sampled summary is not deterministic evidence). A call that passes
  `summarize` now fails argument validation as an unknown argument; drop the
  argument. Its results no longer carry `sampling_used`, `sampling_status`,
  `sampled_summary`, or `summary_unavailable_reason`, and neither do the
  deterministic summaries of `zig_zlint` (both formats), `zig_zlint_fix`,
  `zig_lint_compare`, `zig_samply_summary`, `zig_samply_import`,
  `zig_api_check`, and `zig_panic_trace_analyze`, which only ever reported
  `sampling_used: false`.
  The `analysis_result` output schema drops those four fields.
- `zigars_roots_sync` is unchanged (it always took roots as its `roots`
  argument), but zigars no longer sends `roots/list` to clients that declare
  `roots`, after the handshake or on `notifications/roots/list_changed`, so
  client roots never reach `zigars://workspace/roots` or `zigars_workspace_map`
  on their own. Pass them to `zigars_roots_sync` instead; `--workspace` stays
  the enforced boundary either way.
- `zigars_setup_guidance` `topic` is now an enum (`setup`, `profile`,
  `backend`) that selects the question set: `backend` asks only the backend
  questions and `profile` only the profile and toolchain-pin questions, where
  before any topic still returned the full setup set. It no longer advertises
  `mode`, which it never read.

## Tool metadata changes

The tool ids above are unchanged by these, but the advertised metadata is:

- Annotations are derived from more precise risk metadata. ZLS read requests
  (`zig_hover`, `zig_definition`, `zig_references`, `zig_completion`,
  `zig_signature_help`, `zig_document_symbols`, `zig_workspace_symbols`,
  `zig_diagnostics`, `zig_rename`, `zig_code_actions`,
  `zig_code_action_preview`) are now advertised with `readOnlyHint: true` and
  `destructiveHint: false`. `openWorldHint` is `true` for every tool that runs
  project code or a caller command and for `zig_zon_dep_sync`. The
  session-state tools `zigars_resource_subscribe`,
  `zigars_resource_unsubscribe`, `zigars_job_cancel`, `zigars_roots_sync`, and
  `zigars_workspace_select` are no longer advertised as destructive.
  `idempotentHint` is now declared per tool, so apply-gated writers whose
  repeat converges (for example `zig_format`, `zig_organize_imports`,
  `zigars_patch_session_apply`, and the artifact exporters) report `true`.
- `zig_zon_dep_sync` risk metadata reports `open_world` for its apply-gated
  `zig fetch` instead of `executes_user_command`.
- `zig_tool_plan` results report the derived MCP hints as `annotations`
  (`readOnlyHint`, `destructiveHint`, `idempotentHint`, `openWorldHint`)
  instead of the raw manifest `read_only` field, and their `risk` object adds
  `open_world` and `mutates_session_state`.
- Arguments a handler cannot run without are now declared required, so a call
  that omits them fails argument validation (`missing_required_argument`)
  before the handler runs: `zig_symbolize` `addresses`, `zig_lldb_backtrace`
  `binary`, and `zig_core_inspect` `core`. `zig_update_imports` requires
  `files` or `file`, and `zig_samply_import` one of `content`, `path`, or
  `profile`; their schemas publish these as `anyOf` required clauses.
- `zig_samply_import` advertises only the fields its handler reads
  (`content`, `path`, `profile`, `output`, `apply`). It no longer accepts the
  capture fields it ignored (`command`, `timeout_ms`, `samply_path`,
  `tracy_capture_path`, `probe_backend`, `address`, `port`, `seconds`,
  `limit`), and `profile`, which the handler always read, is now accepted.
- List arguments are JSON arrays: `edits` (`{file, content}` objects),
  `expected_preimages`, `history`, `findings`, `zlint_findings`,
  `zwanzig_findings`, `files`, `symbols`, and `changed_files`. The string form
  these arguments took before (JSON text, or comma-, whitespace-, or
  newline-separated paths and symbols) is still accepted unchanged, so
  existing calls keep working; a non-string, non-array value, or an array
  element of the wrong type, now fails argument validation with
  `invalid_type` (naming `field[index]` for an element).
- Every argument now has a real description; the generic "Tool argument."
  fallback is gone and the manifest rejects a field without a description at
  compile time.
- Enumeration-like arguments advertise and enforce their value sets:
  `zig_lint_profile` and `zig_lint_gate` `profile` (`advisory`, `standard`,
  `strict`; unknown names used to fall back to `standard`),
  `zig_semantic_query` `kind` (`any`, `declaration`, `import`, `test`),
  `zig_coverage` and `zig_coverage_baseline` `format` (`auto`, `lcov`,
  `zigars-json`; `json` is still accepted as auto-detection, and
  `zigars-json` now forces the JSON parser), `zig_profile_regression`
  `backend` (`samply`, `tracy`), and `zigars_backend_install_plan` `manager`
  (`manual`, `zvm`, `mise`, `asdf`). Every `client` argument accepts
  `generic`, `codex`, `claude`, `gemini`, and `hermes`; every backend scope
  accepts `all`, `zig`, `zls`, `zlint`, `zwanzig`, `zflame`, and
  `diff-folded` (`zlint` is new for the backend plan, verify, and
  conformance tools; the `diff_folded` spelling is still accepted but no
  longer advertised).
- Size arguments advertise and enforce bounds: `limit` 1 to 5000 (1 to 100
  for `zigars_tool_search` and `zigars_next_action`), `max_bytes` up to
  4 MiB, `port` 1 to 65535, `seconds` 1 to 3600, `threshold_pct` and
  `max_regression_pct` 0 to 1000, coverage rates 0 to 10000 basis points,
  `action_index` 0 to 1000, `max_warnings` 0 to 100000, and
  `expected_preimage_bytes` 0 to 2 MiB.
  `zigars_context_pack` `token_budget` advertises the 500 to 50000 range it
  always clamped to. A value outside a bound fails argument validation with
  `below_minimum` or `above_maximum`.
- `zigars_resource_unsubscribe` requires `subscription_id` or `uri`.
