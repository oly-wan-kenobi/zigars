# Zigars Tools

`zigars_capabilities` exposes the tool catalog in views: `index` (default:
groups, common intents, keywords, safety notes, the `active_profile` with its
`registered_tool_count`, and the `manifest_tool_count` of every tool),
`arguments` (per-tool argument schemas and risk), `planning` (per-tool
planning contracts), `contracts` (static-analysis evidence contracts), and
`full` (all of them plus backend setup). Tool grouping, discovery keywords,
argument schemas, risk metadata,
planning metadata, and handler references are generated from
the typed manifest under `src/manifest/`; the public MCP tool/resource
response adds static safety notes and common intents from
`src/manifest/tool_catalog.json`.

Standard MCP discovery is the first-class path: `tools/list` publishes each
registered `inputSchema` as a complete JSON Schema 2020-12 object with
`properties`, `required` fields, defaults, enums, bounds, typed `items` for
array arguments, zigars path hints, and `additionalProperties: false` (an
undeclared argument is rejected with `unknown_argument`). List arguments are
JSON arrays; their earlier string form (JSON text or comma-, whitespace-, or
newline-separated text) is still accepted for compatibility. `zigars_capabilities` and the `zigars://tools/schema`
resource (the full catalog) remain catalog views for grouping, risk, planning,
and discovery keywords.

## Tool Profiles And Meta-Tools

The `--profile` startup flag decides which tools are registered: `core`
(default, 75 tools), `standard` (142), or `full` (262). Profiles nest, and the
registered list never changes while the server runs, so `initialize`
advertises `tools.listChanged: false`. The catalog views above, and the
generated [tool index](tool-index.generated.md), cover every tool in every
profile. A catalog-view group carries only its name, tool ids, and keywords;
the generated tool index names the profile of each group, and
`zigars_tool_search` reports the profile of each tool.

Two discovery tools are registered in every profile:

- `zigars_tool_search` searches all tools by keyword (`query`), `group`, and
  `limit`. Every keyword must match the tool name, description, group, or group
  keywords; name matches rank first. Each hit carries the same `name`, `title`,
  `description`, `inputSchema`, and `annotations` a registered tool has in
  `tools/list`, plus `group`, `registered`, `profile` (the smallest profile
  that registers it), and `callable_via_tool_call`.
- `zigars_tool_call` takes `name` and an `arguments` object and runs that tool
  through its own argument validation, timeout defaults, and error envelopes,
  returning its result unchanged. It only runs tools whose `readOnlyHint` is
  true and that run no project code, user command, or backend, that is, tools
  that write nothing, leave ZLS state alone, and spawn nothing. ZLS read tools
  such as `zig_hover` are `readOnlyHint: true` but query the ZLS backend, so
  they are refused too. Any other tool is refused before it
  runs with `code: "tool_requires_profile"` (or `tool_requires_direct_call` when
  this server already registers it), `required_profile`, `restart_argument`
  such as `--profile full`, and the `blocking_capabilities` that ruled it out.
  Those tools stay behind a direct `tools/call`, where the client's permission
  prompt applies.

Both meta-tools are advertised read-only, idempotent, and non-destructive.

## Evidence Labels

Public feature claims use this vocabulary:

- Command-backed: zigars invokes an explicit `zig` argv and returns captured
  command metadata.
- Compiler-backed layout probe: zigars writes a generated standalone probe under
  `.zigars-cache`, invokes direct `zig build-obj -fno-emit-bin` commands for
  target measurements, and reports the argv, target, Zig version, cache path,
  output limits, and whether project imports, build.zig, or target binaries were
  executed.
- Compiler-backed build configuration: on Zig 0.17+ the build graph, targets,
  and options tools read the step graph and `-D` options that
  `zig build --print-configuration` resolved. That command executes the
  project's build.zig with default options; results say so in
  `compiler_probe` and fall back to the heuristic scan otherwise.
- LSP-backed: ZLS provided the result for that call; unsupported capabilities
  and missing sessions are structured results. When ZLS cannot answer,
  `zig_document_symbols`, `zig_workspace_symbols`, and `zig_diagnostics` fall
  back to the parser, a heuristic scan, or `zig ast-check`, and mark the result
  `degraded: true` (see
  [troubleshooting.md](troubleshooting.md#zls-tools-are-unavailable)).
- Parser-backed: zigars parsed Zig source with `std.zig.Ast`; this is syntactic,
  not compiler semantic analysis.
- Source-scan-backed: zigars scanned local files and reports source paths,
  ranking, skipped files, and provenance.
- Heuristic/advisory: useful for orientation or prioritization, not proof.
- External-backend-backed: ZLint, zwanzig, zflame, diff-folded, Samply, Tracy,
  LLDB, heaptrack, Valgrind, AFL++, LLVM binary tools, QEMU, flash tools, or
  platform profilers own the backend semantics; zigars reports argv, probes, and
  artifact metadata.
- Curated fallback: bundled partial data used when installed docs are missing.
- Real conformance artifact: optional-backend compatibility claimed from a
  release evidence package, not from fake-backend fixtures.

## Public Contract Compatibility

Treat `tools/list`, `zigars_capabilities`, and `zigars://tools/schema` as
client-visible API. Tool names, argument fields,
required sets, enum values, defaults, risk flags, discovery keywords, backend
setup entries, and capability tiers are compatibility-sensitive. Additive fields
are usually safe; removals, renames, risk changes, or stronger/weaker precision
claims need changelog notes and smoke fixture updates before a public tag.

`src/manifest/` is the authority for structured contract data, while
`src/manifest/tool_catalog.json` adds static safety notes and common intents. Do not
teach clients to scrape prose when the manifest or schema exposes a structured
field.

[tool-index.generated.md](tool-index.generated.md) is generated from
the typed manifest and static catalog notes. CI runs `zig build docs-check` so
the committed tool index cannot drift from registered groups, keywords, or
schemas.

Tool calls are validated before handler execution. Invalid arguments return a
structured `argument_error` result with a stable `code`, `field`, `expected`,
`actual`, and `resolution`.

Argument hints are scoped to the owning tool schema. Shared path/apply/timeout
semantics are reused where they mean the same thing, but enum and default
contracts live on the specific schema that owns the field. For example,
`zigars_context_pack.mode` and `zigars_validate_patch.mode` can advertise
different valid values without a global `mode` default leaking between tools.

Handlers preserve that contract after validation too. Expected user-facing
failures such as missing workspace files, unsupported planning targets, malformed
extra arguments, unavailable optional backends, failed writes, and analysis-cache
decode failures are returned as MCP error results with structured payloads. The
payload names the tool, operation, phase, machine-readable code, category,
underlying error when available, and a resolution. Bare `InvalidArguments`,
`ExecutionFailed`, and `ResourceNotFound` are treated as release-check failures in
the public tool-handler modules.

Registry-derived argument hints also include a `risk` object. The MCP
`readOnlyHint` remains useful for client UI, but zigars' risk fields are more
specific: source writes, artifact writes, apply-gated writes, preview-by-default
behavior, LSP-state mutation, session-state changes, backend execution,
project-code execution, arbitrary user-command execution, and open-world
(network) reach are tracked independently. The same object carries the derived
`mcp_read_only_hint`, `mcp_destructive_hint`, `mcp_idempotent_hint`, and
`mcp_open_world_hint` values that tools/list advertises, and `zig_tool_plan`
reports them as an `annotations` object with the MCP key names.

Planning support is also registry-derived. `zig_tool_plan` answers for any
registered tool: command-backed tools get the exact `argv`, `cwd`,
`timeout_ms`, and build-flag verdict (`argv_exact: true`); every other tool
gets how it is dispatched instead: runtime-dependent backend command, ZLS
request, apply-gated mutation, workspace artifact, pure analysis, or not
plannable. Nothing runs.

## Artifact registry and provenance

Artifact registry and provenance tools make generated evidence inspectable
without weakening workspace path policy. `zigars_artifact_index` reads the
workspace-local `.zigars-cache/artifacts/registry.jsonl` registry when present,
scans bounded generated roots such as `.zigars-cache`, `zig-out`, `coverage`, and
`dist`, and reports artifact paths, counts, bounded SHA-256 identities,
provenance records, evidence source, confidence, limitations, and next actions.
`zigars_artifact_read` reads one workspace artifact with a caller-specified byte
limit and hash. `zigars_artifact_prune` is preview-first: with `apply=false` it
reports the registry preimage identity and stale-entry summary, and with
`apply=true` it rewrites registry metadata only. It never deletes artifact
files.

Tools that write an artifact with `apply=true` and then record it in the
registry (`zig_sbom`, `zig_api_baseline_init`, `zig_toolchain_pin`,
`zigars_env_export`, `zigars_dev_env_generate`,
`zigars_backend_evidence_pack`, `zigars_client_config_generate`,
`zigars_conformance_report`) treat the record as best-effort: the written file
stands even when the record fails. Their applied results say which happened
with `artifact_registered`, plus `registry_error` naming the failure (for
example `Unavailable` for a registry that is a symlink or not a regular file).

Artifact registry results use the shared `result_shape` fields for `mode` and
`omitted_sections`. Compact mode can omit large collections or hash detail, but
the omissions name the skipped section, the reason, and the recovery path.
Before release decisions, treat artifact entries as evidence pointers and verify
the producing command, source tree, and release gate that generated them.

## Environment Profiles

Environment profile tools make setup state explicit and reproducible. The
profile contract is `.zigars/profile.json` with `schema_version: 2`; it records
workspace facts, source sets, generated directories, targets, tests, toolchain
paths, optional backend policy, unresolved unknowns, and verification tools.
`zigars_project_profile` previews or writes that file (`mode: "generate"`,
the default) and reads it back with validation (`mode: "read"`);
`zigars_profile_bootstrap`, `zigars_profile_import`, `zigars_profile_diff`, and
`zigars_profile_validate` cover generation, import, comparison, and
validation. Writes are preview-first and require `apply=true`.

`zigars_setup_guidance` returns detected facts, questions, and unknowns for
advisory setup: `topic: "setup"` (default) for all setup questions,
`topic: "profile"` for project-profile and toolchain-pin policy, and
`topic: "backend"` for optional backend claims, paths, and verification. It
does not issue MCP protocol elicitation and does not block deterministic
non-interactive flows; unresolved ambiguity stays visible in the result so a
client can either ask a human or continue with conservative defaults.

`zigars_env_pack` returns a reproducible environment pack with configured Zig,
ZLS, optional backend paths, probe argv, optional executable hashes, project
version hints, pins, compatibility state, setup hints, and limitations.
`zigars_env_export` writes the pack under `.zigars-cache/env/` only when
`apply=true` and registers artifact provenance. `zig_toolchain_pin` previews or
writes `.zigars/toolchain.json`; `zig_toolchain_pin_check` compares that pin with
the current environment pack. `zig_zls_match_check` compares observed Zig and
ZLS release prefixes when probes are enabled and reports `unknown` rather than
claiming compatibility when version evidence is missing.

ZVM tools never install or switch Zig. `zigars_zvm_probe` runs the
server-configured ZVM (`--backend-path zvm=<path>`, or `zvm` from `PATH`) for
bounded `version`, `current`, `ls`, and `where` commands; a `zvm_path` that
differs from the configured one is refused before anything runs. Because it
executes a backend, it is not advertised with `readOnlyHint`.
`zigars_zvm_install_plan` and `zigars_zvm_switch_plan` return
exact argv plans with `plan_only=true`, `mutates_environment=false`, and
`requires_user_execution=true`. They never install Zig or switch the developer
environment.

Backend setup tools follow the same contract. `zigars_backend_install_plan`
returns setup commands and verification steps from the backend catalog without
running them. `zigars_backend_verify` runs bounded probes for configured paths.
`zigars_dev_env_generate` previews or writes pinned mise, asdf, Nix,
devcontainer, or GitHub Actions setup artifacts. `zigars_backend_conformance`
returns conformance scenarios and evidence paths, and
`zigars_backend_evidence_pack` turns an existing conformance report into a compact
registered artifact when applied. The MCP conformance tool does not replace the
script-backed release evidence path.

## Public Adoption Tools

Public adoption tools package existing evidence for MCP clients without
installing dependencies or broadening setup claims. `zigars_adoption_pack` is
read-only: it combines client identity, transport, workspace roots, backend
catalog state, generated-config basis, smoke-plan basis, conformance-report
basis, limitations, skipped validation, and verification commands. Optional
backends remain `not_probed` or `missing_configured_path` until a separate
backend verification or conformance run observes them.

`zigars_client_config_generate` previews deterministic client configuration for
generic MCP JSON, Codex TOML, Claude JSON, Gemini JSON, or Markdown notes.
The result includes generated content, target path, preimage identity, artifact
identity, server argv, provenance, skipped validation, and verification
commands. It writes only with `apply=true`, resolves the output path under the
workspace, and registers the generated config in the artifact registry.

`zigars_smoke_plan` returns a client, transport, platform, timeout, and backend
aware smoke checklist. It does not start a server or run backends; unsupported
platforms and too-small timeout budgets are structured planning results with a
resolution. Use the plan to capture startup, `tools/list`, schema, workspace,
doctor, config preview, smoke-plan, conformance-report, and optional-backend
verification evidence for the target client.

`zigars_conformance_report` ingests inline or workspace conformance JSON and
maps it to conservative public claims. Missing evidence returns a structured
`missing_evidence` report with the verification path. Passing conformance rows
can allow a backend claim; configured paths, availability, planning output, or
failed rows do not. Report artifacts are preview-first, workspace-bound, and
provenance-registered only when `apply=true`.

## Result Shapes

`zigars_result_shape` describes the public compact, standard, and deep response
contracts. New shared-contract tools can accept `mode=compact|standard|deep` and
return stable machine fields first: `kind`, `ok`, `mode`, `result_shape`,
`omitted_sections`, evidence source, confidence, limitations, and resolution
where applicable. `zigars_output_budget_plan` returns planning budgets for a
tool and mode. Token budgets are planning estimates for clients; they are not
tokenizer-exact guarantees.

Compact output is for routing and automation, standard output is the normal
agent path, and deep output is for human review or verification. A compact
result must not imply that omitted validation ran. If a section is truncated or
not returned, clients should inspect `omitted_sections` and rerun with a deeper
mode or higher bounded limit.

## Observability

`zigars_metrics` with `view: "full"` reports in-memory runtime counters for the
current server process (the default `view: "summary"` returns only the
counters, ZLS session, and cache state): command calls, ZLS requests, runtime tool errors, observed tool
dispatch calls/errors, analysis-cache state, artifact registry counts, bounded
artifact scan counts, backend health history, ZLS timeline, tool latency, and
observed command durations. `zigars_backend_health_history`,
`zigars_zls_timeline`, and `zigars_tool_latency` expose those sections
individually.

Observability data resets when the zigars process restarts. Backend history
records probes observed through zigars helper paths; it does not watch external
backend state independently. Command durations are observed for commands routed
through shared zigars helpers, and tool latency is MCP validation plus handler
dispatch time, not client/network serialization time. Use `zigars_doctor
probe_backends=true`, project CI, and release gates for stronger evidence.

## Coverage, Benchmarks, And Performance Evidence

Performance workflow tools share a stable evidence envelope: `evidence_basis`,
`backend_status`, `command_argv`, `toolchain`, `target`, `artifact_identity`,
`baseline_identity`, `confidence`, `limitations`, and `skipped_validation`
appear where they apply. Preview results must not imply skipped execution or
validation ran.

Coverage tools parse LCOV and zigars JSON evidence. The read-only `zig_coverage`
tool selects its operation with `mode`: `map` normalizes file totals and
line-rate records, `diff` compares current and baseline evidence, and `budget`
evaluates configured line-rate and changed-file budgets. The changed-file
budget scores only the files passed in `changed_files`; the tool never asks git
for them, and without `changed_files` it reports that budget as not evaluated
(a non-zero `min_changed_line_rate_bp` without files is an argument error). `zig_coverage_merge`
combines two maps. `zig_coverage_baseline` previews or writes a baseline artifact
only with `apply=true`. `zig_coverage_run` runs a caller-supplied coverage command
only with `apply=true`; preview returns argv, output path, preimage identity,
and skipped validation instead of executing project code.

Benchmark tools discover likely benchmark entrypoints, normalize JSON or simple
text timing output, preserve baselines, compare current results to baselines,
and check regression budgets. `zig_bench_run` is preview-first and executes the
caller-supplied benchmark command only with `apply=true`; `zig_bench_baseline`
and `zig_perf_evidence_pack` write workspace artifacts only when applied.
`zig_profile_regression` plans follow-up profiling from comparison evidence; it
does not start a profiler.

Samply tools run the server-configured `samply` (`--backend-path samply=<path>`,
or `samply` from `PATH`) and never install profiler tools.
`zig_samply_record` previews or runs `samply record` with explicit unavailable
and unsupported-platform states. `zig_samply_summary` summarizes supplied
Samply/Firefox profile JSON, `zig_samply_import` previews or writes a normalized
profile artifact, and `zig_samply_artifact` registers an existing workspace
profile artifact only with `apply=true`.

Tracy tools follow the same explicit backend model. `zig_tracy_plan` scans
source for instrumentation signals, `zig_tracy_probe` reports `not_probed`
unless `probe_backend=true`, and `zig_tracy_capture` previews or runs
`tracy-capture` only with `apply=true`. `zig_tracy_artifacts` registers existing
trace artifacts, and `zig_tracy_hints` produces advisory instrumentation hints
without modifying source. `zig_profile_open` returns a viewer launch plan only;
it never opens GUI applications.

## Runtime Diagnostics, Fuzzing, Binary, And Targets

Runtime diagnostic tools use the same evidence envelope as performance tools:
`evidence_basis`, `backend_status`, `command_argv`, `platform`, `toolchain`,
`target`, `artifact_identity`, `preimage_identity`, `crash_identity`,
`confidence`, `limitations`, and `skipped_validation` appear where they apply.
Preview results expose exact argv and skipped validation without running
debuggers, fuzzers, emulators, or project commands.

Debugging tools plan and capture LLDB-oriented evidence. `zig_debug_plan`
returns a debugger workflow and optional LLDB probe. `zig_lldb_backtrace` and
`zig_core_inspect` preview LLDB argv and run only with `apply=true`, with
explicit unavailable or unsupported-platform results.

Crash evidence tools are read-only parsers for supplied evidence.
`zig_panic_trace_analyze` classifies Zig panic traces (`mode: "panic"`, the
default), fuses sanitizer and crash logs (`mode: "sanitizer"`), or summarizes
debugger and symbolized stack frames (`mode: "frames"`); with
`zig_crash_repro_plan` it extracts frames, returns stable crash identity
fields, and lists follow-up verification steps without invoking a backend.
An error return trace has no panic line, so its `panic_message` is the
`error: ...` line (or the test runner's `... FAIL (...)` line) that heads the
trace.

Memory and fuzzing tools never install optional backends. `zig_heaptrack_run`,
`zig_valgrind_memcheck`, `zig_callgrind_report`, `zig_afl_run`, and
`zig_libfuzzer_run` are preview-first and execute only with `apply=true`.
Applied runs write normalized workspace evidence with preimage and artifact
identity metadata. When the backend writes its own output (`zig_heaptrack_run`,
`zig_callgrind_report`, and `zig_afl_run`), zigars keeps that output untouched
and writes its evidence beside it as `<output>.evidence.json`, reported as
`evidence_output`. `zig_heaptrack_summary`, `zig_fuzz_plan`,
`zig_fuzz_crash_minimize`, and `zig_fuzz_corpus_summary` parse or plan from
supplied/workspace evidence without running external tools.

Binary and target tools separate static artifact reads from optional backend
execution. `zig_binary_size` and `zig_binary_size_diff` read workspace artifacts
and report size, format, and hash identity. `zig_objdump_summary`,
`zig_dwarfdump_check`, and `zig_symbolize` preview LLVM backend argv and run only
when applied. `zig_qemu_test` previews or runs QEMU smoke commands with
apply-gated execution, while `zig_cross_smoke` and `zig_target_runtime_plan`
produce cross-target runtime guidance without starting emulators.

Embedded tools remain advisory unless explicitly probing a flash backend.
`zig_embedded_detect` scans workspace files for embedded, MicroZig, linker, and
flash workflow signals. `zig_microzig_plan` and `zig_board_profile` return board
and target guidance. `zig_flash_plan` may probe a selected flash tool with
`--help`, but it never flashes hardware or mutates devices.

## Runtime Jobs, Resources, And Client Guides

Runtime UX tools expose process-local state for clients that want richer MCP
interaction without weakening the workspace guard. `zigars_job_start` runs
allow-listed Zig commands (`build`, `build-test`, `test`, `check`, and
`fmt-check`) without a shell, retains a bounded job record, and returns output
tails and a job id; `include_events: true` adds the first page of run events.
Its `mode` shapes the result like `zigars_job_result`'s: `compact` leaves out
the output tails and events (the truncation flags stay, and
`omitted_sections` names what to read with `zigars_job_result` or
`zigars_run_events`), `standard` is the default, and `deep` always adds the
event page. `zigars_job_status`,
`zigars_job_result`, `zigars_run_events`, `zigars_job_cancel`, and
`zigars_cancel_status` read or update that retained state. Jobs and events are
bounded, process-local, and not persisted across server restarts. Over HTTP a
job belongs to the session that started it: other sessions do not see it in
lists, events, or task methods, and get "not found" for its id. Cancelling a
running job (`zigars_job_cancel` or `tasks/cancel`) cancels the call that owns
it, which stops its command; the job then stays `cancelled` and is never
overwritten by a later completed or failed status. Both are served while that
call runs rather than queued behind it. Cancelling a job that has
already finished only records the request.

MCP task support is advertised for clients that use `tasks/list`, `tasks/get`,
`tasks/result`, and `tasks/cancel`. The task surface is backed by the same
retained zigars job records as the tools above, so task ids are job ids. Task
`createdAt` and `lastUpdatedAt` are RFC 3339 UTC timestamps
(`2026-01-02T03:04:05.678Z`) recorded from the wall clock when the job starts
and on each status change. zigars does not advertise task-augmented
`tools/call` (`tasks.requests.tools.call`): no tool declares
`execution.taskSupport`, so `tools/call` always answers synchronously and
retained jobs are started explicitly with `zigars_job_start`.

`zigars_resource_query` reads registered runtime resources and dynamic file
resources. The server exposes `zigars://trust/manifest` for the connection-time
trust manifest, plus `zigars://workspace`, `zigars://zls/status`,
`zigars://tools/capabilities`, `zigars://tools/schema`,
`zigars://workspace/import-graph`, `zigars://metrics`, `zigars://jobs`,
`zigars://run/events`, and `zigars://workspace/roots`, and the dynamic
templates `zigars://artifacts/{sha}` (a registered workspace artifact by
SHA-256), `zigars://file/{+path}/symbols`, `zigars://file/{+path}/diagnostics`,
and `zigars://file/{+path}/imports`. The file templates use RFC 6570 reserved expansion,
so `src/main.zig` expands to `zigars://file/src/main.zig/imports`; the
percent-encoded form a simple `{path}` expansion produces
(`zigars://file/src%2Fmain.zig/imports`) is accepted too. The path segment is
percent-decoded exactly once, malformed escapes and `%00` are rejected, and the
decoded path still resolves through the workspace sandbox. Dynamic file
resources remain workspace-bound.
Symbols and imports use parser-backed Zig source analysis; diagnostics are
read-only static placeholders with explicit cross-check guidance for compiler or
ZLS-backed diagnostics.
`resources/list` and `resources/templates/list` give each entry an
identifier-style `name` (`trust-manifest`, `jobs`, `run-events`, `metrics`,
`zls-status`, `file-imports`, ...) and a display `title`.

MCP resource subscriptions cover the runtime-state resources `zigars://jobs`,
`zigars://run/events`, and `zigars://metrics`. After each `tools/call` or
`tasks/cancel`, zigars re-reads every resource the client subscribed to and
sends `notifications/resources/updated` for each one whose content changed,
after the reply to that request. A subscription to any other resource is
acknowledged without a watch: its result carries
`_meta["dev.zigars/subscription"]` with `watched: false` and the list of
subscribable resources, because zigars does not watch the filesystem and so
never reports changes to files or static documents. `zigars_resource_subscribe` and `zigars_resource_unsubscribe` keep
separate, inspectable process-local subscription records for client
coordination.

`initialize` advertises `logging` and `resources.subscribe` over stdio and
over HTTP: runtime log lines (ZLS session warnings, ZLS stderr at `debug`,
document sync failures) reach the client as `notifications/message` with
`logger` set to `zigars/<component>`, filtered by `logging/setLevel` (default
`info`); per-request protocol tracing stays on stderr. Over HTTP these
messages travel on SSE streams: a log line produced while a `tools/call`
answered with an SSE stream runs rides that stream, and resource updates and
other session log lines go to the session's GET stream, so a client that
opens no GET stream does not receive them (see
[agent-clients.md](agent-clients.md)). Registries never change after startup,
so every `listChanged` flag is `false`.

Long tool calls report progress over stdio and, on SSE responses, over HTTP.
When a `tools/call` carries
`params._meta.progressToken` (a string or an integer) and the tool runs a
command (the cancellable tools: builds, tests, backends, project code), zigars
sends `notifications/progress` for that token at most every 2 seconds while
the command runs: `progress` is the elapsed time of the call in seconds and
always increases, `total` is omitted because the end is unknown, and `message`
names the command with its elapsed time and stdout/stderr line counts, for
example `zig build: 6.0s, stdout 0 lines, stderr 5 lines`. Progress stops
before the reply. Clients that reset their request timeout on progress (the
TypeScript SDK's `resetTimeoutOnProgress`) can then wait out builds longer than
their default timeout. Tools that do not run a command and calls without a
token get no progress; over HTTP, progress needs a client that accepts
`text/event-stream`, because a single JSON body carries only the response.

While such a call runs, a call to a read-only tool that runs no command or
backend (annotation `readOnlyHint: true`, and no writes, no commands, no ZLS)
is answered right away instead of waiting behind it, and `ping`, list, read,
and cancel requests are answered too; over stdio this holds as long as no
other call is already queued, and up to two run at once. Other tool calls
still wait their turn, in arrival order, on both transports, including ZLS
read tools such as `zig_hover`: they carry `readOnlyHint: true` but talk to
ZLS. See [architecture.md](architecture.md#request-concurrency).

`zigars_roots_sync`, `zigars_workspace_map`, and
`zigars_workspace_select` expose client root guidance while file tools continue
to resolve paths inside the configured zigars workspace. `zigars_roots_sync`
takes one root per line, so paths keep their spaces; local `file://` URIs
(empty or `localhost` host) are percent-decoded, and other URIs are rejected.

`completion/complete` returns values for prompt names, resource URIs, workflow
names, allow-listed command names, and client names. A resource-template
reference (`ref/resource` with `uri` set to a registered template such as
`zigars://file/{+path}/imports`) that asks for a template variable like `path`
returns an empty list rather than URI strings, which are never valid variable
values. `zigars_agent_guide` (with `topic: "runtime"` or `"mcp"`) and
`zigars_prompt_pack` summarize shipped workflows for
compile errors, tests, refactors, API changes, releases, and performance work.

MCP protocol enhancements are capability-gated. `tools/list` publishes declared
`outputSchema` metadata, large artifact-producing results can include
`resource_link` blocks, and older clients can ignore both while still reading
the text and `structuredContent` fallback. Every success and error
`structuredContent` of a tool that declares an `outputSchema` validates against
it, so clients that enforce output schemas accept the result; array properties
declare typed `items`, and analysis results report `limitations` as an array of
strings. `zigars_patch_session_apply` may issue
`elicitation/create` when `apply=true` and the active client advertises
elicitation support (for a 2026-07-28 request, as the `confirm_apply` input
of an `input_required` result that the client answers by retrying with
`inputResponses` and the echoed `requestState`; see
[agent-clients.md](agent-clients.md)); accepted responses still must pass the existing
`apply=true`, workspace, generated/vendor, and stale-preimage checks. Declined,
cancelled, malformed, or timed-out elicitation responses block the write.
A 2025-era HTTP session gets the `elicitation/create` request only when the
call is answered with an SSE stream (the client accepts `text/event-stream`);
a single JSON body cannot carry it, so that call keeps the apply-gated path,
as do clients without elicitation support. zigars never sends `sampling/createMessage` or `roots/list`: both are
deprecated in MCP 2026-07-28, `zigars_failure_fusion` returns deterministic
failure evidence only, and the workspace comes from `--workspace` and tool
arguments (`zigars_roots_sync` takes roots as its `roots` argument).

## Validation Workflow State

`zigars_validation_plan` returns a risk-aware validation plan without executing
commands. It reports changed-file facts, command phases, read-only tool phases,
skipped phases, unknowns, and a stop condition. `zigars_validation_run` executes
only allow-listed Zig command phases without a shell and records phase results,
structured events, skipped phases, next action, and a history record. History is
preview-first: `.zigars-cache/validation/history.jsonl` is appended only when
`apply=true`, and the preimage identity is reported before the write. A run in
which no command phase ran (for example quick mode over only non-Zig files) is
`status: "no_evidence"` with `ok: false`, never a pass. A `docs-check` phase
is planned for changed Markdown only when the project's `build.zig` declares a
`docs-check` step; otherwise it is listed under `skipped_phases`. The append
never loses earlier records: only a missing history file counts as empty, a
file that exists but cannot be read (for example one over the 8 MiB read
bound) fails the run with `validation_history_unreadable` and is left
untouched, and a file that would outgrow 8 MiB has its oldest lines moved to an
archive file next to it (`history.<unix_ms>.jsonl`, reported as
`history_rotation`). Each phase's command output is stored once per record.

`zig_build_events`, `zig_test_events`, and `zig_test_timing` expose a stable
event-shaping contract for captured or executed Zig output. Captured text is
parsed without running commands. Executed mode uses the same allow-listed Zig
command vocabulary as runtime jobs and reports argv, cwd, timeout, stdout/stderr
tails, diagnostic summaries, test failures, timing rows, confidence, and
limitations. `zig_build_events` with `command=build` and step names in
`args` builds a Zig 0.17+ project over the build server protocol instead:
per-step events, compile errors decoded from error bundles, a
`build_protocol` object, and one progress notification per finished step
(with `total` set to the steps the build finishes), with stderr parsing as the fallback (see
[build-server-protocol.md](build-server-protocol.md)). The configuration reads,
the session, and a fallback stderr run share the one `timeout_ms`: each process
gets what the earlier ones left, and none starts once it is spent. Test counts
and durations parsed from output saturate at the largest JSON integer instead
of failing, and the build runner's per-test reports (`error: '<test>' failed:`,
`leaked`, `logged`, `terminated with signal`) and run-step failures
(`error: process exited with code 1`) are test or step events, not compile
errors. Captured text has no command, so its `rerun_commands` is empty.

`zigars_validation_history` reads supplied history text or workspace-local
JSONL history and summarizes it as `view: "runs"` (default: last runs and a
failure summary), `view: "failures"` (recurring failure fingerprints), or
`view: "flakes"` (flake candidates with a confidence level), with history
availability. `runs` holds the newest `limit` records (oldest first),
`last_run` is the newest record in the source, `total_run_count` counts every
record, and lines that are not a JSON object, or that nest arrays and objects
more than 64 levels deep, are skipped and counted in `malformed_record_count`.
They are workflow memory over observed records, not a replacement for CI logs.

`zigars_session_snapshot` packages current goal, changed files, validation
state, profile state, workspace metadata, a recommended next action, and
limitations; `handoff: true` wraps it in a portable handoff pack with
recommended next steps. `zigars_decision_record`
previews or appends structured decision records only with `apply=true`; like
the validation history, the append fails without writing when the existing
memory file cannot be read (including one over 4 MiB) and rotates the oldest
lines into an archive file (`memory_rotation`) instead of dropping them.
`zigars_project_memory` searches every record and returns the newest `limit`
matches (`matched_count`, `record_count`, and `malformed_record_count` say how
many there were; a record nested more than 64 levels deep counts as malformed,
as do session-file records `zig_dependency_migrate` reads); it reads those records and, unless
`include_builtins: false`, exposes built-in zigars policies such as
generated-path and apply-gate rules.

`zigars_next_action` routes a `goal` (task, error, or diff text; there is no
separate `error` argument) to zigars tools:
`mode: "route"` (default) returns the next tool steps and also reads
`changed_files` and `last_error`, `mode: "match"` ranks
registered tools using manifest descriptions, keywords, risk, and confidence
metadata, and `mode: "sequence"` returns an ordered tool sequence with
execution-risk markers and a stop condition. All modes are read-only routing
aids.

## Transactional Editing And Refactors

Patch-session tools provide preview-first multi-file editing with explicit
preimage evidence. `zigars_patch_session_create` records current file identities
and generated/vendor policy for the requested paths. `zigars_patch_session_preview`
returns per-file diffs plus `expected_preimages`; `zigars_patch_session_apply`
writes only with `apply=true`, matching expected preimages, and editable source
paths. Paths are resolved through the workspace sandbox first; edit policy,
duplicate detection, and results use the canonical workspace-relative path, so
`./src/a.zig` and a symlink to it are the same file, and version-control
metadata such as `.git/` is never editable. Before the first source write, an
applied session archives its preimages under
`.zigars-cache/patch-sessions/<id>+<hash>/apply-<n>/` (the session id in lower
case plus 16 hex digits of the SHA-256 of the exact id, so ids that differ
only in case never share a directory, even on a case-insensitive filesystem)
and appends a JSONL history record. Archives are created readable by their
owner only, and an apply never reuses an archive directory that already
exists. Once the source writes begin they run to the end, or roll back,
even if the call is cancelled meanwhile: a cancellation is honoured only
before the first source write. If a later write fails, the files already
written are restored. Every write keeps the replaced file's permission bits,
and a file that already holds the new content is not rewritten. Session ids
may contain only letters, digits, `.`, `_`, and `-`, and a `goal` is at most
4096 bytes. The history is bounded at 8 MiB: when it would outgrow that, its
oldest lines are dropped and a `zigars_patch_session_history_truncated` marker
opens the file, so a revert whose session lost its earliest applies reports
`history_truncated: true` (on its result, or on its `not_found` /
`already_reverted` refusal) instead of silently ignoring them.
`zigars_patch_session_revert` reads only that server-side history (it takes no
inline history), undoes every recorded apply of the session newest first, and
restores only files whose current hash still matches the recorded session
output, whose path is still editable, and whose archived preimage matches the
recorded hash; anything else blocks the revert before a file is written. Each
file entry reports its `action` and any `blocked_reason`.
`zigars_patch_session_validate` delegates to the validation workflow with
session or edit-derived changed files.

Generated and vendor policy tools make non-source paths explicit.
`zig_generated_file_trace` classifies one path, `zigars_edit_policy_check`
checks files or patch text before broad edits, and `zigars_generated_route`
returns likely source inputs and regeneration commands. These tools are routing
aids; they do not expand workspace path access or edit generated output.

Refactor helpers are intentionally conservative and diff-first.
`zig_organize_imports` sorts and deduplicates complete single-line top-level
`@import` declarations together with their doc comments (multi-line and
computed imports stay in place), `zig_update_imports` performs exact
`@import("...")` path replacements, `zig_move_decl` moves a parsed top-level
declaration with its own doc comments between two different files, and
`zig_extract_decl` extracts an explicit line range to another file
(`start_line` and `end_line` are one-based and inclusive). A file
being rewritten must already exist (a missing one is a `file_not_found` error
and nothing is created); only the receiving file of a move or extraction may be
new. Each writes only with
`apply=true`, refuses a rewrite whose Zig or ZON output has parse errors its
input did not have (`syntax_check`), and returns limitations plus validation
guidance. Like a patch session, a refactor that has started writing finishes
or restores every file even if the call is cancelled meanwhile.
`zig_format` and `zig_patch_preview` with `apply=true` leave a file that
already holds the result untouched.
Batched code actions are not offered: inspect actions with `zig_code_actions`
and preview them one at a time with `zig_code_action_preview`, which returns
the selected action's edits without writing source.

## CI, Release, And API Evidence

CI evidence tools consume artifacts that already exist and keep local execution
separate from interpretation. `zig_ci_ingest` parses inline or workspace-local
logs, GitHub-style annotations, JUnit, and SARIF into failure records with
parser confidence, raw-reference hashes, limitations, and next actions.
`zig_ci_repro_plan` turns those records and changed-file hints into candidate
local commands without running them, while `zig_ci_failure_map` groups parsed
failures by file and kind for triage. Raw CI artifacts remain authoritative.

Release planning tools are read-only evidence organizers. `zig_release_plan`
lists observed and missing validation, CI, API, docs, dependency, security, and
changelog evidence, then names the release gate commands that still need to
pass. `zig_semver_suggest` classifies supplied API/release text into a
conservative bump suggestion, `zig_release_notes_draft` produces editable notes
from supplied evidence, and `zig_release_evidence_pack` packages evidence
pointers and verification commands for review. None of these tools tag,
publish, or mark skipped checks as passed.

API lifecycle tools use public-declaration snapshots as review evidence.
`zig_api_baseline_init` previews or writes a `.zigars-cache` baseline artifact
only with `apply=true` and reports artifact/preimage identities. `zig_api_check`
compares a supplied or workspace baseline with current source (`mode:
"baseline"`, the default) or one file with a git revision or inline before
text (`mode: "git"`) and reports added, removed, changed, and likely breaking
entries.
`zig_api_docs_diff` checks public declaration names against supplied docs text
or a docs file. These are source-text and snapshot checks, not ABI or behavior
proofs.

## Docs, Examples, And Dependency Security

Docs-oracle tools expose local documentation evidence without network access.
`zig_docs_index_build` and `zig_docs_query` scan README, docs files, and source
comments with source-family labels and skipped-file counts; its `autodoc`
argument adds inline autodoc text to the query. `zig_std_item` with
`mode: "signature"` and `zig_lang_ref_search` with `mode: "item"` wrap local
Zig stdlib and language-reference lookup in the same evidence/limitations
envelope. `zig_autodoc_ingest` normalizes supplied autodoc JSON or text into
response-local entries.

Example-validation tools parse text but do not execute it.
`zig_doc_example_check` extracts fenced Zig snippets from supplied docs content
or a docs file and parses them with `std.zig.Ast`; `zig_snippet_check` checks one
inline snippet; `zig_readme_command_check` extracts Zig shell commands from
README-style text and marks them unsafe for automatic execution.

Dependency and security tools inspect `build.zig.zon` and supplied scanner
evidence. `zig_dependency_update_plan`, `zig_dependency_fetch_check`,
`zig_dependency_lock_audit`, and `zig_dependency_impact` plan updates, fetch
verification, lock/hash review, and likely source impact without fetching
packages. `zig_dependency_impact` compares the `before` and `after`
build.zig.zon texts (a side that is not given is the workspace build.zig.zon)
into `manifest_changes` (added, removed, or changed entries with the
`changed_fields` among url, hash, and path), then lists the workspace Zig files
that mention `dependency` or, without it, any dependency that changed.
`zig_deps_add` writes a dependency named after a Zig keyword as `.@"name"`,
and checks a `path` dependency against the sandbox-resolved location of the
manifest, so neither an absolute `manifest_path` nor a symlink lets it point
out of the workspace. `zig_sbom` previews or writes a CycloneDX-style SBOM artifact only
with `apply=true`. `zig_zat_scan` and `zig_osv_scan` ingest externally produced
reports when supplied, otherwise they return explicit unavailable results
instead of contacting services. `zig_dependency_security_report`,
`zig_dependency_provenance`, `zig_dependency_license_summary`, and
`zig_github_dependency_submit_plan` summarize observed security, origin,
license, and dependency-submission evidence for human or CI review.

## Release Drift Tools

`zigars_docs_drift_check`, `zigars_release_claim_check`, and
`zigars_tool_index_check` are fast, read-only guards for public docs and
generated index drift. They return structured checks with `ok`, evidence source,
limitations, and resolution. They do not replace `zig build docs-check`,
`zig build json-check`, or `zig build release-check`; they are agent-facing
preflight checks that make missing generated-index entries and over-broad claim
tokens visible before the full gate runs.

Static-analysis tools use a shared confidence and capability-tier contract.
Structured results include `analysis_kind`, `capability_tier`, `confidence`,
`confidence_class`, `source_coverage`, `limitations`, `verify_with`,
`evidence_basis`, `cross_check`, and a `recommended_cross_check`. Text results
carry the same metadata beside their human-readable body. Treat
`advisory_orientation` tools as navigation aids: `zig_dead_decl_candidates`
still needs reference checks before deletion, `zig_api_check` has a public
declaration line comparison basis with known blind spots, and `zig_test_select`
returns recommendations unless a stronger dependency model validates them. Use
`parser_backed` tools such as `zig_decl_summary`, `zig_imports` (`mode: "file"`),
`zig_test_discover` (`engine: "ast"`), `zig_semantic_index_build`, `zig_semantic_query`,
`zig_semantic_decl`, `zigars_impact` (`mode: "semantic"`), and
`zig_test_select` (`mode: "semantic"`) when syntactic precision matters. Parser-backed results
expose `parse_status`, `partial_result`, `result_complete`, and
`parse_error_count` so malformed source cannot look complete. The semantic
`zigars_impact` and `zig_test_select` results drop to `confidence: "low"` with
an "index truncated" unknown when the index stopped at its `limit` before
covering every Zig file (`inspected.scan_truncated`), and to `"medium"` when it
is partial for unreadable files or parse errors.

Workspace-scanning static tools also say how much of the workspace they read.
Files are taken in sorted path order up to a file cap, reported as
`scan_limit`; `scan_truncated`, `matched_file_count`, and `omitted_file_count`
say whether the cap left files out. A directory the scan cannot open or read
(for example permission denied) is skipped rather than failing the scan, and
is counted in `unreadable_dir_count` (also `walk_errors`) with the first paths
in `unreadable_dirs`. On tools whose `limit` caps returned records (tests,
matches, sites, operations, helpers), `limit` does not shrink the scan: they
scan at least 2000 files, more when `limit` is larger. `zig_module_surface`
returns at most `limit` entries in each list and reports the full totals
(`public_export_count`, `re_export_count`, `consumer_count`,
`unused_export_count`); `zig_symbol_dossier` does the same for `declarations`
and `tests` (`declaration_count`, `test_count`). Both set `truncated` when a
list was cut. When the cap or an
unreadable directory left files out, `partial_result` is true, `confidence`
drops one tier, and `limitations` says why, since a missing match is then not
evidence of absence.

Parser-backed results also name the two Zig releases involved. zigars parses
with the `std.zig.Ast` compiled into its own binary, while the project builds
with the configured `zig`, and syntax changes between minor releases (Zig 0.17
removed the `**` array repetition operator, for example). Every parser-backed
result carries `toolchain` (`parser_zig_version`, `project_zig_version`,
`project_version_source`, `minimum_zig_version`, `match`, `supported_window`,
`project_in_supported_window`) and `toolchain_mismatch`. The project version
comes from `zig version` of the configured Zig, cached per zig path, PATH, and
resolved executable (a version manager that re-points its shim invalidates the
entry), with build.zig.zon `minimum_zig_version` as the fallback. When the
major.minor releases differ, the result gains a limitation, its `confidence`
drops one tier, and `syntax_crosscheck` reports the project toolchain's own
`zig ast-check` verdict (`ok`, `stderr_excerpt`, `agreement`, `note`) for the
analyzed file, or for a bounded sample of workspace files (files the in-process
parser rejects first) for workspace tools. When the two verdicts disagree the
result says so explicitly in `syntax_crosscheck.note` and `limitations`, for
example "the in-process Zig 0.17.1 parser reported syntax errors in
src/legacy.zig, but the project toolchain (Zig 0.16.0) accepts the file".
Because of the version probe and cross-check, parser-backed tools declare
`executes_backend` and are not advertised as `readOnlyHint`; they never run
builds, tests, or project code. `zig_snippet_check`, `zig_doc_example_check`,
and the `zigars://file/{+path}/symbols` and `.../imports` resources report the
same metadata from the version cache only and never spawn a cross-check.
`zigars_workspace_info` shows the cached comparison, and `zigars_doctor`
reports it as the `parser_toolchain` check (it runs `zig version` only with
`probe_backends=true`). zigars supports projects on Zig 0.16.x and 0.17.x.

`zig_build_graph`, `zig_build_targets`, and `zig_build_options` are
compiler-backed on Zig 0.17+. When `zig version` reports 0.17 or newer they
run exactly `zig build --print-configuration` in the workspace root and read
the configuration the compiler resolved: every step with its owner (`root` or
a dependency package) and dependency edges, top-level step descriptions and
the default step, compile artifacts (kind, root name, whether and how they are
installed, which top-level steps reach them), tests and the run steps that
execute them, and the registered `-D` options with types and descriptions.
Those results report `evidence_source: compiler_backed` and
`capability_tier: compiler_backed`. Running that command executes the
project's `build.zig`, can fetch missing build.zig.zon dependencies, and
writes `.zig-cache`, so the three tools declare `executes_project_code` and
take `timeout_ms` (default 300000). The configuration has no module table, so
modules, imports, and source-file owners still come from the build.zig text
scan (`heuristic_fields` lists them). On Zig 0.16 or an unknown version, when
the configure run fails or times out, or with `source: "heuristic"`, the tools
return the heuristic text scan (`evidence_source: heuristic`,
`capability_tier: advisory_orientation`) and `compiler_probe` says why:
`status` (`used`, `skipped`, `failed`), `reason`, `project_zig_version`,
`print_configuration_support`, `executed_build_script`, `exit_code`, and a
bounded `stderr_excerpt` (for example a build.zig compile error). The reason
is also appended to `limitations`. `zig_build_options` merges build.zig line
references into compiler-backed options by name and lists options the text
scan found that the configure run did not register under
`unregistered_scanned_options`. The Zig 0.17 build server protocol
(`zig build --listen=-`), which `zig_build_events` uses for `command=build`
with step names, is described in
[build-server-protocol.md](build-server-protocol.md).

Generated build hints follow the project's Zig release too. Zig 0.17 renamed
the `-Doptimize` values to `debug`, `safe`, `fast`, and `small`; it still
accepts the `Debug`, `ReleaseSafe`, `ReleaseFast`, and `ReleaseSmall` spellings
that Zig 0.16 requires. `zig_build_options` and `zig_io_migration_scan` spell
the values for the cached project version and fall back to the 0.16 spelling,
which both releases accept, when the version is unknown. Zig 0.17 also replaced
`--zig-lib-dir` with `--zig-lib=`; forwarded build and compiler arguments
reject both because either would swap the configured toolchain's library.

`zig_io_migration_scan` keeps its name but now covers two migrations, chosen
with `migration`: `0.15-0.16` (std.io to std.Io) or `0.16-0.17`. Without the
argument it uses the migration that ends at the project's Zig release, read
from the version cache or build.zig.zon without spawning: `0.15-0.16` for a
0.16 project, and `0.16-0.17` for a 0.17 project or an unknown version.
`migration_selection` says which applied. The 0.16-0.17 table covers the
removed `**` repetition operator (a one-element `[_]T{x} ** N` becomes
`@as([N]T, @splat(x))`), `@intFromEnum` to `@backingInt`, `@enumFromInt` to
`@fromBackingInt(@intCast(x))`, `std.meta.fields` and the parallel-array type
info (`field_names`, `field_types`, `decl_names`, `param_types`,
`param_attrs`), `std.meta.declarations` returning names, the removed
`std.builtin.Type` helper structs, `Allocator.dupeZ` to `dupeSentinel`,
`std.zig.Ast.parse` options, `b.args` to `run.addPassthruArgs()`, `@cImport`
to a build.zig translate-c module, `std.builtin` to `std.lang`, and the removed
`zig build` flags `--zig-lib-dir`, `--global-cache-dir`, and
`--build-runner`. Every finding has `rule_id`, `line`, `column`, `pattern`,
`suggested_replacement`, `confidence` (`exact`, `likely`, `manual_review`), a
per-file `verification_command`, and `fmt_auto_migrates`; the result lists the
whole `rules` table. Zig 0.17 `zig fmt` migrates the two builtin renames by
itself. Matching is line based on comment- and string-masked source, so flag
rules only see `.zig` files and multi-line constructs can be missed.

The semantic
index cache records declarations, imports, tests, source locations, cache hits,
refreshes, and evidence sources; `zig_code_index_export` and `zig_scip_export`
preview workspace-local JSON artifacts and write only with `apply=true`.
Semantic impact and test-selection tools report affected files, importers,
declarations, tests, public API, recommended checks, unknowns, skipped
validation, and conservative fallback commands; they do not prove that
unselected tests can be skipped.
`zig_semantic_refs` and `zig_semantic_callers` use ZLint `--print-ast` symbol
references when the configured backend supports it, then fall back to bounded
source scans with explicit limits. Because they run that backend, they declare
`executes_backend`: they carry no `readOnlyHint`, and `zigars_tool_call`
refuses them.

ZLint-backed tools are optional and separate from zwanzig. `zig_zlint` runs a
configured ZLint-compatible executable and normalizes diagnostics into findings
with rule, severity, location, fingerprint, and summary fields.
`format: "sarif"` converts those normalized findings to SARIF 2.1.0, and
`zig_zlint_rules` normalizes rule metadata when the installed binary exposes a
rule-catalog flag; otherwise it reports a capability fallback. `zig_zlint_fix`
previews the exact ZLint `--fix` argv and runs it only with `apply=true`.
`zig_lint_compare`, `zig_lint_gate`, `zig_lint_profile`, `zig_lint_fix_plan`,
`zig_lint_baseline`, `zig_lint_suppressions`, and `zig_lint_trend` consume
normalized findings for consensus, policy, fix planning, baselines,
suppressions, and before/after reporting; `zig_lint_trend` takes `before` and
`after` as inline findings JSON, not file paths. Verify release decisions with Zig
compiler, ZLS, CI, or optional ZLint/zwanzig-backed tools. `zlint_backed` and
`zwanzig_backed` tools report their tier and do not require those binaries to
be installed for default zigars operation.

CI artifact tools use an explicit artifact contract. `zig_ci_annotations`
reports `parser_confidence`, `parsing_basis`, limitations, parse summaries, and
raw `zig ast-check` output. `zig_junit` is command-level JUnit, not inferred
per-test JUnit, and embeds that contract in XML properties. `zig_matrix_check`
returns direct per-entry `ok`, `zig`, `command`, and `failure_summary` fields.
See [ci-artifacts.md](ci-artifacts.md) for integration examples.

`zigars_doctor` accepts optional `probe_backends` and `timeout_ms` arguments. Use
backend probes when a client reports `PermissionDenied`, missing formatter/ZLS
tools, or unclear executable-path failures. Probe results are cached for the
server process and surfaced through `zigars_workspace_info` and `zigars_metrics`.

Docs tools are intentionally split by source, and each source reports
provenance/completeness. Bundled builtin and language-reference data is keyed
by Zig release (0.16 and 0.17). The release is chosen from the project's Zig
version: the `zig env` snapshot of the configured Zig first, then the cached
`zig version` or build.zig.zon `minimum_zig_version`, and the newest bundled
release when the version is unknown. `index_metadata` reports
`selected_release`, `release_match` (`exact`, `project_older_than_bundled`,
`project_newer_than_bundled`, or `project_version_unknown`),
`project_zig_version`, and `project_version_source`.

The docs tools (`zig_builtin_list`, `zig_builtin_doc`, `zig_std_search`,
`zig_std_item`, `zig_lang_ref_search`) start no process. zigars runs `zig env`
once at startup and keeps its output as a snapshot; when the configured Zig
executable changes later, the snapshot is taken again after the next command a
command-running tool starts (`zig_format_check`, `zig_check`, `zig_build`,
...). Without a snapshot for the current Zig, the builtin tools use the bundled
catalog, and `zig_std_search`, `zig_std_item`, and `zig_lang_ref_search` return
an error whose `resolution` says the snapshot is missing.

`zig_builtin_*` records the active Zig version from that snapshot and lists the
configured toolchain's own builtin names when its
`std/zig/BuiltinFn.zig` is readable (source `toolchain_builtin_source`,
`source_scan`, versioned with the `zig env` version). Otherwise it lists the
bundled catalog of the selected release (source `bundled_zig_builtins`,
`partial_curated`, version `0.16` or `0.17`). Each bundled name set was taken
from that release's `BuiltinFn.zig` (Zig 0.16.0 and 0.17.1); signatures and
summaries are curated by zigars. Zig 0.17 adds `@backingInt`,
`@fromBackingInt`, `@divCeil`, and `@SpirvType` and removes `@cImport`,
`@cInclude`, `@cDefine`, and `@cUndef`. It keeps `@intFromEnum` and
`@enumFromInt` only as deprecated aliases, which Zig 0.17 `zig fmt` rewrites to
`@backingInt(x)` and `@fromBackingInt(@intCast(x))`. Entries carry `status`
(`available` or `deprecated_alias`) and, where relevant, `replacement`,
`previous_name`, `introduced_in`, and `removed_in`. `zig_builtin_doc` reports
`other_release_matches` with `no_result_reason`
`builtin_not_in_selected_release` when a builtin exists only in the other
bundled release. Builtin metadata includes `drift_check_status`, which compares
the toolchain's names with the bundled catalog of the selected release, and
`active_builtin_source_path`.
`zig_std_search` scans local Zig standard-library `.zig` source files and is
marked `source_scan`. `zig_std_item` extracts adjacent triple-slash doc comments
for declaration matches and returns `qualified_name`, `import_hint`, and
`source_scan_limitations`. `zig_lang_ref_search` searches language-reference
sections and reports whether it used `installed_langref_html` (versioned with
the project toolchain) or `bundled_langref_index` (versioned with the selected
release and marked `partial_curated`). It probes paths under the toolchain lib
directory, including `../doc/langref.html` where official release archives
install it; pip and some distribution packages ship no language reference, so
those use the bundled index. It does not scan Zig autodoc implementation files.
Installed language-reference metadata includes `installed_doc_available`,
`fallback_reason`, and `parse_failure_count` so fallback mode is explicit
rather than silent.

Structured docs outputs use the same contract across builtin, stdlib source, std
item, and language-reference workflows: `source`, `completeness_level`, `query`,
`limit`, `result_count`, `no_result_reason`, `ranking`, and `index_metadata`.
The top-level `completeness_level` mirrors `source.completeness` so clients do
not need to parse nested provenance before deciding whether a result is
complete, source-scanned, or partial curated fallback. The `source` object
includes `id`, `label`, `provenance`, `completeness`, explicit
`version`/`version_status`, and `path`/`source_path` when a local file or
directory is known. `index_metadata` records the in-memory index strategy,
source roots, per-call creation status, scanned/skipped counts where applicable,
and curated fallback status. Stdlib and installed language-reference hits also
include result-level `source_path` for the exact local file behind the match.
Text output of the docs tools is a human-readable projection of the same
contract. `output_format: "json"` on `zig_builtin_list`, `zig_builtin_doc`,
`zig_std_search`, `zig_std_item`, and `zig_lang_ref_search` is the preferred
interface for agents that need stable result metadata; the `_json` companion
tools were retired.

High-signal discovery keywords include:

- `agent`, `agent client`, `mcp client`, `codex`, `claude`, `gemini`,
  `hermes`, `context pack`, `next action`, `validate patch`,
  `validation plan`, `validation run`, `build events`, `test events`,
  `validation history`, `handoff`, `project memory`, `capability match`,
  `tool sequence`, `failure fusion`, `impact analysis`
- `fmt`, `formatter`, `formatting`, `zig fmt`
- `toolchain`, `version manager`, `mise`, `asdf`, `zvm`, `zigup`
- `doctor`, `health`, `workspace`, `permission denied`
- `compile error index`, `changed files`, `dependency inspector`
- `build options`, `target matrix`, `test failure triage`, `symbol cache`
- `semantic index`, `semantic query`, `references`, `callers`, `code index`,
  `scip`, `semantic impact`, `semantic test select`
- `ci ingest`, `ci repro`, `failure map`, `release plan`, `semver`,
  `release notes`, `api baseline`, `api docs diff`
- `docs query`, `autodoc`, `doc examples`, `snippet check`, `readme commands`
- `dependency update`, `dependency fetch`, `lock audit`, `sbom`, `osv`, `zat`,
  `security report`, `license`, `provenance`
- `patch session`, `transactional edit`, `rollback`, `preimage`,
  `generated route`, `vendor`, `refactor`, `move declaration`,
  `extract declaration`, `update imports`, `organize imports`
- `zls`, `lsp`, `diagnostics`, `hover`, `definition`, `references`
- `zlint`, `zwanzig`, `lint`, `lint compare`, `lint gate`, `lint baseline`,
  `suppressions`, `trend`, `sarif`
- `zflame`, `profile`, `profile plan`, `external capture`, `flamegraph`
- `coverage`, `coverage baseline`, `coverage budget`, `benchmark`,
  `bench baseline`, `performance budget`, `profile regression`, `samply`,
  `tracy`, `profile artifact`, `performance evidence`
- `debug`, `lldb`, `core dump`, `sanitizer`, `panic`, `crash repro`,
  `heaptrack`, `valgrind`, `callgrind`, `fuzz`, `afl`, `libfuzzer`, `corpus`
- `binary size`, `objdump`, `dwarf`, `symbolize`, `qemu`, `cross target`,
  `embedded`, `microzig`, `board`, `firmware`, `flash`

Source-mutating tools are preview-first and require `apply=true` to write:

- `zig_format`
- `zig_patch_preview`
- `zigars_patch_session_apply`
- `zigars_patch_session_revert`
- `zig_move_decl`
- `zig_extract_decl`
- `zig_update_imports`
- `zig_organize_imports`
- `zig_zlint_fix`
- `zig_deps_add`
- `zig_deps_remove`
- `zig_deps_upgrade`
- `zig_zon_dep_sync`
- `zigars_project_profile`

`zig_rename` and `zig_code_action_preview` return ZLS workspace edits as
previews and never write source.

Generated output tools such as `zig_code_index_export`, `zig_scip_export`,
`zig_lint_baseline`, `zig_api_baseline_init`, `zig_sbom`,
`zigars_validation_run`, `zigars_decision_record`, `zig_flamegraph`, and
`zig_analysis_graphs` must write to explicit workspace-local output paths and
preserve preview-first apply gates where advertised. Coverage and performance
artifacts from `zig_coverage_run`, `zig_coverage_merge`,
`zig_coverage_baseline`, `zig_bench_run`, `zig_bench_baseline`,
`zig_samply_record`, `zig_samply_import`, `zig_samply_artifact`,
`zig_tracy_capture`, `zig_tracy_artifacts`, and `zig_perf_evidence_pack` follow
the same preview/apply provenance rule. Runtime diagnostic artifacts from
`zig_heaptrack_run`, `zig_valgrind_memcheck`, `zig_callgrind_report`,
`zig_afl_run`, `zig_libfuzzer_run`, and `zig_qemu_test` also follow this rule.
`zig_profile_plan`, `zig_debug_plan`, `zig_fuzz_plan`, `zig_cross_smoke`,
`zig_target_runtime_plan`, `zig_microzig_plan`, `zig_board_profile`, and
`zig_flash_plan` are planning tools; external capture, debugger, fuzzer,
emulator, and flash semantics remain with the selected backend.
`zig_flamegraph` requires an explicit zflame format and returns
argv/backend/probe/compatibility metadata with the SVG path.
`zig_flamegraph_diff` also reports the diff-folded intermediate, defaulting to
`.zigars-cache/profile/diff-<n>.folded` unless an explicit workspace-local
`intermediate` path is supplied. Without `apply=true`, `zig_flamegraph` and
`zig_flamegraph_diff` write only `.svg` (and `.folded`) files under
`.zigars-cache/` or `zig-out/`, and `zig_analysis_graphs` writes only into a
directory under them; any other location returns
`artifact_output_requires_apply`. No artifact writer overwrites Zig, ZON, or
C-family source or `.git/`, even with `apply=true`; such a target returns
`protected_source_path`.
