# zigars

![Humanoid androids smoking cigars](assets/heading.jpg)

[![CI](https://github.com/oly-wan-kenobi/zigars/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/oly-wan-kenobi/zigars/actions/workflows/ci.yml?query=branch%3Amain)
[![Release](https://github.com/oly-wan-kenobi/zigars/actions/workflows/release.yml/badge.svg)](https://github.com/oly-wan-kenobi/zigars/actions/workflows/release.yml)
[![Release Readiness](https://github.com/oly-wan-kenobi/zigars/actions/workflows/release-readiness.yml/badge.svg)](https://github.com/oly-wan-kenobi/zigars/actions/workflows/release-readiness.yml)
[![Backend Conformance](https://github.com/oly-wan-kenobi/zigars/actions/workflows/backend-conformance.yml/badge.svg)](https://github.com/oly-wan-kenobi/zigars/actions/workflows/backend-conformance.yml)
[![ZLS Conformance](https://github.com/oly-wan-kenobi/zigars/actions/workflows/zls-conformance.yml/badge.svg)](https://github.com/oly-wan-kenobi/zigars/actions/workflows/zls-conformance.yml)

[![GitHub Release](https://img.shields.io/github/v/release/oly-wan-kenobi/zigars?sort=semver)](https://github.com/oly-wan-kenobi/zigars/releases)
[![Release Date](https://img.shields.io/github/release-date/oly-wan-kenobi/zigars)](https://github.com/oly-wan-kenobi/zigars/releases)
[![License: MIT](https://img.shields.io/github/license/oly-wan-kenobi/zigars)](https://github.com/oly-wan-kenobi/zigars/blob/main/LICENSE)
[![Language](https://img.shields.io/github/languages/top/oly-wan-kenobi/zigars)](https://github.com/oly-wan-kenobi/zigars)
[![Zig 0.17.1](https://img.shields.io/badge/Zig-0.17.1-f7a41d?logo=zig&logoColor=white)](https://ziglang.org/)
[![Zig projects 0.16.x and 0.17.x](https://img.shields.io/badge/Zig_projects-0.16.x_%7C_0.17.x-f7a41d?logo=zig&logoColor=white)](docs/backends.md#zig-and-zls-release-lines)

[![MCP Server](https://img.shields.io/badge/MCP-server-5b5bd6)](https://modelcontextprotocol.io/)
[![Coverage: KCov](https://img.shields.io/badge/coverage-kcov-4c1)](https://github.com/SimonKagstrom/kcov)
[![Provenance](https://img.shields.io/badge/provenance-attested-2ea44f)](https://github.com/oly-wan-kenobi/zigars/actions/workflows/release.yml)
[![Checksums](https://img.shields.io/badge/checksums-SHA--256-2ea44f)](https://github.com/oly-wan-kenobi/zigars/releases)
[![Workspace](https://img.shields.io/badge/workspace-sandboxed-2ea44f)](https://github.com/oly-wan-kenobi/zigars)
[![Writes](https://img.shields.io/badge/source_writes-apply%3Dtrue-2ea44f)](https://github.com/oly-wan-kenobi/zigars)

`zigars` is a deterministic Zig MCP workbench, not an AI code generator. It
gives MCP-capable agents such as Codex, Claude, Gemini CLI, and Hermes
structured evidence for Zig projects: compiler commands, formatting, ZLS code
intelligence, parser-backed facts, local docs lookup, static-analysis
summaries, transactional edit/refactor previews, optional backend evidence, and
runtime/test/performance workflow helpers.

Shell already runs `zig build`. zigars adds structured diagnostics, command
metadata, parser-backed facts, ZLS-backed code intelligence, preview diffs,
confidence labels, and next verification steps so agents do not have to infer
everything from shell text. Shell, the Zig compiler, project tests, CI, and
external backends remain the source of truth for the behavior they execute. See
[docs/why-zigars.md](docs/why-zigars.md).

> **New here?** Read [QUICKSTART.md](QUICKSTART.md) for install and first calls,
> or browse the [documentation index](docs/INDEX.md) for a topic-by-topic map.

## Quickstart

The fastest MCP client path is the npm shim. Bun is the preferred launcher:

```sh
bunx --bun @zigars/mcp@0.2.0 --workspace /absolute/path/to/zig/project
```

Node/npm remains a supported launcher:

```sh
npx -y @zigars/mcp@0.2.0 --workspace /absolute/path/to/zig/project
```

Minimum prerequisites:

- Bun 1.3 or newer, or Node.js 18 or newer with npm/npx, Yarn dlx, or pnpm dlx
- Zig `0.17.1` (recommended) or a Zig `0.16.x` release on `PATH` or passed
  with `--zig-path`; zigars supports projects on Zig 0.16.x and 0.17.x
- A supported host release asset: Linux x64/arm64, macOS x64/arm64, or Windows
  x64/arm64
- An MCP client that can launch a stdio server

The npm package is named `@zigars/mcp`; the project, binary, and MCP server are
named `zigars`. The shim downloads the matching GitHub release archive, verifies
it against `zigars-checksums.txt`, caches the extracted binary, and runs zigars
as a local stdio MCP server. The shim does not verify npm attestations.

Common MCP JSON shape:

```json
{
  "mcpServers": {
    "zigars": {
      "command": "bunx",
      "args": [
        "--bun",
        "@zigars/mcp@0.2.0",
        "--workspace",
        "/absolute/path/to/zig/project"
      ]
    }
  }
}
```

Codex uses TOML:

```toml
[mcp_servers.zigars]
command = "bunx"
args = [
  "--bun",
  "@zigars/mcp@0.2.0",
  "--workspace",
  "/absolute/path/to/zig/project"
]
startup_timeout_sec = 20.0
```

## First Five Minutes

After startup, make these first calls from the MCP client. If your project does
not have `src/main.zig`, substitute an existing workspace-relative Zig file.

```text
zigars_workspace_info
zigars_doctor {"probe_backends":false}
zig_check {"file":"src/main.zig"}
zig_format {"file":"src/main.zig","apply":false}
zigars_tool_search {"query":"import cycles","limit":3}
zigars_tool_call {"name":"zig_import_cycles","arguments":{"limit":20}}
resources/read {"uri":"zigars://trust/manifest"}
```

This sequence verifies the served workspace, basic server health without
optional backend probes, a compiler-backed syntax check, the preview-first
source-write gate, reaching a read-only tool outside the default tool profile,
and the connection-time trust manifest linked from MCP `initialize`. The guided
walkthrough is [docs/getting-started.md](docs/getting-started.md).

## Tool Profiles

`--profile` picks which tools zigars registers. The list is fixed when the
server starts and stays the same for every client and request.

| Profile | Tools | `tools/list` size | Registers |
|---|---|---|---|
| `core` (default) | 75 | about 68 KB | discovery, build/test/check, formatting and transactional edits, ZLS code intelligence, docs, and agent workflows |
| `standard` | 142 | about 150 KB | `core` plus static analysis, ZLint/zwanzig lint, public API lifecycle, CI reports, and trust/safety audits |
| `full` | 262 | about 274 KB | every tool, adding toolchain and environment profiles, dependencies and security, releases, profiling and performance, runtime diagnostics, artifacts, observability, and rollout |

Every profile registers two meta-tools. `zigars_tool_search` searches all
tools, registered or not, and returns each one's name, description,
`inputSchema`, annotations, group, and the smallest profile that registers it.
`zigars_tool_call` runs a tool by name through the same argument validation,
timeouts, and error envelopes as a direct call, but only when its
`readOnlyHint` is true: it never runs a tool that writes, changes ZLS state, or
runs project code, user commands, or backends. For any other tool it returns a
structured `tool_requires_profile` error naming the `--profile` that registers
it, so your client's own permission prompt still applies to those tools.
Pass `--profile standard` or `--profile full` to register more tools directly.
The per-group profile is listed in
[docs/tool-index.generated.md](docs/tool-index.generated.md).

## Thin CLI Mode

MCP remains the primary agent surface, but the `zigars` binary also has an
explicit thin JSON CLI for CI, release bots, and shell-only checks:

```sh
zigars cli workspace-info --workspace /absolute/path/to/zig/project --json
zigars cli doctor --workspace /absolute/path/to/zig/project --probe-backends=false --json
```

Successful CLI command output is stable machine JSON on stdout using the same
structured object shapes as the corresponding MCP tool results. Diagnostics go
to stderr. The CLI is a reporting surface over existing use cases; generated
artifacts and CLI JSON are the non-MCP integration path, while a public Zig
library API remains deferred. See [docs/cli.md](docs/cli.md) for exit codes and
the follow-up command list.

## How To Trust A Result

Public feature claims use evidence labels instead of broad precision claims:
command-backed, LSP/ZLS-backed, parser-backed, source-scan-backed,
heuristic/advisory, external-backend-backed, curated fallback, and real
conformance artifact. The short reference is
[docs/evidence-tiers.md](docs/evidence-tiers.md); the full tool-surface
discussion is [docs/tools.md](docs/tools.md).

## Trust Boundary

No LLM calls run inside zigars server tools. Source writes are preview-first and
require `apply=true`. Command-backed tools execute argv vectors directly,
without a shell. The workspace is the primary safety boundary; zigars is not an
OS sandbox, and project commands or optional backends run with the local user's
privileges. MCP `initialize` links `zigars://trust/manifest`, a JSON resource
that summarizes these policies, configured backend identities, output limits,
HTTP posture, checksum posture, and current limitations. See
[docs/trust.md](docs/trust.md) and
[docs/determinism.md](docs/determinism.md).

## Install Alternatives

Yarn and pnpm work when the `zigars-mcp` binary is named explicitly:

```sh
yarn dlx -p @zigars/mcp@0.2.0 zigars-mcp --workspace /absolute/path/to/zig/project
pnpm dlx --package @zigars/mcp@0.2.0 zigars-mcp --workspace /absolute/path/to/zig/project
```

For npm-specific caching, troubleshooting, local publish testing, and Claude
Desktop/MCPB notes, see
[packages/@zigars/mcp/README.md](packages/@zigars/mcp/README.md).

## Optional zigars Skills

Zigars-aware agent skills are shipped separately as `@zigars/skills`. They do not
start the MCP server or change MCP configuration; they provide client-side
workflow guidance for using zigars effectively.

```sh
npx -y @zigars/skills@0.2.0 list
npx -y @zigars/skills@0.2.0 path zigars-compile-error-triage
```

The package ships 19 domain-specific skills covering compile-error triage,
comptime diagnosis, runtime/memory forensics, performance regressions,
dependency and toolchain stewardship, CI forensics, release-claim auditing, and
session handoff. See the full inventory in [docs/skills.md](docs/skills.md), and
[docs/dogfooding.md](docs/dogfooding.md) for developing zigars with zigars.

## Claude Desktop MCPB

Claude Desktop users can install a release `.mcpb` bundle and choose the Zig
workspace directory during installation. Download the bundle for your platform
from the matching GitHub release:

```text
zigars-darwin-universal.mcpb
zigars-linux-x64.mcpb
zigars-windows-x64.mcpb
```

The MCPB path bundles the zigars server binary directly and runs it with
`--transport stdio --workspace <dir> --zig-path <zig> --profile <profile>`.
The install dialog asks for:

| Setting | Default | Notes |
|---|---|---|
| Zig workspace | none (required) | Pick the Zig project directory itself. zigars refuses to start on your home directory, a directory that contains it, or a drive root. |
| Zig executable | `zig` | Zig `0.17.1` (projects on Zig `0.16.x` are also supported). Claude Desktop launched from the Dock, Finder, or Start menu usually does not see your shell `PATH`, so pick the zig binary (for example `/opt/homebrew/bin/zig` or `C:\zig\zig.exe`) unless zig is on the `PATH` Claude Desktop sees. |
| Tool profile | `core` | `core` registers the everyday build, test, format, ZLS, docs, and agent workflow tools; `standard` adds static analysis, lint, API, CI-report, and trust tools; `full` registers every tool. See [Tool Profiles](#tool-profiles). |

Optional backends such as ZLS can be configured through the npm shim or a
direct binary setup when needed.

## Status

`zigars` is ready for public use over stdio and local HTTP MCP transports. It
is built with Zig 0.17.1 and supports projects on Zig 0.16.x and 0.17.x. Major feature areas are documented against the clean A rubric in
[docs/maturity.md](docs/maturity.md), and the release-facing trust checklist is
kept in [docs/trust.md](docs/trust.md). A release should claim clean A only from
a clean-tree `Release Readiness` evidence package for the exact tagged commit.
The current package version is `0.2.0`; see [CHANGELOG.md](CHANGELOG.md).

Known limitations:

- The MCP protocol types and stdio transport come from a trimmed copy of
  `mcp.zig` 0.0.5 vendored under `src/adapters/mcp/protocol/` (MIT; see
  [NOTICE.md](NOTICE.md)). zigars has no Zig package dependencies, and
  `zig-pkg/` is a local cache/artifact directory that is ignored.
- ZLS, ZLint, zwanzig, zflame, and diff-folded are optional runtime backends. Tools
  that need a missing backend return an explicit error, and public real-backend
  claims come from generated conformance evidence.
- Docs lookup is scoped lookup over installed source, installed langref HTML, or
  curated fallback data. It is not a complete rendered documentation browser.
- Static-analysis and agent-workflow tools expose confidence, limitations, and
  verification fields. Heuristic/advisory outputs are routing aids; release
  decisions still need parser-backed, command-backed, ZLS, optional linter
  backend, or CI evidence.
- `zig_junit` reports command-level JUnit because Zig does not expose a stable
  per-test event stream for every invocation.
- Coverage, benchmark, profiling, and runtime diagnostic tools normalize
  supplied evidence and record artifact hashes; command-backed capture,
  debugger, memory, fuzz, emulator, or benchmark runs execute only with
  `apply=true`, and capture correctness belongs to the selected external
  backend.

## Requirements

- Zig `0.17.1` to build zigars from source; at runtime zigars drives projects
  on Zig `0.16.x` and `0.17.x` through `--zig-path`
- An MCP client that supports stdio servers
- Optional: `zls` on the project Zig's release line for language-server-backed
  tools: ZLS `0.17.0` with Zig 0.17.x, ZLS `0.16.1` with Zig 0.16.x (ZLS tracks
  Zig by major.minor; zigars hands an absolute `--zig-path` to ZLS)
- Optional: `zlint` for ZLint-backed diagnostics, AST reference evidence,
  apply-gated fixes, rules when exposed by the installed binary, and SARIF
  conversion
- Optional: `zwanzig` for linting/static-analysis backend tools
- Optional: `zflame` and `diff-folded` for flamegraphs and flamegraph diffs
- Optional: `samply` and `tracy-capture` for apply-gated profiler captures,
  configured at startup with `--backend-path samply=<path>` or
  `--backend-path tracy-capture=<path>`, or found by name on `PATH`
- Optional: `lldb`, `heaptrack`, `valgrind`, AFL++ `afl-fuzz`, LLVM binary
  tools, QEMU, and flash tools for apply-gated runtime diagnostic workflows,
  configured the same way with `--backend-path <name>=<path>` when they are not
  on `PATH`

Optional backend setup, verification commands, and failure triage are documented
in [docs/backends.md](docs/backends.md). Cataloged backend setup for Zig, ZLS,
ZLint, zwanzig, zflame, and diff-folded is available at runtime through
`zigars_backend_catalog` and in `zigars_capabilities` `view: "full"` under
`backend_setup`; profiler
and runtime diagnostic backends are configured at startup with `--backend-path`
(see [Run](#run)).
Release candidates that claim real optional-backend coverage should also run the
manual `Release Readiness` workflow with the exact backend versions, clean-tree
source metadata, and generated backend compatibility matrix. Maintainers can use
the repo-pinned setup in `tools/release/real_backend_pins.json` (ZLS 0.17.0 and
0.16.1, zwanzig, zflame, diff-folded) through
`.github/scripts/setup-real-backends.sh`. The `ZLS Conformance` workflow runs
on pushes to `main`, on pull requests, and on manual dispatch with those pinned
ZLS releases: a Zig 0.17.1 lane with ZLS 0.17.0 and a support-window lane where
the Zig 0.17.1-built zigars drives a Zig 0.16.0 project with ZLS 0.16.1.

## Install

Use the npm shim for most MCP clients. Bun is the preferred launcher:

```sh
bunx --bun @zigars/mcp@0.2.0 --workspace /absolute/path/to/zig/project
```

Node/npm remains supported:

```sh
npx -y @zigars/mcp@0.2.0 --workspace /absolute/path/to/zig/project
```

Yarn and pnpm work when the `zigars-mcp` binary is named explicitly:

```sh
yarn dlx -p @zigars/mcp@0.2.0 zigars-mcp --workspace /absolute/path/to/zig/project
pnpm dlx --package @zigars/mcp@0.2.0 zigars-mcp --workspace /absolute/path/to/zig/project
```

For repeatable client configuration, pin the package version as shown above. For
npm-specific caching, checksum behavior, publish checks, and package-manager
troubleshooting, see
[packages/@zigars/mcp/README.md](packages/@zigars/mcp/README.md).

If you want a locally installed command instead:

```sh
npm install -g @zigars/mcp@0.2.0
pnpm add -g @zigars/mcp@0.2.0
zigars-mcp --workspace /absolute/path/to/zig/project
```

Build from source (requires Zig 0.17.1; build.zig.zon declares
`minimum_zig_version = "0.17.0"`):

```sh
git clone https://github.com/oly-wan-kenobi/zigars.git
cd zigars
zig build -Doptimize=ReleaseSafe
install -m 0755 zig-out/bin/zigars ~/.local/bin/zigars
zigars --version
```

Published archives are available from
[GitHub Releases](https://github.com/oly-wan-kenobi/zigars/releases). Download
the archive for your platform, verify its SHA-256 against
`zigars-checksums.txt`, and put `zigars` on `PATH`. Archive names, MCPB bundle
names, platform mapping, and attestation limits are documented in
[docs/distribution.md](docs/distribution.md) and
[packages/@zigars/mcp/README.md](packages/@zigars/mcp/README.md).

## Build

```sh
zig build test
zig build -Doptimize=ReleaseSafe
```

The binary is written to:

```text
zig-out/bin/zigars
```

`zig build release-check` is the broad pre-release gate. It covers formatting,
generated docs/JSON drift, unit tests, ReleaseSafe compilation, HTTP and stdio
MCP smoke fixtures, kcov line coverage floors, fake-backend conformance
contracts, artifact hygiene, structured error-contract scans, public MCP
contract checks, trust/maturity docs, static/docs maturity guards, and
line-budget headroom.

`zig build test` includes unit coverage for executable startup helpers, CLI
parsing, workspace sandboxing, command parsing, JSON serialization, diagnostics
retention, source-write gating, symlink escape rejection, command output-limit
metadata, ZLS timeout/EOF behavior, a fake-ZLS LSP roundtrip, and the Zig helper
used by release checks.

Integration and coverage helpers are available as build steps:

```sh
zig build smoke
zig build stdio-fixtures
zig build backend-conformance-contract
zig build coverage
zig build test --fuzz=10K
zig build dist release-asset-smoke
```

`zig build coverage` requires `kcov` on `PATH` and writes
`coverage/summary.json` with the installed library, executable, and tooling test
binary results, per-suite floors, Cobertura-derived line coverage, per-file
uncovered lines, tracked files missing from Cobertura, and the configured
coverage floors. The default local release gate fails when kcov cannot measure
project source coverage or when total, `src/`, or `tools/` coverage drops below
the raise-only ratchet floors in `tools/coverage/coverage_config.zig`. Uncovered
lines and missing tracked files are reported as diagnostics; kcov cannot observe
comptime-only Zig files, so those counts do not gate.

`zig build dist` creates ReleaseSafe archives and `zigars-checksums.txt` under
`dist/assets`. `zig build release-asset-smoke` verifies checksums, archive
contents, and the native archive's `zigars --version` behavior.

MCPB release bundles are built after `zig build dist`:

```sh
npm --prefix packages/@zigars/mcpb ci
npm --prefix packages/@zigars/mcpb run pack
```

That TypeScript package supports npm/Node and Bun. The npm path compiles
`src/build.ts` before running; Bun can run the same source with
`bun run --cwd packages/@zigars/mcpb pack:bun`. The command stages the bundled
server, validates each `manifest.json` with the MCPB CLI, packs `.mcpb` files,
runs `mcpb info`, and writes
`dist/assets/zigars-mcpb-checksums.txt` for registry `fileSha256` values.

## Run

```sh
zig-out/bin/zigars --workspace /path/to/zig/project --transport stdio
```

Options:

```text
--workspace <path>
--zig-path <path>
--zls-path <path>
--zlint-path <path>
--zwanzig-path <path>
--zflame-path <path>
--diff-folded-path <path>
--transport stdio|http
--host 127.0.0.1
--port 8080
--http-token-file <path>       (HTTP: read the bearer token from a file)
--http-no-auth                 (HTTP: no bearer token; local testing only)
--cache-dir <path>
--timeout-ms <n>
--zls-timeout-ms <n>
--audit-log <workspace-path>   (JSONL audit of MCP messages; off by default)
--audit-log-mode metadata|redacted|full   (default metadata)
--profile core|standard|full   (default core; see Tool Profiles)
--inherit-env
--allow-broad-workspace
--backend-path <name>=<path>   (repeatable)
--extra-zig-path <path>        (repeatable)
```

Every flag that takes a value also accepts `--flag=value` (for example
`--workspace=/path/to/zig/project` or `--backend-path=zvm=/opt/zvm`); flags
without a value, such as `--inherit-env`, reject `=value`. See
[docs/cli.md](docs/cli.md#server-mode-flag-syntax).

The server refuses to start, with a stderr diagnostic and exit code 3, when the
workspace (`--workspace`, or the current directory when it is omitted) is a
filesystem root, your home directory, or a directory that contains your home
directory: every file under the workspace is inside the sandbox.
`--allow-broad-workspace` serves the home directory anyway, with a warning;
filesystem roots are always refused.

Use `--transport stdio` for local agent clients. `--transport http` is available
only as a loopback endpoint for clients or wrappers that need local HTTP.

Every HTTP request must send `Authorization: Bearer <token>`. By default zigars
generates a token per launch and writes it, owner-only (mode 0600), to
`<cache-dir>/http-<port>.token`, which is
`<workspace>/.zigars-cache/http-8080.token` unless you pass `--cache-dir` or
`--port`. stderr prints the file's path, never the token. A `shutdown`
request, Ctrl-C, or SIGTERM removes the file (on Windows also Ctrl-Break or
closing the console); a killed or crashed server leaves it, and the next
launch on that port replaces it. A `--http-token-file` is never removed.
Requests without the token get 401 with
`WWW-Authenticate: Bearer realm="zigars"`:

```sh
zigars --transport http --port 8080 --workspace /path/to/zig/project &
curl -H "Authorization: Bearer $(cat /path/to/zig/project/.zigars-cache/http-8080.token)" \
  -H 'Content-Type: application/json' http://127.0.0.1:8080/mcp \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"curl","version":"0"}}}'
```

For a client config that needs a stable token, put one (32-512 characters:
letters, digits, `-._~+/`, trailing `=`) in a private file and start zigars
with `--http-token-file <path>`. `--http-no-auth` turns the check off for local
testing only: any local process or user that can reach the port can then call
every tool. See [docs/security-model.md](docs/security-model.md).

`--timeout-ms` (default 30000) is the default command timeout for quick tools.
Long-running tools that compile, fetch, or run project code (`zig_build`,
`zig_test`, `zig_translate_c`, validation runs, and similar) default to 300000
ms, or to `--timeout-ms` when that is larger. A per-call `timeout_ms` argument
overrides both, up to 3600000 (1 hour). When a command times out or is
cancelled, zigars stops the whole process tree it started.

Commands zigars spawns (Zig, ZLS, optional backends, project builds) receive an
allowlisted environment: `PATH`, `HOME`, user/locale/terminal settings, temp
and cache directories, `ZIG_*`, trace context, and the Windows system/profile
variables. Other variables such as tokens, credentials, and proxy settings are
dropped. Pass `--inherit-env` to give zigars-managed commands the full server
environment; `zig_profile_run` always uses the allowlist. See
[docs/security-model.md](docs/security-model.md).

zigars runs only executables chosen at startup. `--backend-path <name>=<path>`
configures an optional per-call backend such as `zvm`, `lldb`, `samply`, or
`qemu-aarch64`; unconfigured backends run by name from `PATH`. Per-call
arguments such as `zvm_path` or `lldb_path` must equal the configured path, or
the call fails with an argument error. `--extra-zig-path` adds a Zig toolchain
that `zig_matrix_check` may run. Forwarded `args` cannot carry Zig flags that
redirect output, caches, the toolchain, build or test logic, or system roots
outside the workspace. See [docs/backends.md](docs/backends.md).

## Agent Client Configuration

Zigars works with any MCP client that can launch a local stdio server. Client
config shapes vary. For the npm path, prefer `bunx --bun` with
`@zigars/mcp@0.2.0`; `npx -y` remains the Node/npm fallback. For a direct binary
install, use an absolute `command`. Pin `--workspace` unless the client starts
servers from the active project directory. The npm shim adds `--transport stdio`
automatically unless you pass a transport yourself.

For Claude, Gemini CLI, Hermes, and generic client guidance, see
[docs/agent-clients.md](docs/agent-clients.md).

Use `zigars_client_config_generate` when you want zigars to preview a client
configuration artifact with preimage, hash, and provenance metadata. Use
`zigars_adoption_pack`, `zigars_smoke_plan`, and `zigars_conformance_report` to
package observed setup evidence, client smoke scenarios, and conservative
public support claims before recommending a client/backend profile. These four
tools are registered only by `--profile full`. Under the default `core` profile,
`zigars_adoption_pack` and `zigars_smoke_plan` still run through
`zigars_tool_call` because they are read-only; `zigars_client_config_generate`
and `zigars_conformance_report` are not, so they need a server started with
`--profile full`.

### Codex

Add a server entry to `~/.codex/config.toml` using Bun:

```toml
[mcp_servers.zigars]
command = "bunx"
args = [
  "--bun",
  "@zigars/mcp@0.2.0",
  "--workspace",
  "/absolute/path/to/your/zig/project",
  "--zig-path",
  "/opt/homebrew/bin/zig",
  "--zls-path",
  "/opt/homebrew/bin/zls"
]
startup_timeout_sec = 20.0
```

Or use a direct binary:

```toml
[mcp_servers.zigars]
command = "/absolute/path/to/zigars"
args = [
  "--transport", "stdio",
  "--workspace", "/absolute/path/to/your/zig/project",
  "--zig-path", "/opt/homebrew/bin/zig",
  "--zls-path", "/opt/homebrew/bin/zls"
]
startup_timeout_sec = 10.0
```

For a global Codex configuration, omit `--workspace` only if your MCP client
starts servers with the active project as the process working directory. If a
tool returns a workspace sandbox error, call `zigars_workspace_info` to confirm
which project the server is actually serving. If the client starts servers from
your home directory instead, zigars refuses to start rather than serve it; pin
`--workspace` in that case.

For a single global Codex entry that serves the current project, keep the
workspace argument out of the global config and make sure Codex launches the MCP
server from the active workspace:

```toml
[mcp_servers.zigars]
command = "/absolute/path/to/zigars"
args = ["--transport", "stdio"]
startup_timeout_sec = 10.0
```

For a pinned workspace, include `--workspace` explicitly. This is safer for one
project, but it should not be reused across unrelated workspaces.

Useful project instruction:

```md
When working on Zig code, prefer the zigars MCP tools for Zig version/env,
build, check, test, formatting, ZLS diagnostics, symbols, references, docs,
static analysis, and profiling before falling back to direct shell commands.
Source writes require apply=true. When a zigars tool you need is not listed,
find it with zigars_tool_search and run it with zigars_tool_call if it is
read-only.
```

## Tool Groups

Public feature claims use evidence labels instead of broad precision claims:
command-backed tools run explicit `zig` argv, LSP-backed tools require a live
ZLS response for that call, parser-backed tools use `std.zig.Ast`, source-scan
tools search local files with provenance metadata, heuristic/advisory tools are
orientation aids, external-backend-backed tools report the backend executable
and probe metadata, and curated fallback means bundled partial data. Real
optional-backend support is claimed only from a release evidence artifact.

Groups below without a profile note are registered by the default `core`
profile; a group marked `standard` or `full` needs that `--profile` (or a
larger one). A read-only tool outside the active profile still runs through
`zigars_tool_call`, as long as it does not start a backend, project code, or a
user command; `zigars_tool_search` reports this as `callable_via_tool_call`.
[docs/tool-index.generated.md](docs/tool-index.generated.md) lists every tool
with its group's profile.

- Discovery/meta: `zigars_capabilities`, `zigars_backend_catalog`,
  `zigars_doctor`,
  `zigars_workspace_info`, `zigars_metrics`, `zigars_http_status`,
  `zig_tool_plan`, `zig_toolchain_resolve`, `zigars_tool_search`,
  `zigars_tool_call`
- Agent workflows: `zigars_context_pack`, `zigars_next_action`,
  `zigars_agent_guide`, `zigars_validate_patch`,
  `zigars_failure_fusion`,
  `zigars_impact`, `zigars_project_profile`, `zigars_patch_guard`,
  `zigars_validation_plan`, `zigars_validation_run`,
  `zigars_patch_session_create`, `zigars_patch_session_validate`
- Core Zig: `zig_version`, `zig_env`, `zig_targets`, `zig_build`, `zig_test`,
  `zig_check`, `zig_compile_error_index`, `zig_explain_errors`,
  `zig_translate_c`
- Formatting and transactional edits: `zig_format`, `zig_format_check`,
  `zig_patch_preview`, `zigars_patch_session_preview`,
  `zigars_patch_session_apply`, `zigars_patch_session_revert`, `zig_move_decl`,
  `zig_extract_decl`, `zig_update_imports`, `zig_organize_imports`
- ZLS intelligence: `zig_diagnostics`, `zig_diagnostics_workspace`,
  `zig_hover`, `zig_definition`, `zig_references`, `zig_completion`,
  `zig_signature_help`, `zig_document_symbols`, `zig_workspace_symbols`. When
  ZLS cannot answer, `zig_diagnostics` runs `zig ast-check` and the two symbol
  tools use the parser or a workspace scan; those results are marked
  `degraded: true`.
- ZLS edits/session: `zig_rename`, `zig_code_actions`,
  `zig_code_action_preview`, `zig_document_open`, `zig_document_change`,
  `zig_document_close`, `zig_document_status`
- Docs: `zig_builtin_list`, `zig_builtin_doc`, `zig_std_search`,
  `zig_std_item`, and `zig_lang_ref_search` for language-reference sections;
  each returns JSON with `output_format: "json"`
- Static analysis (`standard`; `zig_zon_dep_sync` needs `full`): `zig_imports`
  (`mode`: `graph`, `file`, or `resolve`), `zig_decl_summary` (`engine`: `ast`
  or `heuristic`; `public_only=true` for the public API), `zig_allocations`,
  `zig_error_sets`, `zig_dead_decl_candidates`,
  `zig_build_graph`, `zig_build_targets`, `zig_build_options`,
  `zig_file_owner`, `zig_test_discover` (`engine`: `heuristic` workspace test
  map or `ast` for one file), `zig_test_select`,
  `zig_changed_files_plan`, `zig_dependency_inspect`, `zig_zon_dep_sync`,
  `zig_target_matrix_plan`, `zig_test_failure_triage`,
  `zig_package_cache_doctor`,
  `zig_semantic_index_build` (`engine`: `ast` or `heuristic`; `refresh=true`
  rebuilds), `zig_semantic_index_status`, `zig_semantic_query`, `zig_semantic_refs`,
  `zig_semantic_decl`, `zig_semantic_callers`, `zig_static_fusion`,
  `zig_code_index_export`, `zig_scip_export`
  (results carry capability tiers, confidence, limitations, and verification
  guidance; fast heuristic tools are `advisory_orientation`, AST variants are
  `parser_backed`; on Zig 0.17+ the build graph, targets, and options tools
  are `compiler_backed` because they run `zig build --print-configuration`,
  which executes `build.zig`, and they fall back to the heuristic scan
  otherwise or with `source: "heuristic"`; semantic index exports are
  preview-first workspace artifacts)
- CI/test artifacts (`standard`): `zig_ci_annotations`, `zig_junit`,
  `zig_matrix_check` (annotations expose parser confidence and raw output;
  JUnit is explicitly command-level; matrix entries expose direct status
  fields)
- ZLint (`standard`): `zig_zlint` (`format`: `json` or `sarif`),
  `zig_zlint_rules`, `zig_zlint_fix` (`zlint_backed`, optional), plus
  backend-agnostic normalized lint intelligence tools
  `zig_lint_compare`, `zig_lint_profile`, `zig_lint_gate`, `zig_lint_fix_plan`,
  `zig_lint_baseline`, `zig_lint_suppressions`, and `zig_lint_trend`
- zwanzig (`standard`): `zig_zwanzig` (`format`: `json` or `sarif`),
  `zig_zwanzig_rules`, `zig_analysis_graphs` (`zwanzig_backed`, optional)
- Profiling/zflame (`full`): `zig_profile_plan` returns structured
  external-capture plans for `perf`, macOS `sample`/`xctrace`, DTrace, VTune,
  and already-folded stacks; `zig_profile_run` runs an explicit user-provided
  argv command without a shell, with the workspace as cwd; `zig_flamegraph`
  and `zig_flamegraph_diff` render through zflame and diff-folded with artifact
  metadata. `zig_profile_run` can execute project code and create normal
  build/profile artifacts. zigars does not own profiler capture semantics.
- Coverage/performance workflows (`full`): `zig_coverage_run`,
  `zig_coverage` (`mode`: `map`, `diff`, or `budget`), `zig_coverage_merge`,
  and `zig_coverage_baseline` normalize LCOV or zigars JSON evidence and check
  line-rate budgets; `zig_bench_discover`, `zig_bench_run`,
  `zig_bench_baseline`, `zig_benchmark_history`, `zig_bench_compare`,
  `zig_perf_budget_check`, and `zig_profile_regression` discover benchmark
  commands, normalize timing evidence, compare baselines, and plan focused
  profiling; `zig_samply_record`, `zig_samply_summary`, `zig_samply_import`,
  `zig_samply_artifact`, `zig_profile_open`, `zig_tracy_plan`,
  `zig_tracy_probe`, `zig_tracy_capture`, `zig_tracy_artifacts`,
  `zig_tracy_hints`, and `zig_perf_evidence_pack` expose apply-gated profile
  capture, import, artifact registration, and evidence bundles. `zig_coverage_run`,
  `zig_bench_run`, `zig_samply_record`, and `zig_tracy_capture` can execute
  project code or external profiler commands, always without a shell and with
  preview-first artifact writes.
- Runtime diagnostics (`full`): `zig_debug_plan`, `zig_lldb_backtrace`,
  `zig_core_inspect`, `zig_panic_trace_analyze`, `zig_crash_repro_plan`,
  `zig_heaptrack_run`,
  `zig_heaptrack_summary`, `zig_valgrind_memcheck`, `zig_callgrind_report`,
  `zig_fuzz_plan`, `zig_afl_run`, `zig_libfuzzer_run`,
  `zig_fuzz_crash_minimize`, `zig_fuzz_corpus_summary`, `zig_binary_size`,
  `zig_binary_size_diff`, `zig_objdump_summary`, `zig_dwarfdump_check`,
  `zig_symbolize`, `zig_qemu_test`, `zig_cross_smoke`,
  `zig_target_runtime_plan`, `zig_embedded_detect`, `zig_microzig_plan`,
  `zig_board_profile`, and `zig_flash_plan` cover debugger planning, crash
  fusion, optional memory/fuzz backends, binary inspection, emulator smoke
  planning, and embedded/flash workflow guidance. Command-running variants are
  preview-first, run without a shell, and keep external debugger, fuzzer,
  emulator, and flash semantics with the selected backend.
- Artifact registry (`full`): `zigars_artifact_index`, `zigars_artifact_read`,
  and `zigars_artifact_prune` expose workspace-local generated artifacts,
  bounded hashes, provenance records, and apply-gated registry cleanup. Pruning
  removes stale registry entries only; it does not delete generated files.
- Observability (`full`, except `zigars_metrics`): `zigars_metrics`
  (`view: "full"`), `zigars_backend_health_history`,
  `zigars_zls_timeline`, and `zigars_tool_latency` report in-process counters,
  backend probe history, ZLS status transitions, artifact counts, command
  durations observed by shared helpers, and per-tool dispatch latency.
- Trust and safety (`standard`): `zigars_trust_report`,
  `zigars_command_provenance`, `zigars_risk_audit`, `zigars_clean_tree_gate`,
  `zig_generated_file_trace`, `zigars_edit_policy_check`, and
  `zigars_generated_route` summarize path policy, generated/vendor edit
  routing, backend identities, dependency hashes, manifest risk flags, and
  clean-tree evidence without broadening zigars' sandbox boundary.
- Result contracts and release drift (`full`): `zigars_result_shape` and
  `zigars_output_budget_plan` describe compact, standard, and deep output modes
  with explicit omissions; `zigars_docs_drift_check`,
  `zigars_release_claim_check`, and `zigars_tool_index_check` provide fast
  public-doc and generated-index drift checks before running the full release
  gate.
- Public adoption (`full`): `zigars_adoption_pack`,
  `zigars_client_config_generate`, `zigars_smoke_plan`, and
  `zigars_conformance_report` package client setup evidence, preview/apply-gated
  config artifacts, transport smoke scenarios, and conservative conformance
  claims without installing tools or claiming unobserved optional-backend
  support.

Standard MCP `tools/list` publishes each registered argument schema with
properties, required fields, defaults, enums, and path hints for the tools the
active [tool profile](#tool-profiles) registers. `zigars_capabilities`
complements that with a compact index of groups, intents, and discovery
keywords for every tool (`view: "index"`, the default) and, on request, risk
(`view: "arguments"`), planning (`view: "planning"`), and backend setup
metadata (`view: "full"`). `zigars_tool_search` returns the full `inputSchema`
of any tool, registered or not.

The server imports the vendored `mcp` module (a trimmed copy of `mcp.zig` 0.0.5
under `src/adapters/mcp/protocol/`) for protocol types, JSON-RPC helpers,
content/resource/prompt types, and transport primitives. zigars' first-party MCP
adapter owns request routing and releases owned `tools/call`, `resources/read`,
and `prompts/get` results after JSON-RPC responses are serialized, so no
upstream MCP server code is part of the build.

The generated index in [docs/tool-index.generated.md](docs/tool-index.generated.md)
is built from `src/manifest/tool_catalog.json` plus the typed registry metadata and
checked in CI.

For agent workflows, see [docs/agent-workflows.md](docs/agent-workflows.md).
The short version is: start with `zigars_context_pack`, ask
`zigars_agent_guide` for the client profile, route uncertain work through
`zigars_next_action`, and finish with `zigars_validate_patch`.

## Safety Model

- Every input and output path is resolved under the canonical `--workspace`.
- The server refuses a workspace that is a filesystem root, the home
  directory, or a directory containing it (`--allow-broad-workspace` lifts the
  home-directory refusal).
- Existing input paths, existing output paths, and the nearest existing output
  parent are realpathed. Symlinks are supported only when the real target stays
  inside the workspace; symlink escapes are rejected.
- Source writes require `apply=true`.
- Formatting, patch-session, refactor, and rename tools return previews/diffs by
  default.
- Patch sessions record file preimage hashes and refuse apply when current files
  no longer match the previewed preimages.
- Generated, cache, artifact, and vendored paths are classified separately so
  agents can route changes to source inputs or regeneration commands.
- Build, test, coverage, benchmark, profiling, and runtime diagnostic commands
  run with the workspace as cwd.
- `zigars_capabilities` with `view: "arguments"` includes finer-grained tool
  risk metadata for source writes,
  artifact writes, LSP state mutation, backend execution, project-code
  execution, and user-command execution.
- MCP `readOnlyHint` is a client UI hint; zigars risk fields are the source of
  truth for command execution and artifact-write behavior.
- stdout is reserved for MCP JSON-RPC. Logs, help, version, and startup errors
  go to stderr.
- Audit JSONL is opt-in with `--audit-log <workspace-path>`. Enabled audit
  logging defaults to metadata mode; `--audit-log-mode full` must be explicit
  because it records raw MCP payloads and emits a stderr privacy warning. Runtime
  timings, latency samples, and cancellation counters are summarized in
  [docs/perf.md](docs/perf.md).
- zwanzig graph output, zflame SVG output, diff folded intermediates, coverage
  baselines, benchmark baselines, profile captures, performance evidence packs,
  and runtime diagnostic evidence artifacts must use workspace-local output
  paths. `zig_flamegraph` requires an explicit zflame format; there is no
  `guess` default.

More detail:

- [Getting started](docs/getting-started.md): the first-five-minutes path and
  what each verification call proves.
- [Why zigars](docs/why-zigars.md): shell versus structured Zig evidence.
- [Evidence tiers](docs/evidence-tiers.md) and
  [determinism contract](docs/determinism.md): result labels, stable fields,
  runtime-specific fields, and non-contracts.
- [Agent clients](docs/agent-clients.md): Codex, Claude, Gemini CLI, Hermes, and
  generic MCP client setup.
- [Codex setup](docs/codex.md): focused Codex stdio configuration, first calls,
  and health checks.
- [Agent workflows](docs/agent-workflows.md): context, planning, validation, and
  failure-triage loops for MCP clients.
- [Tool discovery](docs/tools.md) and
  [generated tool index](docs/tool-index.generated.md): schema, risk, planning,
  and keyword metadata for every registered tool.
- [Architecture notes](docs/architecture.md): module boundaries, manifest rules,
  and handler contracts.
- [Optional backends](docs/backends.md): ZLS, ZLint, zwanzig, zflame,
  diff-folded, Samply, and Tracy setup.
- [Runtime observability](docs/perf.md): audit JSONL modes, cancellation
  counters, startup timings, and latency samples.
- [Testing and coverage](docs/testing.md): local gates, smoke fixtures, kcov
  coverage, and release assets.
- [Feature maturity](docs/maturity.md): public-readiness rubric,
  reassessment, evidence, and known product boundaries.
- [Public trust checklist](docs/trust.md): release guarantees, local gates,
  and external validation that cannot be inferred from the repository alone.
- [Security policy](SECURITY.md), [security model](docs/security-model.md), and
  [security readiness audit](docs/security-audit.md): private vulnerability
  reporting, workspace boundaries, and remaining security posture.
- [Troubleshooting](docs/troubleshooting.md): common workspace, backend, and
  argument issues.
- [Release checklist](docs/release.md): publication gates and archive
  verification.

## Troubleshooting

Start with [docs/troubleshooting.md](docs/troubleshooting.md) for workspace,
backend, HTTP, argument, and cache issues. For npm shim download, platform,
checksum, extraction, Bun/Node, and package cache issues, use
[packages/@zigars/mcp/README.md](packages/@zigars/mcp/README.md#troubleshooting).

The most useful first diagnostic calls are:

```text
zigars_workspace_info
zigars_doctor {"probe_backends":false}
```

Use `probe_backends=true` only when you want zigars to execute short backend
probes for Zig, ZLS, ZLint, zwanzig, zflame, and diff-folded.

## Development

Before sending a change, run the complete local gate when possible:

```sh
zig fmt build.zig build.zig.zon src tools
zig build release-check
```

For tighter loops while developing:

```sh
zig build docs-check json-check
zig build test
zig build -Doptimize=ReleaseSafe
zig build smoke stdio-fixtures coverage
```

To verify the release archive path too, run
`zig build dist release-asset-smoke`.

Example agent configs and sample tool calls live in [examples](examples).

## License

MIT. See [LICENSE](LICENSE).
