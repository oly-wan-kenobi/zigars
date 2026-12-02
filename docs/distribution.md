# Distribution Strategy

This document records the public distribution strategy for zigars across current
and planned channels. It is not a release checklist and does not by itself prove
that any package, bundle, or registry entry has been published for a given
version. Use [release.md](release.md) as the authority for tagging, archive
verification, and release-note evidence.

## Goals

- Keep the primary runtime model local stdio. zigars needs local Zig workspaces,
  local toolchains, optional local backends, and workspace-bounded file access.
- Give most MCP clients the same simple command shape through an npm shim.
- Ship zigars-aware agent skills as a separate npm package so client guidance can
  be refined without changing the MCP server contract.
- Provide a polished Claude Desktop path with MCPB packages for mainstream
  desktop platforms.
- Keep GitHub release archives as the verified binary source and fallback
  install path.
- Treat Zig package indexes and community lists as discovery channels, not as
  the primary MCP onboarding path.

## Public Names

| Surface | Public name |
|---|---|
| Binary command | `zigars` |
| Display title | `zigars MCP` |
| MCP Registry server name | `io.github.oly-wan-kenobi/zigars` |
| npm package | `@zigars/mcp` |
| skills npm package | `@zigars/skills` |
| MCPB display title | `zigars MCP` |
| GitHub release archives | existing `zigars-<target>.tar.gz` names |

Use descriptive listing text such as `zigars: deterministic Zig MCP server` so
community package indexes do not confuse this project with unrelated Zig
projects that use similar names.

## Channel Strategy

| Channel | Role | Artifact | Main users | Main drawback |
|---|---|---|---|---|
| GitHub Releases | Verified binary source and fallback install path | Existing platform archives plus `zigars-checksums.txt` | Power users, CI, npm shim downloader | Manual path and MCP config work |
| npm shim | Broadest MCP client onboarding path | `@zigars/mcp` executable package | Cursor, VS Code, Cline, Codex, Claude Code, Gemini CLI, opencode, Kimi, Antigravity | Requires Bun or Node/npm and wrapper maintenance |
| npm skills package | Zigars-aware client guidance | `@zigars/skills` static skill package | Codex, Claude Code, and other clients with filesystem-style skills | Skills are client-specific artifacts, not portable MCP server features |
| MCP Registry | Official MCP discovery surface | [`server.json`](../server.json) pointing first at the npm package | MCP-aware clients and directories | Registry metadata must match a public package and verified namespace |
| MCPB | Polished Claude Desktop install path | `zigars-darwin-universal.mcpb`, `zigars-linux-x64.mcpb`, `zigars-windows-x64.mcpb` | Claude Desktop users | MCPB platform metadata is OS-only, so architecture policy must be clear in filenames and docs |
| Zig community indexes | Zig ecosystem discovery | GitHub topics and community submissions | Zig developers | Discovery only; not a standard MCP install mechanism |
| OCI image | Later optional channel | Multi-arch `ghcr.io/.../zigars` image | CI, devcontainers, enterprise runners | Local workspace mounts and stdio UX are less ergonomic |

The npm shim is the primary broad-client channel because it keeps client
configuration consistent:

```sh
bunx --bun @zigars/mcp@0.2.0 --workspace /absolute/path/to/zig/project
```

Node/npm remains a supported fallback:

```sh
npx -y @zigars/mcp@0.2.0 --workspace /absolute/path/to/zig/project
```

Yarn and pnpm are supported through explicit binary selection:

```sh
yarn dlx -p @zigars/mcp@0.2.0 zigars-mcp --workspace /absolute/path/to/zig/project
pnpm dlx --package @zigars/mcp@0.2.0 zigars-mcp --workspace /absolute/path/to/zig/project
```

The shim is authored in TypeScript, publishes compiled JavaScript for
Node-compatible npm clients, and forwards zigars arguments after selecting the
correct binary. The resulting process runs zigars as a local stdio MCP server.
GitHub release assets for the matching `v<version>` tag must be uploaded before
the npm package can start successfully, because the package downloads
`zigars-checksums.txt` and the selected platform archive from GitHub Releases.

## npm Shim Contract

The npm package stays small. Its responsibility is distribution, not MCP tool
behavior.

Minimum behavior:

- detect `process.platform` and `process.arch`;
- map the host to one of the published GitHub release archives;
- download `zigars-checksums.txt` and the selected archive from the matching tag;
- verify the archive SHA-256 before extraction;
- cache the extracted binary in a user cache directory keyed by version and
  platform target;
- bound each download: up to three attempts with backoff for network errors,
  timeouts, HTTP 429, and 5xx responses, a per-attempt time limit (30 s for
  the checksum file, 300 s for the archive, overridable with
  `ZIGARS_MCP_DOWNLOAD_TIMEOUT_MS`), and a 256 MiB archive size cap;
- extract with the system `tar`; on Windows always the absolute
  `%SystemRoot%\System32\tar.exe`, so a `tar.exe` in the client's working
  directory never runs;
- execute the cached binary without a shell;
- relay `SIGINT`, `SIGTERM`, and `SIGHUP` to zigars (`SIGTERM` on Windows) and
  exit with zigars' status, so an MCP client that stops the launcher also stops
  the server;
- pass `--transport stdio` unless the caller explicitly supplies a transport;
- forward workspace, Zig, ZLS, and optional backend path arguments unchanged;
- print npm-shim diagnostics to stderr only, preserving stdout for MCP JSON-RPC;
- fail with a clear platform or checksum error instead of falling back silently.

Linux hosts map to the musl archives by default (`zigars-x86_64-linux-musl` and
`zigars-aarch64-linux-musl`) because Node and Bun do not expose libc ABI
consistently. The release also publishes GNU Linux archives for direct
downloads and CI workflows that explicitly need glibc ABI.

The shim must not widen zigars' trust boundary. Workspace resolution, apply
gates, backend execution, and MCP result contracts remain owned by the zigars
binary.

## Skills Package Contract

The skills package is a dogfooding and client-guidance channel, not an MCP
server channel. It lives under `packages/@zigars/skills/`, publishes as
`@zigars/skills`, and ships static skill folders under `skills/`.

Minimum behavior:

- include zigars-specific skills that route agents to zigars MCP tools and
  validation workflows;
- keep each skill self-contained with `SKILL.md`, optional `agents/` metadata,
  and optional one-level `references/`;
- include static Claude Code plugin and Gemini CLI extension metadata when those
  clients can consume the same skill folders without install side effects;
- in that plugin and extension metadata, declare one `zigars` MCP server that
  runs `npx -y @zigars/mcp@<same version> --profile core --workspace <project>`,
  using only each client's documented project-directory variable
  (`${CLAUDE_PROJECT_DIR}` for Claude Code, `${workspacePath}` for Gemini
  CLI), so loading the package as a plugin or extension starts zigars for the
  open project; the package tests pin both manifests to the package version;
- provide an explicit helper command for listing skills and printing package
  paths, including the package root for plugin or extension clients;
- avoid postinstall hooks, automatic client config writes, or MCP setup outside
  the plugin and extension manifests that a user explicitly loads;
- avoid claiming skills are part of base MCP; clients consume them through their
  own skill/plugin mechanisms.

The package ships the domain-specific skills listed in [skills.md](skills.md),
such as compile-error triage, incremental validation, safe refactoring, and
release-claim auditing. There is no separate skill for developing zigars
itself; see [dogfooding.md](dogfooding.md) for the repo development strategy.

## MCPB Contract

MCPB is a secondary, desktop-focused path for Claude Desktop. It should not
block the npm shim or MCP Registry publication.

Target bundles:

- `zigars-darwin-universal.mcpb`
- `zigars-linux-x64.mcpb`
- `zigars-windows-x64.mcpb`

Chosen artifact strategy:

- Prefer true binary MCPB packages for mainstream desktop platforms. This keeps
  Claude Desktop onboarding one-click and avoids requiring Bun, Node.js, npm,
  or a dispatcher script inside the bundle.
- Ship one macOS MCPB with a universal binary built from the x86_64 and aarch64
  release archives. macOS users should not need to choose an architecture.
- Ship Linux x64 and Windows x64 MCPB packages first. The current MCPB manifest
  compatibility field supports OS platform selectors (`darwin`, `win32`,
  `linux`) and does not provide a CPU architecture selector, so separate
  Linux/Windows architecture bundles would rely on filename/user choice rather
  than client-side compatibility checks.
- Keep Linux arm64 and Windows arm64 covered by the npm shim and direct release
  archives until separate MCPB packages have install smoke evidence and clear
  user-facing selection guidance.
- Do not ship a Node dispatcher MCPB containing every binary. It would avoid the
  architecture-selector limitation, but it would make MCPB depend on a Node
  runtime and duplicate the npm shim's responsibility inside a desktop bundle.

Each MCPB manifest should:

- run zigars with `--transport stdio`;
- request a required workspace directory from the user, with no default. A
  `${HOME}` default would make the whole home directory, including SSH keys and
  dotfiles, the zigars sandbox if the user accepted it. The server also refuses
  to start on the home directory, a directory that contains it, or a
  filesystem root unless `--allow-broad-workspace` is passed (filesystem roots
  are refused even then), and the bundle never passes that flag;
- offer an optional `zig_path` file setting, passed as `--zig-path`, because a
  Claude Desktop launched from the Dock, Finder, or Start menu usually does not
  inherit the shell `PATH`;
- offer an optional `profile` setting (`core`, the default, `standard`, or
  `full`), passed as `--profile`;
- give every optional setting the args reference a non-empty default. An MCPB
  host passes an unset `${user_config.<key>}` through as that literal text, and
  zigars refuses empty flag values and unsubstituted `${user_config.` values at
  startup instead of guessing;
- list only tools registered under the default `core` profile;
- avoid embedding optional backend paths by default;
- document that Zig is required and ZLS/other backends are optional;
- include only claims covered by the release evidence for that version;
- be validated with the MCPB CLI and a real Claude Desktop install smoke before
  publication.

The bundle's `user_config` and the arguments it produces:

| Setting | Type | Required | Default | Passed as |
|---|---|---|---|---|
| `workspace` | directory | yes | none | `--workspace <dir>` |
| `zig_path` | file | no | `zig` (looked up on `PATH`) | `--zig-path <file>` |
| `profile` | string (`core`, `standard`, or `full`) | no | `core` | `--profile <name>` |

The build script enforces these rules before it writes a manifest: it fails if
the workspace has a default or is not required, if an argument references an
optional setting without a non-empty default, if the profile default is not a
profile zigars accepts, or if a listed tool is missing from
`docs/tool-index.generated.md` or is outside the `core` profile's groups.
`npm --prefix packages/@zigars/mcpb run manifest` prints the checked manifests
without release archives or the MCPB CLI.

MCPB build tooling lives in `packages/@zigars/mcpb/`. It consumes the
`zig build dist` release archives, stages `manifest.json`, `server/zigars` or
`server/zigars.exe`, README/LICENSE files, and `.mcpbignore`, then runs:

```sh
npm --prefix packages/@zigars/mcpb ci --ignore-scripts
npm --prefix packages/@zigars/mcpb run pack
```

The package is TypeScript and supports both npm/Node and Bun. The npm path
compiles `src/build.ts` to `dist/build.js`; the Bun path runs
`bun run --cwd packages/@zigars/mcpb pack:bun` directly against the TypeScript
source. The scripts run the npm-published MCPB CLI package
`@anthropic-ai/mcpb` (`mcpb` and `@modelcontextprotocol/mcpb` are not published
npm package names at the time of this plan), installed as an exact-version
devDependency from the committed lockfiles rather than fetched at run time. The pack step validates each
manifest, writes the `.mcpb` files under `dist/assets`, runs `mcpb info`, and
writes `zigars-mcpb-checksums.txt` with SHA-256 hashes for registry
`fileSha256` values.

## Client Matrix

| Client | Primary onboarding | Secondary path | Notes and drawbacks |
|---|---|---|---|
| Claude Desktop | MCPB package | npm shim or manual JSON config | Best target for MCPB. Manual config still matters for users who prefer pinned paths. |
| Claude Code | CLI command using npm shim | Project `.mcp.json` with direct binary | Scope and config behavior should be smoke-tested before recommending defaults. |
| Codex | generated TOML using npm shim | direct binary in `~/.codex/config.toml` | TOML differs from the common `mcpServers` JSON shape. Keep Codex-specific examples. |
| Cursor | generated `mcp.json` using npm shim | direct binary | No MCPB dependency. Workspace path and command refresh behavior need client smoke evidence. |
| VS Code Copilot | generated `.vscode/mcp.json` using npm shim | VS Code install link when available | Uses a VS Code-specific server config shape. Verify Agent mode and workspace behavior. |
| Cline | generated Cline config using npm shim | Cline marketplace submission | Marketplace listing is separate from MCP Registry publication. |
| Windsurf | generated `mcp_config.json` using npm shim | marketplace or deeplink when available | Tool limits and workspace policies can vary by installation. |
| Antigravity | generated MCP config using npm shim | direct binary config | Treat config paths and UI behavior as verification-required because the client is evolving. |
| Gemini CLI | generated `settings.json` using npm shim | direct binary config | Keep trust/workspace settings explicit. |
| opencode | generated `opencode.jsonc` using npm shim | direct binary config | MCP tool count affects context and UX; keep the default `core` profile (75 tools) and use `zigars_tool_search` / `zigars_tool_call` for the rest. |
| Kimi Code | CLI or VS Code MCP config using npm shim | direct binary config | Keep CLI and VS Code guidance separate until both are smoke-tested. |
| Generic MCP clients | standard `mcpServers` JSON using npm shim | direct binary config | Use absolute workspace paths unless the client reliably starts servers in the project root. |

Every public client profile should include the same validation sequence.
`zigars_smoke_plan` is a read-only `full`-profile tool, so under the default
`core` profile it runs through `zigars_tool_call`:

```text
tools/list
zigars_capabilities
zigars_workspace_info
zigars_doctor {"probe_backends":false}
zigars_tool_call {"name":"zigars_smoke_plan","arguments":{}}
```

Before a profile is called mature, capture a client-specific smoke transcript
showing startup, workspace identity, structured MCP results, one read-only Zig
command, one docs/static-analysis call, and one preview-first source-write tool
without `apply=true`.

## Binary CLI Reporting Surface

Release archives also expose a thin, explicit CLI mode under the same `zigars`
binary:

```sh
zigars cli workspace-info --workspace /absolute/path/to/zig/project --json
zigars cli doctor --workspace /absolute/path/to/zig/project --probe-backends=false --json
```

This is not the MCP server path and does not use `tools/zigars_tools.zig`.
Successful command output is minified JSON on stdout, diagnostics go to stderr,
and the output shape matches the corresponding MCP `structuredContent` object.
Use CLI JSON and generated artifacts as the non-MCP integration path for CI and
release automation. A public Zig library API remains deferred. See
[cli.md](cli.md) for exit codes and follow-up CLI candidates.

## MCP Registry

The repository root holds [`server.json`](../server.json), the MCP Registry
entry for zigars. It uses the `2025-12-11` server schema and points at the npm
shim; MCPB packages can be added after real Claude Desktop install smoke
evidence exists for the published bundles.

| Field | Value |
|---|---|
| `name` | `io.github.oly-wan-kenobi/zigars` (must equal `mcpName` in `packages/@zigars/mcp/package.json`) |
| `title` | `zigars MCP` |
| `version` | the release version, equal to `build.zig.zon` and the npm packages |
| `packages[0]` | `registryType: npm`, `identifier: @zigars/mcp`, the same `version`, `runtimeHint: npx`, `transport: stdio` |
| `--workspace` | required named package argument, `format: filepath`, no default |
| `--profile` | optional named package argument, `core` (default), `standard`, or `full` |

`--workspace` and `--profile` are `packageArguments`: clients pass them to
the `zigars-mcp` binary after the package. They are deliberately not
`runtimeArguments`, which clients hand to `npx` itself, where `--workspace`
would select an npm workspace. zigars parses each flag and its value as two
separate arguments (`--workspace /path`); check that a client renders named
arguments that way before recommending its registry install flow.

Keeping the entry in sync:

- the `@zigars/mcp` tests check that `server.json` names the package, its
  `mcpName`, and its version, and that every package argument is a zigars
  flag that takes a value;
- the release workflow refuses a tag whose version differs from
  `server.json` `version` or its npm package `version`;
- bump both `version` fields together with `build.zig.zon` and the
  `package.json` files.

The entry is published by hand with the registry's `mcp-publisher` CLI; no
workflow publishes it. After the tag workflow has published the GitHub release
and `@zigars/mcp` for the version in `server.json`:

1. Confirm the repository, the release assets, and the npm package are publicly
   reachable, and that the published `@zigars/mcp` `package.json` carries
   `"mcpName": "io.github.oly-wan-kenobi/zigars"` (the registry's npm
   ownership check):

   ```sh
   version="$(zig build version)"
   npm view "@zigars/mcp@${version}" mcpName version
   ```

2. Install `mcp-publisher` from the registry's GitHub releases or with
   `brew install mcp-publisher`, and validate the file:

   ```sh
   mcp-publisher validate server.json
   ```

3. Authenticate for the `io.github.oly-wan-kenobi` namespace. Interactive
   GitHub login grants `io.github.<user>/*` and `io.github.<org>/*`:

   ```sh
   mcp-publisher login github
   ```

4. Publish, then confirm the listing:

   ```sh
   mcp-publisher publish server.json
   curl "https://registry.modelcontextprotocol.io/v0.1/servers?search=io.github.oly-wan-kenobi/zigars"
   ```

To list MCPB bundles as well, add one `registryType: mcpb` package per bundle
whose `identifier` is the release download URL (for example
`https://github.com/oly-wan-kenobi/zigars/releases/download/v<version>/zigars-linux-x64.mcpb`)
and whose `fileSha256` is that file's hash from
`zigars-mcpb-checksums.txt` of the same release. MCP clients verify the hash
before installing, so it must come from the exact published file.

The registry is in preview; re-check its publishing guide before each publish.
A future workflow could publish with `mcp-publisher login github-oidc`
(`id-token: write`) after npm publishing succeeds.

## Implementation Checklist

Completed for the npm shim package:

- Create the TypeScript npm package skeleton for `@zigars/mcp`.
- Implement host target detection and archive-name mapping.
- Implement download, checksum verification, extraction, cache reuse, and
  no-shell exec.
- Add npm shim tests for target mapping, checksum failure, cache reuse, and
  argument forwarding.
- Add package-local npm README and LICENSE files for the published tarball.

Remaining before or after publication of a given version:

1. Confirm the `v0.2.0` GitHub release has all platform archives and
   `zigars-checksums.txt`.
2. Run `bun run test:bun`, `npm run test:node`, and `npm pack --dry-run` in
   `packages/@zigars/mcp`.
3. Publish `@zigars/mcp@0.2.0` with public access.
4. Publish `server.json` to the MCP Registry with the manual `mcp-publisher`
   steps in [MCP Registry](#mcp-registry).
5. Add client-config generation templates for Cursor, VS Code, Cline,
   Windsurf, Antigravity, opencode, and Kimi.
6. Add generated docs examples that use the npm shim as the default command.
7. Smoke-test npm shim onboarding in at least Codex, Claude Code, Cursor,
   VS Code, Gemini CLI, and one generic MCP JSON client.
8. Produce `zigars-darwin-universal.mcpb`, `zigars-linux-x64.mcpb`, and
   `zigars-windows-x64.mcpb` from verified release binaries with
   `npm --prefix packages/@zigars/mcpb ci --ignore-scripts && npm --prefix packages/@zigars/mcpb run pack`.
9. Inspect `dist/assets/zigars-mcpb-checksums.txt` and copy the final hash of
   each published `.mcpb` into MCP Registry `fileSha256` metadata.
10. Smoke-test MCPB installation in Claude Desktop on each package platform that
    will be published.
11. Publish MCP Registry metadata, then MCPB packages as secondary package
    entries once their smoke evidence exists.

## Release Evidence

Distribution artifacts should not create broader public claims than the release
already supports. For each published version, release notes should state:

- source commit and clean-tree status;
- `zig build release-check` result;
- `zig build dist release-asset-smoke` result;
- npm shim version and checksum verification behavior;
- MCP Registry package entries published for the version;
- MCPB packages published for the version and the platforms actually smoke-tested;
- optional backend conformance status, using `not run` where no clean evidence
  exists.

If npm, MCPB, or registry publication is skipped for a version, say so directly
instead of implying that all onboarding channels are available.
