# Agent Workflows

Zigars exposes deterministic workflow tools so Codex, Claude, Gemini CLI, Hermes,
and other MCP clients can avoid guessing which low-level Zig command to run next.

## Tool Profiles

The workflows below name tools from every zigars profile, but the server
registers only the `core` profile (75 tools) unless it starts with
`--profile standard` (142) or `--profile full` (262). Sections and examples
that use tools outside `core` say so. When the client does not list a tool, find it
with `zigars_tool_search`, which reports its `profile` and
`callable_via_tool_call`. A read-only tool that runs no project code, user
command, or backend still runs from any profile through `zigars_tool_call`;
`zigars_tool_call` refuses any other tool with `tool_requires_profile`, so
restart zigars with the `--profile` it names. See
[tools.md](tools.md#tool-profiles-and-meta-tools).

## Start Here

Call `zigars_context_pack` when entering a workspace. It returns the workspace,
project type, build/test/dependency/source-map summaries, validation policy, and
agent rules in one compact payload. Each result includes `included_sections` and
`omitted_sections`; compact modes must make omissions explicit instead of
silently hiding context.

Use `zigars_next_action` with the current goal when the next step is unclear.
Common goals such as `fix compile error`, `fix failing tests`, `format`, `review`,
and `profile` route to concrete zigars tools.

Use `zigars_agent_guide` (`topic: "tools"`, `"runtime"`, or `"mcp"`) and
`zigars_prompt_pack` when a client needs compact operating instructions,
client-specific MCP guidance, or workflow prompt text for compile errors, tests, refactors, API changes,
releases, and performance work. `zigars_prompt_pack` is a `full` tool that
also runs through `zigars_tool_call`.

When a client wants retained build or test evidence, use `zigars_job_start`
(with `include_events: true` to get the first page of run events inline)
instead of a direct one-shot command. Then read
`zigars_job_status`, `zigars_job_result`, `zigars_run_events`, or the MCP task
methods for the retained job id. The job tools are registered only with
`--profile full`, and `zigars_job_start` runs a command, so `zigars_tool_call`
cannot start a job. Job state is bounded and process-local, so
long-term evidence should still be captured in normal CI or artifact outputs.

## Finish Gate

Use `zigars_validate_patch` before handing work back. In `quick` mode it checks
touched-file formatting and `zig ast-check`. In `standard` mode it also runs
`zig build test`. The result includes failing phases, `skipped_phases` with
reasons, and the next diagnostic tool.

Use `zigars_validation_plan` when a client needs the validation shape before
running anything. It returns changed-file facts, risk, required command phases,
read-only tool phases, skipped phases, unknowns, and a stop condition.
`zigars_validation_run` executes only allow-listed Zig command phases without a
shell. History writes are preview-first: it returns the record and target path,
and appends to workspace-local history only with `apply=true`.

Fixture coverage asserts routing contracts, included/omitted sections, and
skipped-phase reporting. It does not turn a workflow recommendation into proof
that a patch is correct.

## Output Contract

Agent workflow tools are routers and gates, not autonomous correctness engines.
Results expose a `workflow_contract` with inspected evidence, inferred
conclusion, confidence, limitations, recommended next tools, verification, and a
stop condition. Evidence labels distinguish compiler output, git/status or
user-supplied text, parser-backed data, and heuristic text scans. Treat
heuristic fields as routing advice until a compiler-backed command or
`zigars_validate_patch` verifies the change.

## Failure Handling

Use `zigars_failure_fusion` to combine compiler diagnostics and test failures into
a primary failure, rerun command, likely scope, and suggested follow-up tools.
The result is deterministic evidence only: zigars never asks the client to
sample a summary (MCP sampling is deprecated in 2026-07-28), so the agent
writes its own summary from the fused fields. Lower-level command results also
expose a `failure_summary` field.

Use `zig_build_events` and `zig_test_events` for captured stdout/stderr when a
client already ran a Zig command. They extract diagnostic, build-step, test, and
timing events and keep the raw command output as the audit source. Without
captured text, they run bounded allow-listed Zig commands. For a Zig 0.17+ project,
`zig_build_events` with `command: "build"` and step names in `args` (for
example `"install test"`) reads step events and compile errors from the Zig
build server protocol and reports one progress notification per finished
step; `build_protocol.status` says when it fell back to stderr parsing. `zig_test_timing`
extracts timing rows from captured test output only.

Use `zigars_validation_history` to summarize retained JSONL validation
records: `view: "runs"` (default) reports the last run, last good run, and a
failure summary, `view: "failures"` groups recurring failure fingerprints, and
`view: "flakes"` lists recurrence-based flake candidates with a confidence
level. These are summaries of supplied or zigars-written history, not a CI
database.

## Runtime Diagnostics

Every tool in this section is registered only with `--profile full`. The
crash-log parsers (`zig_panic_trace_analyze`, `zig_crash_repro_plan`) and the
binary, cross-target, and embedded planning tools except `zig_flash_plan` also
run through `zigars_tool_call`. `zig_debug_plan` and `zig_flash_plan` can probe
a backend, and the debugger, memory, fuzzing, and QEMU runners run one, so
those need the `full` profile.

Use `zig_debug_plan` when a crash or core dump needs debugger orientation before
running anything. It returns exact LLDB-oriented argv plans and optional backend
probe status. `zig_lldb_backtrace` and `zig_core_inspect` execute only with
`apply=true`; preview mode reports skipped backend execution.

For supplied crash logs, start with `zig_panic_trace_analyze` (`mode: "panic"`
for Zig panic traces, `"sanitizer"` for sanitizer or crash logs, `"frames"` for
debugger stack frames) or `zig_crash_repro_plan`. These tools parse sanitizer
and panic evidence, extract frames, assign stable crash identities, and
recommend follow-up verification without invoking external tools.

Use memory, fuzzing, binary, cross-target, and embedded tools when runtime
evidence depends on optional backends. `zig_heaptrack_run`,
`zig_valgrind_memcheck`, `zig_callgrind_report`, `zig_afl_run`,
`zig_libfuzzer_run`, and `zig_qemu_test` are preview-first and write registered
evidence artifacts only when applied. `zig_binary_size`, `zig_binary_size_diff`,
`zig_cross_smoke`, `zig_target_runtime_plan`, `zig_embedded_detect`,
`zig_microzig_plan`, `zig_board_profile`, and `zig_flash_plan` are planning or
static-inspection tools; `zig_flash_plan` never flashes hardware.

## Impact And Tests

`zigars_impact` is in `core`. The other tools in this section are `standard`:
`zig_import_cycles`, `zig_symbol_dossier`, `zig_insertion_sites`, and
`zig_safety_site_catalog` also run through `zigars_tool_call`, while
`zig_test_select`, `zig_test_discover`, `zig_module_surface`,
`zig_test_name_resolve`, and `zig_test_fixture_inventory` probe the project
Zig and need `--profile standard`.

Use `zigars_impact` for touched files, symbols, or a diff. Its default
`mode: "semantic"` reads parser-backed semantic-index evidence and maps
changed files, symbols, or diff paths to touched files, importers,
declarations, tests, public API, recommended checks, unknowns, and skipped
validation. `mode: "heuristic"` is a heuristic text/import scan of files and
symbols, not semantic dependency proof; only that mode reports
`direct_importers`, `symbol_hits`, and `likely_tests`, with public API
declarations, recommended commands, confidence, and limitations.
`zig_test_select` (default `mode: "semantic"`) turns that
evidence into focused test commands with an explicit `zig build test` fallback. These tools improve
routing, but release decisions still need compiler-backed validation or CI.

Use `zig_test_discover` to inspect discovered test declarations and
`zig_test_select` with `mode: "heuristic"` to choose line-scan focused test
commands for changed files or symbols.

Use `zig_import_cycles`, `zig_module_surface`, `zig_symbol_dossier`,
`zigars_impact` (`mode: "risk"`), and `zig_insertion_sites` when planning structural
work before editing. These tools expose import-cycle SCCs, directory-level
public surfaces, symbol dossiers, static risk weights, and insertion-site
rankings without applying zigars' internal architecture policy to arbitrary Zig
projects.

Use `zig_test_name_resolve`, `zig_test_fixture_inventory`,
`zig_safety_site_catalog`, and `zig_test_select` (`mode: "symbol"`) when test filters, fixture
helpers, safety review sites, or symbol-specific test candidates would otherwise
require broad grep. Treat the outputs as bounded evidence and keep
`zig build test` or CI as the correctness proof.

## Handoff And Memory

Use `zigars_session_snapshot` to capture the current goal, changed files,
validation status, profile state, workspace facts, and recommended next
action; `handoff: true` wraps the snapshot in a portable handoff pack with
recommended next steps for another client or later run. Handoff output describes
observed state; it does not freeze the workspace or prove unrun validation.

Use `zigars_decision_record` to preview or append a workspace-local project
decision record. Writes require `apply=true`. `zigars_project_memory` reads
those structured notes with query/category filters and, unless
`include_builtins: false`, adds the built-in zigars policies that matter to
agents, including generated-path and apply-gate rules.

Use `zigars_next_action` with `mode: "match"` to rank zigars tools for a goal,
and with `mode: "sequence"` when a client needs an ordered tool
sequence with execution-risk markers and a stop condition before calling
tools. The default `mode: "route"` returns the next few tool steps. Pass the
task, error text, or diff as `goal`; there is no `error` argument, but
`mode: "route"` also takes `changed_files` and `last_error`.

## Edit Safety

Use `zigars_patch_guard` before broad edits or generated patches. It rejects paths
outside the workspace and flags generated/vendor paths such as `.zig-cache`,
`.zigars-cache`, `zig-out`, and `zig-pkg`.

Use `zigars_patch_session_create` and `zigars_patch_session_preview` for multi-file
edits that need stable preimage hashes before applying. Apply with
`zigars_patch_session_apply` only after passing the preview's
`expected_preimages`; stale files or generated/vendor paths block the write.
When the active MCP client advertises protocol elicitation, an applied patch
session requests confirmation: an `elicitation/create` request for a
2025-era session (over HTTP only when the call is answered with an SSE stream;
a single JSON body cannot carry it and keeps the apply-gated path), or an
`input_required` result whose `confirm_apply` input
the 2026-07-28 client answers by retrying the call with `inputResponses` and
the returned `requestState`. Declined, cancelled, malformed, or timed-out
answers block the write. Clients without elicitation support keep the same
`apply=true` and stale-preimage contract.
`zigars_patch_session_revert` can roll back an applied session, from the
server-side session history only, while the current file hashes still match the
recorded session output and the archived preimages still match their recorded
hashes. Reusing a session id stacks applies; revert undoes them newest first.

Use `zig_generated_file_trace`, `zigars_edit_policy_check`, and
`zigars_generated_route` when a requested edit touches generated, cache, artifact,
or vendored files. Route those changes to source inputs or regeneration commands
instead of editing derived output directly. These three tools are `standard`
and also run through `zigars_tool_call`.

Use `zig_move_decl`, `zig_extract_decl`, `zig_update_imports`, and
`zig_organize_imports` for preview-first refactor edits, then validate with
`zigars_patch_session_validate` or the normal validation workflow before claiming
the refactor is complete.

Use `zig_api_check` with `mode: "git"` when library-facing files change. It
compares public declarations from supplied text or from
`git show <baseline>:<file>` against the current file and marks removed or
signature-changed declarations as breaking change risk. The default
`mode: "baseline"` compares against a baseline artifact from
`zig_api_baseline_init` instead. Both API tools need `--profile standard`.
A workspace snapshot (no `file` or `content`) carries a `scan` object:
`files_read`, `skipped_file_count` with up to 32 `skipped_files` (path and
reason, for example a file over the read cap), `unreadable_dir_count` with
`unreadable_dirs` for directories the scanner could not list,
`files_truncated` when `limit` cut the walk, and `complete`. Declarations of a skipped or left-out file
read as removed in a later comparison, so raise `limit` or fix the file
before trusting an incomplete baseline.

## Project Profile

Use `zigars_project_profile` for the structured profile contract. Its default
`mode: "generate"` previews the deterministic `.zigars/profile.json` with
`schema_version: 2` and validation findings, and writes it only with
`apply: true` and a valid profile; `mode: "read"` reads an existing profile
with validation and preimage identity. `zigars_profile_validate`,
`zigars_profile_bootstrap`, `zigars_profile_import`, and `zigars_profile_diff`
cover validation, generation with detected facts, import, and top-level
comparison.

For setup work, start with `zigars_setup_guidance`, narrowed with
`topic: "profile"` or `topic: "backend"` when only those questions matter. It
returns questions and unknowns without blocking non-interactive automation.
Then use
`zigars_env_pack`, `zig_toolchain_pin`, `zig_zls_match_check`,
`zigars_backend_install_plan`, `zigars_dev_env_generate`, and
`zigars_backend_conformance` to make the toolchain, setup files, and backend
evidence reproducible.

Apart from `zigars_project_profile` (`core`), the tools in this section are
registered only with `--profile full`. `zigars_profile_validate`,
`zigars_profile_bootstrap`, `zigars_profile_diff`, `zigars_setup_guidance`, and
`zigars_backend_install_plan` also run through `zigars_tool_call`;
`zigars_profile_import`, `zigars_env_pack`, `zig_toolchain_pin`,
`zig_zls_match_check`, `zigars_dev_env_generate`, and
`zigars_backend_conformance` need the `full` profile.

## Examples

Each example names the smallest `--profile` that registers every tool in it.

- Compile error triage (`full`, for `zigars_job_start`):
  `zigars_context_pack -> zigars_next_action ->
  zigars_job_start -> zig_compile_error_index -> zigars_failure_fusion ->
  zigars_validate_patch`.
- Changed Zig file validation (`standard`, for `zig_test_select`):
  `zigars_patch_guard -> zigars_impact ->
  zig_test_select -> zigars_validation_plan -> zigars_validation_run`.
- Transactional refactor (`core`): `zigars_patch_session_create ->
  zigars_patch_session_preview -> zigars_patch_session_apply ->
  zigars_patch_session_validate`.
- Retained test evidence (`full`): `zigars_prompt_pack -> zig_test_select ->
  zigars_job_start -> zigars_job_result -> tasks/result`.
- Handoff after an interrupted run (`core`): `zigars_session_snapshot` (with
  `handoff: true`) `-> zigars_next_action` (with `mode: "sequence"`).
- Reproducible setup (`full`): `zigars_setup_guidance -> zigars_project_profile ->
  zigars_env_pack -> zig_zls_match_check -> zigars_backend_conformance`.
- Profiling workflow routing (`full`): `zigars_next_action -> zig_profile_plan ->
  zig_profile_run` when an explicit command is needed, then `zig_flamegraph` or
  `zig_flamegraph_diff` for rendering captured data.
- Performance evidence routing (`full`): `zig_bench_discover -> zig_bench_run ->
  zig_bench_compare -> zig_perf_budget_check -> zig_profile_regression`, then
  `zig_samply_record` or `zig_tracy_capture` only when an apply-gated profiler
  capture is appropriate.
- Runtime crash routing (`full`): `zig_crash_repro_plan -> zig_panic_trace_analyze`
  (`mode: "sanitizer"` for sanitizer logs) `-> zig_debug_plan ->
  zig_lldb_backtrace`, using `apply=true` only when the
  debugger capture should run.
- Cross-target and embedded routing (`full`): `zig_target_runtime_plan ->
  zig_cross_smoke -> zig_qemu_test`, or `zig_embedded_detect ->
  zig_board_profile -> zig_flash_plan` for firmware workflows.
