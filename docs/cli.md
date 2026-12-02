# Thin CLI Mode

`zigars cli` is a narrow reporting surface under the same `zigars` binary. The
default `zigars` mode is still the MCP server, and MCP remains the primary agent
surface.

The CLI is for CI, release bots, and shell-only workflows that need stable JSON
without speaking MCP. It does not expose a public Zig library API, does not
promote `tools/zigars_tools.zig`, and does not include source-mutating commands,
installers, or MCP client config writers.

## Commands

```sh
zigars cli workspace-info --workspace /absolute/path/to/zig/project --json
zigars cli doctor --workspace /absolute/path/to/zig/project --probe-backends=false --json
```

Flags that take a value accept it as the next argument or after `=`:
`--workspace /path` and `--workspace=/path` are the same, as are
`--probe-backends false` and `--probe-backends=false`. `--json` and
`--inherit-env` take no value.

`--workspace` uses the same workspace canonicalization and cache-root policy as
the MCP server. If it is omitted, the current directory is used. Unlike server
mode, the read-only CLI reports accept a home-directory workspace (the CLI has
no `--allow-broad-workspace` flag and does not need one). A filesystem-root
workspace still fails: stderr prints
`zigars cli: workspace error: PathOutsideWorkspace` and the exit code is 3.

Probe commands get the same allowlisted child environment as in server mode.
`--inherit-env` passes the full environment instead (see
[security-model.md](security-model.md)).

Successful command output is minified JSON on stdout. Diagnostics, help, and
errors go to stderr. The JSON object is the same shape as the corresponding MCP
tool `structuredContent` for `zigars_workspace_info` and `zigars_doctor`.

`doctor --probe-backends=false` reports configuration and known setup state
without running optional backend probes. `--probe-backends=true` runs the same
bounded backend probes used by `zigars_doctor`. Doctor findings can report
`ok=false` inside JSON while the process still exits successfully when the
command itself ran.

## Server Mode Flag Syntax

In server mode every flag that takes a value also accepts both spellings:
`--workspace /path/to/project` or `--workspace=/path/to/project`, `--profile full`
or `--profile=full`, `--backend-path zvm=/opt/zvm` or
`--backend-path=zvm=/opt/zvm`. Only the first `=` separates the flag name from
its value, so a value may itself contain `=`. `--name=` gives a flag an empty
value, which fails the same way as `--name ""` (for example
`EmptyFlagValue` for path flags). MCP Registry clients that render the
`server.json` named arguments as `--workspace=<path>` therefore work unchanged.

Flags that take no value (`--inherit-env`, `--allow-broad-workspace`,
`--http-no-auth`, `--help`, `--version`) reject `=value`: `--inherit-env=true`
exits with `UnexpectedFlagValue` and a hint to pass the flag alone.

## Server Mode Tool Profile

`--profile` applies to server mode only; the CLI commands above reject it as an
unknown argument (exit code 2). In server mode it fixes which MCP tools are
registered for the life of the process:

```sh
zigars --workspace /absolute/path/to/zig/project                     # core (default): 75 tools
zigars --workspace /absolute/path/to/zig/project --profile standard  # 142 tools
zigars --workspace /absolute/path/to/zig/project --profile full      # 262 tools
```

`core` registers discovery, build/test/check, formatting and edits, ZLS, docs,
and agent workflow tools; `standard` adds static analysis, lint, public API,
CI-report, and trust tools; `full` registers every tool. Every profile
registers `zigars_tool_search` (searches all tools) and `zigars_tool_call`
(runs read-only tools the profile does not register). An unknown value exits
with `--profile accepts core (the default), standard, or full`. See
[Tool Profiles](../README.md#tool-profiles).

## Exit Codes

| Code | Meaning |
|---:|---|
| 0 | Success. |
| 2 | Invalid CLI arguments. |
| 3 | Workspace or path resolution error. |
| 70 | Fatal internal error. |

## Follow-Up Commands

These are planned CLI candidates, not implemented in the initial CLI surface.
Each must reuse an existing use case and keep stdout as JSON.

| Command | Existing use case | Proposed JSON contract | Exit behavior |
|---|---|---|---|
| `ci-ingest` | `zig_ci_ingest` | CI parser result with format, failures, evidence basis, and limitations. | Exit 0 for parsed reports, even when failures are present; exit 2/3/70 for CLI, path, or internal errors. |
| `junit` | `zig_junit` | Command-level JUnit result with `junit_xml`, command metadata, and stdout/stderr evidence. | Exit 0 when the report was produced; test failures stay in JSON. |
| `coverage-budget` | `zig_coverage` (mode=budget) | Coverage budget result with line-rate fields, thresholds, and pass/fail booleans. | Exit 0 when evaluated; budget misses stay in JSON unless a later contract opts into gate-style exits. |
| `docs-drift` | `zigars_docs_drift_check` | Docs drift report with checked surfaces and drift findings. | Exit 0 when the report was produced; drift findings stay in JSON. |
| `release-evidence-pack` | `zig_release_evidence_pack` | Release evidence bundle summary from supplied report fragments. | Exit 0 when packaged; missing/invalid inputs use argument or workspace errors. |
| `artifact-index` | `zigars_artifact_index` | Artifact registry index with paths, kinds, provenance, and optional hashes. | Exit 0 for successful listing; missing registry paths use workspace/path errors. |
