# Optional Backends

zigars starts and serves core Zig tools with only a `zig` executable. ZLS,
ZLint, zwanzig, zflame, and diff-folded are optional local executables with
server configuration paths. Samply, Tracy, LLDB, heaptrack, Valgrind, AFL++,
LLVM binary tools, QEMU, and flash tools are optional executables that tools run
per call; they are configured at startup with `--backend-path <name>=<path>` or
found on the server's `PATH`. Tools that need one of them return structured
`backend_error` or `tool_error` payloads when the binary is missing or the
platform is unsupported, not a generic MCP failure.

## Compatibility Rules

- zigars builds with Zig `0.17.1` (build.zig.zon declares
  `minimum_zig_version = "0.17.0"`), and the build and CI gates use it. At
  runtime it drives projects on Zig `0.16.x` and `0.17.x`; see
  [Zig and ZLS release lines](#zig-and-zls-release-lines).
- Keep ZLS on the same Zig release line as the project `zig`. A mismatched ZLS
  can start but fail later on syntax, builtin, or standard-library changes.
- Treat ZLint, zwanzig, zflame, diff-folded, Samply, Tracy, LLDB, heaptrack,
  Valgrind, AFL++, LLVM binary tools, QEMU, flash tools, and platform profilers
  as workspace-local tooling dependencies. Pin them in the project's package
  manager, dev shell, or CI image when reproducibility matters.
- Put backends on `PATH` or pass absolute paths with zigars' `--*-path` options.
  Per-call backends (Samply, Tracy, LLDB, heaptrack, Valgrind, AFL++, LLVM
  binary tools, QEMU, flash tools, ZVM) are configured with
  `--backend-path <name>=<path>`; their per-call arguments (`samply_path`,
  `tracy_capture_path`, `lldb_path`, `heaptrack_path`, `valgrind_path`,
  `afl_path`, `objdump_path`, `dwarfdump_path`, `symbolizer_path`,
  `qemu_path`, `zvm_path`, and `flash_tool`) can only repeat the configured
  choice. See [Per-call backends](#per-call-backends).

## Zig And ZLS Release Lines

ZLS tracks Zig by major.minor release: ZLS `0.17.x` pairs with Zig `0.17.x`
and ZLS `0.16.x` with Zig `0.16.x` (ZLS `0.17.0` refuses Zig older than
`0.17.0`). zigars is built with Zig `0.17.1`, but the Zig it drives is whatever
`--zig-path` names, so one zigars binary serves both release lines:

| Project Zig | ZLS | Validated in zigars CI |
|---|---|---|
| `0.17.x` | `0.17.x` | Zig `0.17.1` with ZLS `0.17.0` (`current` lane) |
| `0.16.x` | `0.16.x` | Zig `0.16.0` with ZLS `0.16.1` (`support-window` lane) |

zigars sends an absolute `--zig-path` to ZLS as `initializationOptions`
`zig_exe_path`, so ZLS resolves the standard library and build runner with the
project toolchain instead of the first `zig` on its `PATH`. A bare `zig` is left
to ZLS's own `PATH` lookup. `zig_zls_match_check` reports `status`, the expected
ZLS line, and the validated ZLS release for the configured Zig under `pairing`;
`zig_toolchain_resolve` adds an issue and `zls_pairing_status: "mismatch"` when
the active ZLS is on another release line.

## Version Pinning And Optional CI

Default CI uses fake backend fixtures so zigars can verify command shapes,
structured errors, SARIF/XML/SVG contracts, and artifact metadata without
requiring every optional executable on every runner. Projects that depend on
real ZLS, ZLint, zwanzig, zflame, diff-folded, Samply, Tracy, debugger,
memory-analysis, fuzzing, binary-tool, emulator, flash, or platform-profiler
behavior should add their own backend matrix and pin exact backend versions in
the dev shell or CI image.

Release notes should distinguish fake-backend fixture coverage from real-backend
validation. Claim real backend coverage only when the exact binary and version
were probed or exercised.

There are two supported ways to provide optional backend paths:

- User-provided paths: install backends through your project package manager,
  dev shell, CI image, or local source checkout, then pass absolute paths with
  `--zls-path`, `--zlint-path`, `--zwanzig-path`, `--zflame-path`, and
  `--diff-folded-path`.
- Repo-pinned release validation: maintainers can run the pinned setup script
  in this repository to provision the optional release-validation backends under
  `.zigars-cache/real-backends/bin`. The pins live in
  `tools/release/real_backend_pins.json` and are intended for citable zigars release
  evidence; the default `CI` workflow does not use them, while the `ZLS
  Conformance` workflow uses the pinned ZLS releases on pushes to `main`, on
  pull requests, and on manual dispatch.

The repo-pinned setup downloads ZLS `0.17.0` (tag `0.17.0`, commit
`542462c4ddf045493fa9ca028ee6bc3f38b2754a`) and ZLS `0.16.1` (tag `0.16.1`,
commit `5c1823267369bb358bdad8c5b9a3249e131ab494`) GitHub release assets and
verifies each archive's SHA-256 before installing `bin/zls-0.17.0`,
`bin/zls-0.16.1`, and `bin/zls` (a copy of ZLS `0.17.0`). It also provisions
zwanzig `v0.11.0` from release assets and builds zflame plus diff-folded from
zflame `v0.0.2` commit
`4bb890d891390519bf3eec0ce1d08b8175a175ab`. The zflame source build applies
`tools/release/backend-patches/zflame-pin-zbench-archive.patch`, which replaces a
moving zBench `main` archive URL with the `v0.13.0` tag archive that matches
the upstream-declared Zig package hash. The setup script verifies the zflame
commit and patch checksum before building, and fails if the patch no longer
applies. The Bash setup path supports Linux x86_64/arm64 and macOS x86_64/arm64
for ZLS and macOS arm64 plus Linux x86_64 for zwanzig and the zflame suite; the
manifest records other upstream assets when they exist.

The zflame source build needs Zig `0.16.0`: the pinned zflame sources have not
moved to Zig 0.17, so point `ZIGARS_BACKEND_ZIG_PATH` at a Zig `0.16.0` binary
when `zig` on `PATH` is the Zig `0.17.1` toolchain zigars builds with (the
script falls back to `ZIGARS_ZIG_PATH`, then `zig`). `--zls-only` provisions
just the two pinned ZLS releases and needs no Zig:

```sh
ZIGARS_BACKEND_ZIG_PATH=/path/to/zig-0.16.0/zig bash .github/scripts/setup-real-backends.sh
. .zigars-cache/real-backends/env.sh

bash .github/scripts/setup-real-backends.sh --zls-only
```

The script writes `env.sh`, `checksums.sha256`, and a copy of
`real_backend_pins.json` under `.zigars-cache/real-backends/`. `env.sh` exports
`ZIGARS_ZLS_PATH` (ZLS `0.17.0`) and `ZIGARS_ZLS_SUPPORT_WINDOW_PATH` (ZLS
`0.16.1`), plus `ZIGARS_ZWANZIG_PATH`, `ZIGARS_ZFLAME_PATH`, and
`ZIGARS_DIFF_FOLDED_PATH` without `--zls-only`, for the manual
release-readiness flow. Zig and ZLint remain explicit toolchain inputs: set
`ZIGARS_ZIG_PATH` and `ZIGARS_ZLINT_PATH` to the binaries being validated when
the release intends to claim them. Normal CI must
remain optional-backend-free unless a workflow intentionally opts into this
setup.

Samply, Tracy, LLDB, heaptrack, Valgrind, AFL++, LLVM binary tools, QEMU, and
flash tools are not provisioned by the repo-pinned backend setup. Keep those
binaries in your project environment, either on the server's `PATH` or named at
startup with `--backend-path <name>=<path>` when the default command name is not
appropriate. A per-call path argument such as `lldb_path` is accepted only when
it equals that configured path; see [Per-call backends](#per-call-backends).

The preferred public-release path is the manual `Release Readiness` workflow.
It runs the normal release gate, release-asset smoke, real backend conformance,
and real ZLS conformance, then uploads a single evidence package. Its generated
backend compatibility matrix is the authority for optional-backend claims in
release notes. If a backend is not present in that matrix as passed, say
`not run` or `not claimed` instead of implying support from fake fixtures.

For release-candidate validation against actual optional backends, run the
manual `Backend Conformance` GitHub Actions workflow or execute the same script
locally:

```sh
bash .github/scripts/backend-conformance.sh
```

The script builds `zig-out/bin/zigars` when needed, starts zigars over stdio
with `--profile full` and real ZLS, ZLint, zwanzig, zflame, and diff-folded
paths, runs `zigars_doctor` with backend probes, exercises
`zig_document_symbols`, `zig_zlint` (JSON and SARIF), `zig_zlint_rules`,
`zig_zlint_fix` preview, `zig_zwanzig` (JSON and SARIF), `zig_zwanzig_rules`,
`zig_analysis_graphs` (CFG mode), `zig_flamegraph`, and
`zig_flamegraph_diff`, and verifies the generated SVG artifacts. Configure
non-default paths with `ZIGARS_ZLS_PATH`,
`ZIGARS_ZLINT_PATH`, `ZIGARS_ZWANZIG_PATH`, `ZIGARS_ZFLAME_PATH`, and
`ZIGARS_DIFF_FOLDED_PATH`. It writes release-citable evidence to
`.zigars-cache/backend-conformance/` by default: `report.json`, `summary.md`,
`stdout.jsonl`, and `stderr.log`. The manual workflow uploads the same files as
the `zigars-backend-conformance` artifact. Set `ZIGARS_CONFORMANCE_REPORT_DIR` to
choose a different output directory.

The `ZLS Conformance` workflow runs on every push to `main`, every pull
request, and manual dispatch, and is the artifact to cite when only the
ZLS-backed tool surface needs fresh release evidence. It provisions the pinned
ZLS releases with `setup-real-backends.sh --zls-only`, builds zigars with Zig
`0.17.1`, and runs two lanes: `current` (project Zig `0.17.1`, ZLS `0.17.0`)
and `support-window` (project Zig `0.16.0` through `ZIGARS_ZIG_PATH`, ZLS
`0.16.1`). Each lane starts zigars with the real ZLS binary and exercises
document open, document symbols, hover, diagnostics, formatting, rename
preview, workspace symbols, and `zig_zls_match_check` against a disposable Zig
workspace. The script refuses a ZLS that is not on the project Zig's release
line (override with `ZIGARS_ALLOW_UNPAIRED_ZLS=1`), checks
`ZIGARS_EXPECTED_ZIG_VERSION` and `ZIGARS_EXPECTED_ZLS_VERSION` when set, and
records the lane, versions, and the `zig` that built zigars under `toolchain`
in `report.json`. Run one lane locally with:

```sh
bash .github/scripts/setup-real-backends.sh --zls-only
ZIGARS_ZLS_PATH=.zigars-cache/real-backends/bin/zls-0.17.0 \
  bash .github/scripts/real-zls-conformance.sh
ZIGARS_ZIG_PATH=/path/to/zig-0.16.0/zig \
ZIGARS_ZLS_PATH=.zigars-cache/real-backends/bin/zls-0.16.1 \
  bash .github/scripts/real-zls-conformance.sh
```

## Packaged Setup Catalog

zigars ships a structured backend setup catalog in the server binary. Call
`zigars_backend_catalog` from an MCP client before configuring optional tools. It
covers the six backends with their own server path flag (Zig, ZLS, ZLint,
zwanzig, zflame, and diff-folded) and returns each one's path flag, default
command, current configured path, probe argv, compatibility rule, related zigars
tools, and install strategy. The per-call backends configured with
`--backend-path` are not in the catalog; see
[Per-call backends](#per-call-backends).

The same catalog is embedded in `zigars_capabilities` (`view: "full"`) under
`backend_setup`, so release
archives include a machine-readable setup contract instead of only prose setup
notes. Use it to generate project docs, dev-shell checks, or CI bootstrap output
without scraping this document.

`zigars_backend_install_plan` is the setup-oriented companion to the catalog. It
returns backend-specific commands, compatibility notes, and verify steps for a
selected backend and package manager, but it never installs packages or mutates
the developer environment. `zigars_setup_guidance` with `topic: "backend"`
reports unresolved backend policy questions such as which optional tools should
be release-claimed and how they will be pinned.

`zigars_dev_env_generate` can preview or write pinned setup artifacts for mise,
asdf, Nix, devcontainer, and GitHub Actions. Generated files are workspace
artifacts and require `apply=true`; applied artifacts are recorded in the zigars
artifact registry with provenance.

## Configuration

All backend path flags are optional:

```sh
zigars \
  --workspace /path/to/project \
  --zig-path "$(command -v zig)" \
  --zls-path "$(command -v zls)" \
  --zlint-path "$(command -v zlint)" \
  --zwanzig-path "$(command -v zwanzig)" \
  --zflame-path "$(command -v zflame)" \
  --diff-folded-path "$(command -v diff-folded)"
```

Use a wrapper script when a backend needs environment variables, a version
manager wrapper, or a project-local build artifact:

```sh
#!/bin/sh
exec /path/to/repo/.tools/zwanzig "$@"
```

Then pass that wrapper with `--zwanzig-path`.

### Per-call backends

Tools that run other optional executables (ZVM, Samply, Tracy, LLDB, heaptrack,
Valgrind, AFL++, the LLVM binary tools, QEMU, and flash tools) take their
executable from server configuration only. Configure one with the repeatable
`--backend-path <name>=<path>` flag:

```sh
zigars \
  --workspace /path/to/project \
  --backend-path zvm=/opt/zvm/bin/zvm \
  --backend-path lldb=/opt/llvm/bin/lldb \
  --backend-path qemu-aarch64=/opt/qemu/bin/qemu-aarch64 \
  --extra-zig-path /opt/zig-0.17/zig
```

| Name | Used by | Per-call argument |
| --- | --- | --- |
| `zvm` | `zigars_zvm_probe` (and the default in the ZVM plan tools) | `zvm_path` |
| `samply` | `zig_samply_record` | `samply_path` |
| `tracy-capture` | `zig_tracy_probe`, `zig_tracy_capture` | `tracy_capture_path` |
| `lldb` | `zig_debug_plan`, `zig_lldb_backtrace`, `zig_core_inspect` | `lldb_path` |
| `heaptrack` | `zig_heaptrack_run` | `heaptrack_path` |
| `valgrind` | `zig_valgrind_memcheck`, `zig_callgrind_report` | `valgrind_path` |
| `afl-fuzz` | `zig_afl_run` | `afl_path` |
| `llvm-objdump` | `zig_objdump_summary` | `objdump_path` |
| `llvm-dwarfdump` | `zig_dwarfdump_check` | `dwarfdump_path` |
| `llvm-symbolizer` | `zig_symbolize` | `symbolizer_path` |
| `qemu-aarch64`, `qemu-arm`, `qemu-riscv64`, `qemu-riscv32`, `qemu-x86_64`, `qemu-system` | `zig_qemu_test` (picked from `target`) | `qemu_path` |
| `probe-rs`, `openocd`, `pyocd`, `picotool` | `zig_flash_plan` | `flash_tool` |

A backend without a `--backend-path` entry runs under its name, resolved through
the `PATH` zigars started with. The per-call arguments remain for compatibility,
but a value is accepted only when it equals the configured path; any other value
returns an `argument_error` that names the configured path and the
`--backend-path` flag to change it, and nothing runs. `flash_tool` selects one of
the four flash backends by name (or by its configured path). The ZVM install and
switch plans run nothing, so their `zvm_path` only changes the returned plan text.

`zig_matrix_check` runs only the toolchains configured at startup: `--zig-path`
plus every repeatable `--extra-zig-path`. Its `zig_paths` argument selects a
subset of those; other paths are refused.

Unknown `--backend-path` names and values that are not `<name>=<path>` stop the
server at startup.

## Verification

Run cheap local probes before relying on optional tools:

```json
{"probe_backends": true, "timeout_ms": 1000}
```

Send that to `zigars_doctor`. Probe results are cached for the current server
process and surfaced through `zigars_workspace_info` and `zigars_metrics`. If a
probe fails, call `zigars_backend_catalog` and compare the configured path and
probe argv with the command you run by hand.

Direct shell checks are also useful:

```sh
zig version
zls --version
zlint --help
zwanzig --help
printf 'main 1\n' > /tmp/zigars.folded
zflame recursive /tmp/zigars.folded >/tmp/zigars.svg
diff-folded --output=/tmp/zigars-diff.folded /tmp/zigars.folded /tmp/zigars.folded
samply --help
tracy-capture --help
lldb --version
heaptrack --help
valgrind --version
afl-fuzz -h
llvm-objdump --version
llvm-dwarfdump --version
llvm-symbolizer --version
qemu-aarch64 --version
probe-rs --help
```

If a direct shell check fails, fix the backend before debugging zigars. If the
shell check passes but zigars reports an error, compare the path in
`zigars_workspace_info` with the binary you invoked by hand.

For MCP-visible setup evidence, call `zigars_env_pack` with
`probe_backends=true` after configuring paths. Use `zigars_backend_verify` for a
bounded probe of one backend or `all`, and use
`zigars_backend_conformance` to inspect the conformance scenarios and evidence
paths expected by the script-backed release flow. `zigars_backend_evidence_pack`
reads an existing conformance report and can register a compact evidence pack,
but consumers still need to inspect scenario statuses before claiming backend
support.

## ZLS

[ZLS](https://github.com/zigtools/zls) powers diagnostics, hover, definition,
references, completion, signature help, document/workspace symbols, rename, code
actions, and in-memory document sync. Configure it with `--zls-path` and tune
request waits with `--zls-timeout-ms`.

Common setup paths:

- Homebrew: `brew install zls` installs a `zls` binary and tracks the Zig
  dependency for the formula.
- mise: install Zig and ZLS separately, for example `mise use -g zig@0.17.1`
  and `mise use -g zls@0.17.0` (or `zig@0.16.0` with `zls@0.16.1` for a Zig
  0.16 project) when both are available in the mise registry.
- Pinned release assets: `bash .github/scripts/setup-real-backends.sh
  --zls-only` downloads the checksum-verified ZLS `0.17.0` and `0.16.1`
  releases that zigars CI uses.
- Source or release archive: follow the ZLS repository's release/build
  instructions, then point zigars at the resulting `zls` executable.

Recommended checks:

```sh
zig version
zls --version
zig env
```

Long-running sessions retain bounded ZLS state in process memory. In-memory
document sync keeps at most 10 MiB per document, 64 MiB of aggregate retained
document text, and 256 open documents by default. Cached publish-diagnostics
notifications are capped at 16 MiB total. Oversized diagnostics are dropped for
their URI, and aggregate overflow evicts the oldest cached diagnostics until the
new notification fits. `zig_document_status` exposes per-file document state.
The ZLS status resource and `zigars_metrics` expose aggregate document-sync
state, including open and dirty document counts, retained byte counts, replay
summary, limits, eviction count, and oversized-drop count.

zigars tracks the documents it has opened in ZLS:

- A file read from disk is read again before each request. When its content
  changed, zigars sends the new text (`textDocument/didChange` with the next
  version), so results follow edits made by zigars tools, an editor, or git.
  A tracked file that was deleted is closed and the call reports it missing.
- Files are read through the workspace sandbox without blocking, and only
  regular files are read: a directory, FIFO, socket, or device named `*.zig`
  fails the call at once as an error about that file (`InvalidRequest`), not
  as an unavailable ZLS, and a tracked document that became one is closed.
- Text supplied through `zig_document_open`, `zig_document_change`, or a
  `content` argument is unsaved state: it stays in place, whatever the file on
  disk holds, until it is replaced or the document is closed.
- At the open-document limit zigars closes the least recently used document
  without unsaved text (`textDocument/didClose`) to make room. A request fails
  with `code: "document_state_limit"` only when every open document holds
  unsaved text, when a document is over the per-document size limit, or when
  the retained-text budget is full.
- `zig_document_close` closes one document, drops its unsaved text, and sends
  `textDocument/didClose` when ZLS is running; closing a document that is not
  open succeeds with `was_open: false`. It changes session state, so it is not
  advertised read-only.
- `zig_document_status` reports what is tracked for a file (`open`, `version`,
  `dirty`, `content_hash`, `retained_bytes`, plus `open_documents`,
  `max_open_documents`, and `zls_running`) without opening or syncing it.
- When ZLS is restarted, every tracked document is opened again in the new
  session, with its unsaved text or the file's current text. A document whose
  replay fails for its own reasons (its file is gone or is not a regular file)
  is no longer tracked, so the next call opens it afresh; when the replay
  stops because the new ZLS stopped, every document stays tracked for the next
  start.
- Pushed diagnostics count only for the document version zigars last sent: a
  late `textDocument/publishDiagnostics` that names an older `version` is not
  returned as the answer for newer text.

Starting and stopping ZLS is bounded. A ZLS that does not answer `initialize`
within `--zls-timeout-ms` is terminated and the call returns an error; every
ZLS tool, including a capability check, first tries to start or restart a
session that is not running (up to the restart limit) before it reports ZLS as
unavailable. When the server stops or restarts ZLS it sends `shutdown` and
`exit`, waits up to 1 second, and then terminates the ZLS process group. The
group is ended even when ZLS exits by itself within that second, so `zig`
processes ZLS started do not outlive it.

Writes to ZLS are bounded too. A request, including the write of its message,
must finish within `--zls-timeout-ms`; a notification (document sync) waits at
most that long for ZLS to read its input; the `shutdown`/`exit` handshake uses
its own short timeout. A ZLS that stops reading its stdin therefore cannot hold
a call, the runtime lock, or server shutdown. When a request times out, or a
message could only be written in part, the session is treated as dead: the
call fails with `RequestTimeout` (or the write error), and the next ZLS call
restarts ZLS and replays the tracked documents. Cancelling the tool call ends
a write that is waiting for ZLS. On Windows, writes to ZLS are blocking pipe
writes: cancellation is checked before each message, but a ZLS that stops
reading can still hold a write until it is stopped.
Requests ZLS sends to the client (for example `workspace/configuration`) are
answered with `MethodNotFound` and are never mistaken for responses.

When ZLS is unavailable, command-backed tools such as `zig_build`, `zig_test`,
`zig_check`, `zig_format`, docs search, and static-analysis summaries still work.
ZLS-backed tools return structured backend/session errors with the configured
path, current session status, restart attempts, last failure when available, and
a resolution. Three tools fall back instead of returning that error when ZLS
cannot answer. `zig_document_symbols` answers from the `std.zig.Ast` parser,
`zig_workspace_symbols` from a heuristic workspace scan, and `zig_diagnostics`
runs `zig ast-check` on the saved file. Their results carry `degraded: true` and
a `fallback` object; see
[troubleshooting.md](troubleshooting.md#zls-tools-are-unavailable) for the fields and cases.

`zls_unsupported_capability` is reserved for an initialized ZLS session whose
advertised capabilities omit the requested LSP method. Treat it as a ZLS
version/configuration mismatch rather than a missing executable.

## ZLint

ZLint-compatible executables power `zig_zlint`, `zig_zlint_rules`,
`zig_zlint_fix`, and the ZLint-confirmed evidence path used
by `zig_semantic_refs` and `zig_semantic_callers`. Configure the executable with
`--zlint-path`. The diagnostics tools run this command shape:

```text
zlint --format json [--config <path>] [--rules <rules>] <path> [extra args]
```

`zig_zlint` accepts backend JSON shaped as a `findings`, `diagnostics`, or
`results` array and normalizes each entry into rule, severity, message,
workspace path, line, column, comparison key, and fingerprint fields.
With `format: "sarif"`, `zig_zlint` converts the normalized findings to SARIF
2.1.0.
`zig_semantic_refs` and `zig_semantic_callers` use this command shape for
backend-confirmed symbol references when available:

```text
zlint --print-ast <file>
```

`zig_zlint_fix` previews the exact argv and only applies source changes when
`apply=true`:

```text
zlint --format json (--fix|--fix-dangerously) [--config <path>] [--rules <rules>] <path> [extra args]
```

`zig_zlint_rules` uses rule metadata from this command when the configured
binary exposes it:

```text
zlint --rules --format json
```

If the configured binary does not expose a rule-catalog flag, `zig_zlint_rules`
returns an empty rule list with capability metadata rather than failing the MCP
call. If diagnostics output uses an incompatible JSON dialect, zigars
returns a structured backend-output error with stdout/stderr previews instead
of treating the tool call as a generic MCP failure.

Exit status and output handling:

- A non-zero exit whose stdout still parses to at least one finding is a
  findings result (`ok: true`) with the status in `backend_exit_code`, because
  linters exit non-zero when they report errors. A non-zero exit with no
  findings, a signal, or a timeout is `error_kind: "command_failed"`.
- Failure results carry `term`, `timed_out`, and the first 16 KiB of each
  stream in `stdout`/`stderr`, with `stdout_bytes`, `stdout_preview_truncated`,
  and `stdout_truncated` (and the `stderr_*` twins). Output past the 1 MiB
  per-stream capture limit cannot be parsed and is reported as
  `error_kind: "output_limit"` with `output_limit_bytes`.
- `zig_zlint_fix` with `apply=true` always says what it knows about the
  source. When the run completes but its output is not findings JSON, the
  result has `findings_parse_failed: true`, `findings_after_fix: null`,
  `source_may_be_modified: true`, and no `summary`; it is never reported as
  zero remaining findings. When the run fails or times out after it was
  started, the `command_failed` result carries `apply: true`,
  `source_may_be_modified: true`, and the argv that ran.

Extra `args` for `zig_zlint`, `zig_zlint_fix`, `zig_zwanzig`, and
`zig_analysis_graphs` are appended after the path and are checked first; a
refused token returns an `argument_error` naming the field, the token, and a
`policy_reason`, and nothing runs:

- `source_mutating_flag`: `--fix`, `--fix-dangerously`, any other `--fix*`
  spelling, `--write`, `--apply`, `--in-place`, and `--autofix`. Fixes run only
  through `zig_zlint_fix` with `apply=true`, which picks the fix flag from
  `dangerous`.
- `response_file`: a token or inline value that starts with `@`.
- `wrapper_owned_flag`: flags zigars sets itself or exposes as a checked
  argument (`--format`/`-f`, `--config`, `--rules`, `--do`, `--skip`,
  `--stdin`/`-S`, `--output`/`-o`, and every `--dump-*` graph flag), in every
  spelling: `--flag=value`, a short flag with its value glued on (`-fjson`,
  `-o/tmp/out`), and a short flag inside a cluster of single-letter switches
  (`-vo`). A single-dash word whose leading letters include `f`, `S`, or `o`
  is therefore refused too.
- `outside_path`: an operand, an inline value, or a value glued onto a short
  flag (`-I/usr/include`) that is absolute, starts with `~`, contains `..`,
  or resolves outside the workspace through a symlink.
- `rule_list`: a `rules`, `rules_do`, or `rules_skip` value that is not a
  comma-separated list of rule names (letters, digits, `_`, `-`, `.`, `:`).

Use `zig_lint_compare` to
compare normalized ZLint findings with normalized zwanzig findings, and use
`zig_lint_gate`, `zig_lint_baseline`, `zig_lint_suppressions`, and
`zig_lint_trend` for policy and adoption workflows over normalized findings.

## zwanzig

[zwanzig](https://github.com/forketyfork/zwanzig) powers `zig_zwanzig`,
`zig_zwanzig_rules`, and `zig_analysis_graphs`. Inputs and graph
outputs are resolved under the workspace.

Source setup:

```sh
git clone https://github.com/forketyfork/zwanzig
cd zwanzig
zig build
./zig-out/bin/zwanzig --help
```

For zigars release validation, prefer the repo-pinned setup script above. It
uses the zwanzig `v0.11.0` release asset and verifies the archive checksum from
`tools/release/real_backend_pins.json`.

Project-local configuration:

```sh
zigars --workspace /path/to/project --zwanzig-path /path/to/zwanzig/zig-out/bin/zwanzig
```

Use `zig_zwanzig_rules` after configuring the path. It runs the backend help
output through zigars and is the fastest end-to-end check. For SARIF, call
`zig_zwanzig` with `format: "sarif"` and upload the returned SARIF in CI if your
platform supports SARIF ingestion. The `zig_lint_*` tools (`zig_lint_compare`,
`zig_lint_gate`, `zig_lint_baseline`, and the rest) are backend-agnostic: they
consume normalized findings from either `zig_zlint` or `zig_zwanzig`.

`zig_analysis_graphs` is mode-based. Use one of `cfg`, `exploded_graph`,
`annotated_cfg`, or `path_trace`; zigars maps that to zwanzig's corresponding
`--dump-*` flag, creates the requested workspace-local output directory, and
verifies that the backend wrote DOT files there. The directory must be under
`.zigars-cache/` or `zig-out/` (for example `.zigars-cache/graphs`) unless the
call passes `apply=true`. Raw graph flags are not part of
the public zigars schema.

The current graph mapping is:

- `cfg`: `--dump-cfg <output-dir> <source>`
- `exploded_graph`: `--dump-exploded-graph <output-dir> <source>`
- `annotated_cfg`: `--dump-annotated-cfg <output-dir> <source>`
- `path_trace`: `--dump-path-trace <output-dir> <source>`

## zflame And diff-folded

zflame powers `zig_flamegraph`. diff-folded powers the first stage of
`zig_flamegraph_diff`. zigars treats capture and rendering separately:

1. Build the target with symbols, usually `zig build -Doptimize=ReleaseFast`
   (Zig 0.17 also spells it `-Doptimize=fast`; Zig 0.16 accepts only
   `ReleaseFast`).
2. Call `zig_profile_plan` for structured capture guidance. It lists external
   plans for Linux `perf`, macOS `sample`, macOS `xctrace`, DTrace, VTune, and
   already-folded recursive inputs. The plan names the external command,
   expected capture path, matching zflame format, prerequisites, limitations,
   and the next zigars rendering call.
3. Capture with the selected external profiler. zigars does not execute or define
   profiler capture semantics; permissions, sampling mode, symbols, and capture
   fidelity belong to that profiler.
4. Optionally use `zig_profile_run` for an explicit command you provide. zigars
   splits the command into argv without a shell and runs it with the workspace as
   cwd; that command can execute project code and create normal build/profile
   artifacts.
5. Render the captured data with `zig_flamegraph`, for example to
   `.zigars-cache/profile/flame.svg`. An SVG outside `.zigars-cache/` or
   `zig-out/` needs `apply=true`; source files are never overwritten.
6. For before/after comparisons, pass two folded stack files to
   `zig_flamegraph_diff`; it writes an intermediate folded diff under
   `.zigars-cache/profile/` by default, or an explicit workspace-local
   `intermediate` path, and then renders the SVG through zflame.

The zflame command shape zigars expects is explicit and does not use format
guessing:

```sh
zflame <format> [--title=<title>] [--subtitle=<text>] [--colors=<palette>] [--width=<pixels>] [--min-width=<pixels>] [--hash] <input> > flame.svg
```

Supported zflame formats are `perf`, `dtrace`, `sample`, `vtune`, `xctrace`,
and `recursive`. zigars captures zflame stdout, verifies it looks like SVG, and
writes the final artifact through its workspace file helper instead of asking
zflame to write the SVG directly.

The diff-folded command shape zigars expects writes an intermediate folded diff
file explicitly:

```sh
diff-folded --output=delta.folded before.folded after.folded
```

For zigars release validation, prefer the repo-pinned setup script. It builds
both binaries from the pinned zflame source commit after applying the guarded
zBench archive patch documented in `tools/release/real_backend_pins.json`.

`zig_flamegraph` and `zig_flamegraph_diff` return auditable artifact metadata:
input/output paths, explicit input format, backend executable path, argv shape
and argv, output byte count, output SHA-256, cached probe status when available,
unknown version when no stable version probe is available, compatibility status,
and warnings. Diff results also include intermediate folded metadata and an
intermediate folded SHA-256 for the diff-folded stage. All
zigars-generated SVG, DOT, and folded-diff outputs must use workspace-local
paths. This keeps profiler artifacts inspectable and prevents accidental writes
outside the active workspace.

## Samply And Tracy

Samply and Tracy capture workflows are explicit and preview-first. zigars does
not install either profiler, does not mutate developer setup, and does not open
viewer applications.

`zig_samply_record` builds this command shape and runs it only with
`apply=true`:

```text
samply record -o <workspace-output> -- <command argv>
```

Configure `--backend-path samply=<path>` when the executable is not on `PATH`
as `samply`; `samply_path` must equal that configured path. Missing binaries,
failed probes, unsupported platforms, and profiler command failures are
structured results with the attempted argv and resolution. `zig_samply_summary`
parses supplied profile JSON without running Samply. `zig_samply_import` writes
a normalized profile artifact only when applied, and `zig_samply_artifact`
registers an existing workspace artifact with provenance only when applied.

`zig_tracy_probe` reports `not_probed` unless `probe_backend=true`; when probed,
it runs a bounded `tracy-capture --help`. `zig_tracy_capture` builds this
command shape and runs it only with `apply=true`:

```text
tracy-capture -o <workspace-output> -a <address> -p <port> -s <seconds>
```

Configure `--backend-path tracy-capture=<path>` when the executable is not on
`PATH` as `tracy-capture`; `tracy_capture_path` must equal that configured path.
`zig_tracy_plan` and `zig_tracy_hints` are source-scan/advisory tools; they do
not modify source or prove instrumentation coverage. `zig_tracy_artifacts`
registers existing trace files as workspace artifacts only when applied.

## Failure Triage

- `PermissionDenied`: run the backend directly, then verify executable bits and
  wrapper shebangs.
- `FileNotFound`: compare `zigars_workspace_info` backend paths with
  `command -v <tool>`. For per-call backends, configure the path with
  `--backend-path <name>=<path>`.
- `argument_error` on a `*_path` argument: the value differs from the
  server-configured executable. Omit the argument or restart zigars with
  `--backend-path <name>=<path>`.
- `RequestTimeout`: raise `--zls-timeout-ms` for ZLS operations or per-call
  `timeout_ms` for command-backed tools.
- Backend starts by hand but fails through zigars: check whether your interactive
  shell sets PATH or version-manager environment that the MCP client process does
  not inherit. Use absolute backend paths or wrapper scripts. zigars also passes
  only an allowlisted environment to spawned commands (see
  [security-model.md](security-model.md)); start zigars with `--inherit-env` if a
  backend needs other variables, such as a version manager's own settings or
  `HTTPS_PROXY`.
- Backend output is empty or malformed: run `zigars_doctor` with
  `probe_backends=true`, then run the backend command by hand with the same input
  file and compare stdout/stderr.
