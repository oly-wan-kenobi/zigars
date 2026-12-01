# @zigars/skills

[![Package](https://img.shields.io/badge/package-%40zigars%2Fskills-cc3534?logo=npm)](https://github.com/oly-wan-kenobi/zigars/tree/main/packages/@zigars/skills)
[![Version](https://img.shields.io/badge/version-0.2.0-blue)](https://github.com/oly-wan-kenobi/zigars/releases)
[![Node >=18](https://img.shields.io/badge/node-%3E%3D18-339933?logo=node.js&logoColor=white)](https://nodejs.org/)
[![Codex](https://img.shields.io/badge/Codex-skills-111827)](https://github.com/openai/codex)
[![Claude Code](https://img.shields.io/badge/Claude_Code-plugin-d97757)](https://docs.anthropic.com/)
[![Gemini CLI](https://img.shields.io/badge/Gemini_CLI-extension-4285f4)](https://github.com/google-gemini/gemini-cli)
[![License: MIT](https://img.shields.io/github/license/oly-wan-kenobi/zigars)](https://github.com/oly-wan-kenobi/zigars/blob/main/LICENSE)

`@zigars/skills` ships client-consumable skills for zigars-aware development
workflows. It is separate from `@zigars/mcp`: the MCP package starts the local
zigars server, while this package distributes agent instructions that tell
clients how to use zigars effectively.

Installing the package has no side effects. It does not configure an MCP
client, copy files into a user profile, or claim that skills are part of the
base MCP protocol. Its Claude Code plugin and Gemini CLI extension manifests do
declare the zigars MCP server, so a client that loads the package root as a
plugin or extension starts zigars for the open project (see
[Bundled MCP server](#bundled-mcp-server)).

## Usage

List shipped skills:

```sh
npx -y @zigars/skills@0.2.0 list
```

Print the package skill directory:

```sh
npx -y @zigars/skills@0.2.0 path
```

Print the package root for clients that load plugin or extension directories:

```sh
npx -y @zigars/skills@0.2.0 root
```

Print one skill directory:

```sh
npx -y @zigars/skills@0.2.0 path zigars-evidence-contract
```

Clients that support filesystem skills can copy or reference the printed skill
directory according to that client's documentation.

## Client Support

The same `skills/<skill-name>/SKILL.md` directories are packaged for multiple
agent clients:

- Codex/OpenAI-compatible clients can consume the skill folders directly and read
  the optional `agents/openai.yaml` metadata.
- Claude Code can load the package root as a plugin. The package includes
  `.claude-plugin/plugin.json`, and Claude discovers the `skills/` directory from
  the plugin root.
- Gemini CLI can load the package root as an extension. The package includes
  `gemini-extension.json`, and Gemini discovers the `skills/` directory from the
  extension root.

## Bundled MCP Server

Both manifests start the zigars server through the `@zigars/mcp` launcher of
the same release, with the `core` tool profile, scoped to the project the
client has open:

| Client | Manifest | Server command |
|---|---|---|
| Claude Code | `.claude-plugin/plugin.json` (`mcpServers`) | `npx -y @zigars/mcp@0.2.0 --profile core --workspace ${CLAUDE_PROJECT_DIR}` |
| Gemini CLI | `gemini-extension.json` (`mcpServers`) | `npx -y @zigars/mcp@0.2.0 --profile core --workspace ${workspacePath}` |

`${CLAUDE_PROJECT_DIR}` is the project root that Claude Code substitutes in a
plugin MCP server's `args`, and `${workspacePath}` is the current workspace
that Gemini CLI substitutes in `gemini-extension.json`. Each client starts the
server when the plugin or extension is enabled. The first start downloads and
verifies the zigars binary for your platform (see `@zigars/mcp`), so it needs
Node.js 18 or newer and network access to npm and GitHub Releases.

zigars refuses to start when the workspace is a filesystem root, your home
directory, or a directory that contains it, so open a project directory rather
than your home directory. To use `--profile standard` or `full`, a pinned
`--zig-path`, or another workspace, do not edit the installed manifest. In
Claude Code, turn the plugin's `zigars` server off in `/mcp` and add your own
zigars server configuration. In Gemini CLI, define a server named `zigars` in
`settings.json`; it takes precedence over the extension's.

Codex and other clients that consume the skill folders directly do not read
these manifests; add the server to them by hand:

```sh
npx -y @zigars/mcp@0.2.0 --profile core --workspace /absolute/path/to/zig/project
```

## Local Testing

For local testing after installing or checking out this package:

```sh
claude --plugin-dir "$(npx -y @zigars/skills@0.2.0 root)"
gemini extensions link "$(npx -y @zigars/skills@0.2.0 root)"
```

Those commands are examples for clients that support local plugin or extension
directories. They are not run by this package automatically.

## Tool Profiles

Skills name tools from every zigars tool group, but the zigars server registers
only its `core` tool profile unless it is started with `--profile standard` or
`--profile full`. When a skill names a tool your client does not list, find it
with `zigars_tool_search`, run it with `zigars_tool_call` when it is read-only,
or restart zigars with the `--profile` the search reports. Dependency,
performance, crash, memory/fuzz, release, and cross-target skills work best
with `--profile full`.

## Shipped Skills

- `zigars-compile-error-triage`: route a failing Zig build to its primary error
  via structured diagnostics and confirm the fix with `zigars_validate_patch`.
- `zigars-comptime-diagnose`: localize the runtime-tainted operand behind a Zig
  comptime error and propose a compiler-verifiable fix.
- `zigars-zon-hash-sync`: repair a `build.zig.zon` hash mismatch in one
  preview-first edit, then rerun the failing build.
- `zigars-io-016-migration`: audit and migrate `std.io`, `std.posix`, `std.fs`,
  `std.net.Address`, and `std.time` call sites to Zig 0.16's `std.Io` interface.
- `zigars-incremental-validation`: pick the cheapest sufficient validation
  depth for a change and report what is left unproven.
- `zigars-toolchain-pin-and-doctor`: pin Zig, ZLS, and optional backends for
  reproducible builds on this machine.
- `zigars-handoff-resume`: capture or replay session context so work can resume
  across agents, clients, or sessions without redoing discovery.
- `zigars-evidence-contract`: audit zigars evidence before making final claims
  about safety, validation, release readiness, or backend support.
- `zigars-safe-refactor`: plan and validate risky Zig source changes with impact,
  edit-policy, patch-session, and test-selection discipline.
- `zigars-dependency-steward`: add, update, and audit Zig dependencies for
  provenance, license, SBOM, scanner evidence, and lock state (hash repair
  belongs to `zigars-zon-hash-sync`).
- `zigars-zig-version-migrator`: handle the non-IO parts of a Zig version bump
  (the 0.16 to 0.17 migration scan, `build.zig` API, package metadata, non-IO
  stdlib re-paths, version-scoped docs) and route specialized concerns to their
  dedicated skills.
- `zigars-ci-forensics`: interpret CI logs, annotations, JUnit, SARIF, and matrix
  failures without replacing raw artifact authority.
- `zigars-release-claim-auditor`: keep release notes, semver decisions, backend
  support, and package artifact claims tied to citable evidence.
- `zigars-runtime-crash-forensics`: preserve and analyze Zig panic, sanitizer,
  core dump, LLDB, target-only, and crash-reproduction evidence.
- `zigars-performance-regression-investigator`: compare benchmark, coverage,
  profiler, flamegraph, Samply, Tracy, and performance-budget evidence.
- `zigars-ffi-abi-guardian`: review C interop, ABI layout, memory layout,
  alignment, unsafe operations, and cross-target binary assumptions.
- `zigars-memory-fuzz-forensics`: investigate allocator leaks, Valgrind or
  heaptrack output, fuzz crashes, corpus health, and minimization evidence.
- `zigars-cross-target-artifact-auditor`: inspect binary size, symbols, DWARF,
  QEMU, target runtime, and native-vs-cross-target artifact evidence.
- `zigars-docs-example-steward`: keep README commands, snippets, autodoc, local
  std/langref claims, examples, and docs drift evidence-based.

## Maintainer Notes

Keep skills under `skills/<skill-name>/`. Each skill should contain a concise
`SKILL.md`, optional `agents/openai.yaml`, and optional one-level references.
Keep `.claude-plugin/plugin.json` and `gemini-extension.json` in sync with
`package.json` when package metadata changes, including the `@zigars/mcp@<version>`
pin in their `mcpServers` arguments; `npm test` checks both. Do not duplicate zigars' MCP tools
in skills; route agents to the connected MCP server and keep deterministic
behavior inside the server.

Validate before publishing:

```sh
npm ci --ignore-scripts
npm test
npm run pack:dry
claude plugin validate .
```

Also run the skill validator from the client skill tooling you use when it is
available.
