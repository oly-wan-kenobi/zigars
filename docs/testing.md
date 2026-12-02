# Testing And Coverage

zigars uses layered tests so transport behavior, tool registration, and backend
argument wiring are checked separately from the unit tests.

## Local Gate

Run the same release-style gate used before publishing:

```sh
zig build release-check
```

`release-check` is intentionally broader than test execution. It also checks
formatting, generated docs/JSON drift, `zig build test`, ReleaseSafe
compilation, the HTTP smoke and stdio fixtures against the ReleaseSafe binary,
kcov coverage (unit binaries plus HTTP/stdio fixtures against the Debug
binary), fake-backend conformance report contracts, backend scenario manifest drift,
artifact hygiene, architecture guard, hex architecture inventory, public MCP
contracts, structured tool/resource/CLI error contracts, line-budget headroom,
workflow permissions, and public claim/security/capability documentation checks.

For targeted checks:

```sh
zig build test
zig build smoke
zig build stdio-fixtures
zig build backend-contract-scenarios
zig build backend-conformance-contract
zig build coverage
zig build architecture-guard
zig build hex-architecture-inventory
zig build public-contracts
zig build dist release-asset-smoke
```

`zig build docs-check` verifies the generated tool index. It does not validate
every Markdown link in roadmap or proposal files. When docs move or archived
analysis notes are removed, run a Markdown link scan as a separate review step
and fix broken repository-local links before merging.

## Testing By Layer

Business behavior belongs in the fastest typed layer that can express it:

| Layer | Primary assertions |
|---|---|
| Domain | Parsers, classifiers, path policies, coverage/diagnostic/benchmark models, source-analysis contracts, and other pure value transformations. Domain tests should not import MCP or concrete effects. |
| App/use case | Workflow orchestration, risk/apply decisions, typed errors, port call sequencing, artifact provenance, backend-unavailable paths, and workspace rejections. Use `src/testing/fakes/**` and assert typed results, not MCP `ToolResult` or `structuredContent`. |
| MCP adapter/server | JSON argument decoding, defaults, schema compatibility, public field names, `ToolResult` shape, structured error mapping, resource/prompt routing, tasks, completions, pagination, and transport-specific contracts. |
| Infra | Concrete process, workspace, artifact, backend, ZLS, runtime-state, and persistence behavior. Temp directories and fake binaries are appropriate when the effect itself is under test. |
| Integration | Public behavior from the built `zigars` binary over HTTP or stdio. Integration fixtures assert MCP schema, transport, tool-call, artifact, resource, prompt, and report contracts; they do not assert internal module paths or handler implementation details. |

`src/testing/fakes` is the sanctioned fake-port layer. Its fakes own copied
expectations and call records, fail stale argv/write bytes or unexpected calls,
and expose `verify()` so missing expected port interactions fail at the
use-case layer.

When behavior moves out of an MCP handler, add domain or app/use-case coverage
for the moved policy. Smoke or stdio fixtures are still needed for public
transport shape, but they are not the primary place to prove business behavior.

## Unit Tests

`zig build test` runs five compiled test binaries: `zigars-lib-tests`,
`zigars-exe-tests`, `zigars-tools-tests`, `zigars-fuzz-tests`, and
`zigars-cancellation-tests` (the cancellation primitives, a module of their own
so the other binaries do not run their tests). The first four are installed by
`zig build install-test-bins` for coverage and have non-zero floors in
`tools/coverage/coverage_config.zig`, including the executable module and fuzz
corpus smoke, so the release summary cannot pass with an untested installed
binary entrypoint or missing fuzz smoke coverage. The suites cover CLI
startup helpers and embedded version wiring, CLI parsing and deinit ownership,
workspace sandboxing, strict symlink rejection, command execution, argument
validation, tool risk metadata, output-limit handling, docs/index metadata,
source-write gating, diagnostics retention, ZLS session behavior with a fake LSP
server, heuristic analysis fixtures, public manifest invariants, and the
pure-Zig release helpers.

## MCP Smoke Tests

`zig build smoke` starts zigars over HTTP and checks `initialize`,
`tools/list`, `zigars_capabilities`, `zigars_doctor`, and representative tool calls
against `tests/fixtures/http-smoke.expect.json`. The smoke reads the server's
per-launch bearer token from `.zigars-cache/http-<port>.token` and sends it on
every request, opens an MCP session with `initialize`, and sends its
`Mcp-Session-Id` on every later request. It checks that the token file is
owner-only, that stderr names it without printing the token, and that a clean
shutdown removes it; a second short run checks that `--http-no-auth` serves
without a token and warns. The fixture's `transport_cases` matrix pins the
Streamable HTTP contract over raw sockets: 401 with `WWW-Authenticate` for a
missing, wrong, repeated, or non-Bearer credential (checked after Host and
Origin, before the method); 202 for notifications and client responses; 400,
404, 403, 415, 406 (a GET that does not accept SSE), 405 (with `Allow`), 411,
and 413 rejections; chunked bodies; DELETE ending one of two independent
sessions; and 2026-07-28 requests served without a session, with
`HeaderMismatch` (-32020), unsupported-version, envelope, and method-not-found
rejections and a Base64 `Mcp-Name`. A streamed `tools/call`
(`tools/integration/http/http_stream_smoke.zig`) runs `zig_test` on
`tests/fixtures/http-smoke/slow_test.zig` with a progress token and
`Accept: application/json, text/event-stream`, and must get an SSE response
with at least one `notifications/progress` before the response; the same call
from a JSON-only client must get one JSON body. The helper also enforces a
minimum scenario floor from `tools/coverage/coverage_config.zig` so this integration
gate cannot silently shrink. HTTP smoke also exercises the coverage, benchmark,
Samply, Tracy, and performance evidence tool surface in parser or preview modes
so every public performance workflow has a transport-level fixture without
requiring external profiler binaries.

`zig build stdio-fixtures` starts zigars over stdio and uses a temporary
workspace with Zig-backed fake optional backends. It checks newline-delimited
JSON-RPC, formatter preview/apply behavior, semantic impact/test-selection
contracts, validation plans/runs/history, transactional patch apply/revert,
generated/vendor policy routing, preview-first refactor helpers, build/test
event parsing, handoff and project-memory tools, capability routing, zwanzig
JSON/SARIF/rule/graph flows, ZLint diagnostics/SARIF/rules/fix preview
normalization, CI annotation contracts, structured profiling plans, zflame SVG
output metadata, and diff-folded flamegraph generation with intermediate
metadata. The fake backends are intentionally strict about supported argv shapes
so stale flags or option syntax fail before release. The fixture enforces the
configured minimum `tools/call` count before it reports success.

Both drivers send the server's stderr to a capture file under `.zig-cache/`
(never an unread pipe) and fail when it contains DebugAllocator leak reports
(`memory address 0x… leaked:`). A Debug zigars build logs those reports at exit
without changing its exit code, so a clean exit alone would hide per-request
leaks. On any failure the captured stderr tail is echoed into the smoke output.

## MCP SDK Contract And Conformance

The smoke drivers above speak raw JSON-RPC. The `MCP SDK contract and
conformance` CI job also checks a Debug build against the official MCP
TypeScript SDKs and the official conformance suite, all pinned in
[`packages/@zigars/contract-tests`](../packages/@zigars/contract-tests/README.md):

```sh
zig build
cd packages/@zigars/contract-tests
npm ci --ignore-scripts
npm test
node src/contract.mjs ../../../zig-out/bin/zigars
node src/conformance.mjs ../../../zig-out/bin/zigars
```

`src/contract.mjs` uses SDK v1 to check `initialize` and `tools/list` for the
default and full profiles (counts, byte sizes, and a ratchet in
`baseline.json` on tools whose title equals their name and on
`"Tool argument."` descriptions), every `outputSchema` tool's
`structuredContent`, `ping` and `tools/list` during a slow `zig_build`,
cancellation without orphaned processes, leak-free resource reads, and resource
templates expanded with the SDK `UriTemplate`. It also connects the SDK v2
client in default, dual-era, and modern-only mode; the modern-only run happens
because zigars offers 2026-07-28 through `server/discover`.

`src/conformance.mjs` first checks the bearer-token gate against a server
started with `--http-token-file` (`zigars-bearer-auth`: 401 with
`WWW-Authenticate` without the token or with a wrong one, 200 with it). It then
starts one `zigars --transport http --http-no-auth` server, because the
conformance CLI cannot send an `Authorization` header, and runs the generic
`@modelcontextprotocol/conformance` server scenarios against it, all ten of
them, `logging-set-level`, `resources-subscribe`, and `resources-unsubscribe`
included, because the HTTP transport advertises `logging` and
`resources.subscribe`. The runner fails if a scenario's capability disappears
without an `EXPECTED_SKIPS` entry, or if a listed one is advertised again.

## Real Backend Conformance

The default `CI` workflow does not require real optional backend binaries. The
separate `ZLS Conformance` workflow provisions the pinned real ZLS releases on
pushes to `main` and on pull requests (see [backends.md](backends.md)). Before
claiming real ZLS, ZLint, zwanzig, zflame, or diff-folded support in release
notes, run:

```sh
bash .github/scripts/backend-conformance.sh
```

The same check is available as the manual `Backend Conformance` GitHub Actions
workflow. It starts zigars over stdio with real backend paths, probes them through
`zigars_doctor`, runs one representative tool for each backend family, and
verifies zflame/diff-folded SVG artifacts. Use `ZIGARS_ZLS_PATH`,
`ZIGARS_ZLINT_PATH`, `ZIGARS_ZWANZIG_PATH`, `ZIGARS_ZFLAME_PATH`, and
`ZIGARS_DIFF_FOLDED_PATH` when the binaries are not on `PATH`. The check writes
`report.json`, `summary.md`, `stdout.jsonl`, and `stderr.log` under
`.zigars-cache/backend-conformance/` by default, and the workflow uploads those
files as `zigars-backend-conformance`.

`zig build backend-conformance-contract` is the local fake-backend companion
check. It validates that the conformance script still writes the documented
report files and that the release binary can exercise representative ZLS,
ZLint, zwanzig, zflame, and diff-folded tool paths. `zig build release-check`
depends on this contract smoke; real backend certification still requires the
manual script or workflow above.

`zig build backend-contract-scenarios` checks scenario-manifest drift between
`tests/integration/backend-contract/scenarios.zig`,
`tests/integration/backend-contract/SCENARIOS.md`,
`.github/scripts/backend-conformance.sh`, and
`.github/scripts/backend-conformance-contract-smoke.sh`. The public contract
gate also checks backend conformance report invariants: report kind and schema
version, source metadata, claimed backends, compatibility matrix, tool evidence,
artifact entries, SVG artifact validation, and required scenario names.

Samply and Tracy capture tools are not part of the repo-pinned real-backend
conformance script. Projects that depend on those profilers should pin and probe
the exact binaries in their own CI or release workflow, then package the profiler
evidence with `zig_perf_evidence_pack`.

## Coverage

`zig build coverage` installs the Zig test binaries, requires `kcov` on `PATH`,
runs the binaries directly under kcov, and writes `coverage/summary.json`. The
summary records pass/fail status for the library, executable, tools, and fuzz
test binaries, per-binary floors, the configured minimum total test count, Zig
version, measured total/`src`/`tools` line coverage, configured line-coverage
floors, uncovered lines, missing tracked files, and per-floor pass/fail fields.
The floors are defined in `tools/coverage/coverage_config.zig`: total tests at least
500, library tests at least 480, executable tests at least 1, tools tests at
least 26, fuzz tests at least 2, and total/`src`/`tools` line coverage at
96.50%/96.50%/96.00%. The line-coverage floors follow a raise-only ratchet:
they are set from measured CI coverage with a margin for run-to-run seed
variance, may only be raised as coverage improves, and lowering one requires
changing both the constant and its pinned test in the same reviewed commit.
`zig build coverage` and `zig build release-check` always apply these floors;
the build does not install the `zigars-tools` helper, so there is no supported
command for running coverage with a different test-count floor.

The coverage helper writes per-binary reports under `coverage/kcov/`, merges
them, parses Cobertura XML, and fails when kcov is unavailable, produces no
project-source report, or total, `src/`, or `tools` line coverage falls below the
configured floors. It also emits per-file line coverage, uncovered line numbers,
and tracked `src/**/*.zig` or `tools/**/*.zig` files missing from Cobertura.
Uncovered-line and missing-file counts are diagnostics, not gates: kcov sees no
executable lines in comptime-only Zig files (for example the manifest definition
tables), so those files always appear in `missing_files` and a zero-missing gate
would be unsatisfiable.

When the gate fails, the command prints one `coverage failed:` line per reason
to stderr. When a test binary fails under kcov, the summary's `coverage.error`
keeps up to 4 KB of that binary's output. The excerpt starts at the first test
the Zig runner marks `FAIL (`, or is the end of the output when no test is
marked. The full stdout and stderr go to `coverage/kcov/<binary>.failure.log`.
`src/testing/coverage_imports.zig` is the explicit coverage-only import list for
metadata and contract modules that otherwise have no direct unit-test entrypoint;
adding a file there should be a conscious coverage decision, not a substitute
for domain or use-case tests when behavior exists.

Generated and runner outputs are excluded from kcov by
`tools/coverage/coverage_config.zig`, including build caches, release artifacts,
coverage output, and the custom fuzz test runner. The runner is harness code for
Zig's fuzz mode; the fuzz targets themselves live under `src/testing/fuzz_tests.zig`
and remain part of `zig build test` and coverage accounting.

`zig build coverage`, and the coverage command in `zig build release-check`,
also run the HTTP smoke and stdio fixtures under kcov against the Debug
`zigars` binary, so server code paths count toward the floors. That keeps
public transport conformance in the coverage gate while unit binaries keep
typed domain/app/adapter/infra behavior covered. Separately, `release-check`
runs the same HTTP smoke and stdio fixtures against the ReleaseSafe binary
without kcov. The `Test quality summary` CI job uploads the complete
`coverage/` directory as the `zigars-coverage` artifact.

## Continuous Integration

GitHub Actions runs these jobs. `CI` runs on pushes to `main` and on pull
requests. `ZLS Conformance` runs on the same events and on manual dispatch.
`CodeQL` runs on pushes to `main`, on pull requests, and weekly. Scorecard runs
on pushes to `main`, weekly, and on branch-protection changes, and only for the
default branch of a public repository. `Backend Conformance` and
`Release Readiness` are manual; the tag-triggered `Release` workflow is
described in [release.md](release.md).

| Workflow | Job | Runner | Runs |
|---|---|---|---|
| `CI` | `Zig 0.17.1` | Ubuntu | `zig build release-check` (with kcov), `zig build test --fuzz=10K`, `zig build dist release-asset-smoke`, and a `--help`/`--version` CLI smoke of a ReleaseSafe build |
| `CI` | `Test quality summary` | Ubuntu | `zig build coverage`, uploading `zigars-coverage` |
| `CI` | `macOS smoke` | macOS | `zig build fmt-check`, `test`, `release-safe`, `smoke`, and `stdio-fixtures` |
| `CI` | `Windows release gate` | Windows | The pure-Zig gates of `release-check`, without the Linux-bound kcov coverage and bash backend-conformance contract smoke: `fmt-check`, `docs-check`, `json-check`, `backend-contract-scenarios`, `public-contracts`, `artifact-hygiene`, `architecture-guard`, `hex-architecture-inventory`, `test`, `release-safe`, `smoke`, and `stdio-fixtures` |
| `CI` | `MCP SDK contract and conformance` | Ubuntu | The SDK contract and official conformance runs above against a Debug build, uploading `zigars-mcp-contract` |
| `CI` | `npm shim (<os>, <runtime>)` | Ubuntu and Windows, each with Node 18, Node 22, and Bun | `@zigars/mcp` tests (`npm run test:node` or `bun run test:bun`); on Ubuntu also the committed `dist/` sync check (Node 22) and the `@zigars/skills` tests (Node) |
| `ZLS Conformance` | `Real ZLS <zls> with Zig <zig> (<lane>)` | Ubuntu | The `current` and `support-window` real ZLS lanes, uploading `zigars-zls-conformance-<lane>` |
| `CodeQL` | `Analyze (<language>)` | Ubuntu | CodeQL for `javascript-typescript` (the npm packages and scripts) and `actions` (the workflows) |
| `Scorecard supply-chain security` | `Scorecard analysis` | Ubuntu | OpenSSF Scorecard, publishing results and uploading SARIF |

## Public Contracts

`zig build public-contracts` is the direct public MCP drift gate, and it is part
of `zig build release-check`. The authoritative checks live in
`tools/release/public_contracts.zig`, `tools/release/mcp_contracts.zig`, and
`tools/release/backend_contract_scenarios.zig`.

The gate checks:

- no-patch MCP behavior: `build.zig` and `build.zig.zon` must not reintroduce a
  local patched MCP server wrapper, while the first-party adapter keeps explicit
  post-serialization deinit hooks for tools, resources, and prompts;
- advertised capability wiring for completions, resource subscriptions, tasks,
  pagination, task results/cancel/list/get, and completion refs;
- every manifest entry's MCP input schema, required-field count, structured
  invalid-argument result, apply gate for source writes, and plan metadata for
  artifact/backend tools;
- resource and prompt fixture coverage, resource/prompt routing tokens, and the
  public resource URI and prompt-name surface;
- backend conformance report invariants, release-readiness report invariants,
  real-ZLS report invariants, and backend scenario manifest drift.

## Fuzzing

`zig build test --fuzz=10K` runs the bounded parser/classifier fuzz target used
by CI. The target is intentionally small and deterministic enough for pull
requests: it fuzzes Cobertura/LCOV-style coverage parsing, stacktrace and crash
classifiers, path policy checks, and command argument splitting. Longer fuzz
runs remain manual or scheduled work.

`zigars-fuzz-tests` uses the repository's custom runner at
`tools/fuzz_test_runner.zig`, wired from `build.zig`, so the normal test gate can
compile and account for the fuzz target. Run the bounded fuzz command above when
changing parser, classifier, path-policy, coverage-parser, or command-argument
logic.

The MCP coverage workflow is separate from the `zig build coverage` release
gate. The read-only `zig_coverage` tool (`mode` = `map`, `diff`, or `budget`),
`zig_coverage_merge`, and `zig_coverage_baseline` consume supplied LCOV or
zigars JSON evidence; `zig_coverage_run` runs a caller-provided coverage
command only with `apply=true` and records artifact provenance.

## Release Assets

`zig build dist` builds ReleaseSafe archives for every release target and writes
SHA-256 checksums under `dist/assets`. `zig build release-asset-smoke` verifies
the checksums and required archive contents, then extracts and runs the native
archive when the current host matches one of the release targets.
