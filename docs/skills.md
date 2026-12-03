# zigars Skills

`@zigars/skills` ships client-consumable agent skills that teach MCP clients how
to use zigars effectively. Installing the package has no side effects: it does
not configure a client or copy files into a user profile. It distributes
workflow guidance that clients reference as skill directories, plus Claude Code
plugin and Gemini CLI extension manifests that also declare the zigars MCP
server (see [Bundled MCP server](#bundled-mcp-server)).

```sh
npx -y @zigars/skills@0.2.0 list          # list shipped skills
npx -y @zigars/skills@0.2.0 path <skill>  # print one skill directory
npx -y @zigars/skills@0.2.0 root          # print the package root
```

Each skill carries portable metadata so the same directory works with Codex
(OpenAI), Claude Code (plugin), and Gemini CLI (extension). See
[docs/agent-clients.md](agent-clients.md) for per-client wiring.

## Bundled MCP server

When Claude Code loads the package root as a plugin, or Gemini CLI loads it as
an extension, the client also starts zigars for the open project through the
npm launcher of the same release:

| Client | Manifest | Workspace argument |
| --- | --- | --- |
| Claude Code | `.claude-plugin/plugin.json` `mcpServers.zigars` | `--workspace ${CLAUDE_PROJECT_DIR}` (the project root Claude Code substitutes in plugin MCP server `args`) |
| Gemini CLI | `gemini-extension.json` `mcpServers.zigars` | `--workspace ${workspacePath}` (the current workspace Gemini CLI substitutes in extension manifests) |

Both run `npx -y @zigars/mcp@<version> --profile core --workspace ...`, where
`<version>` is the skills package version, so the server and the skills that
name its tools come from one release. The first start downloads and verifies
the zigars binary, which needs Node.js 18 or newer and network access to npm
and GitHub Releases. zigars refuses to start on a filesystem root or the home
directory, so open a project directory. For another profile, a pinned
`--zig-path`, or a different workspace, turn the bundled server off (Claude
Code: `/mcp`; Gemini CLI: define your own `zigars` server in
`settings.json`, which takes precedence) and configure zigars directly as in
[docs/agent-clients.md](agent-clients.md). Codex reads only the skill folders,
so add the server to Codex by hand.

## Tool profiles

Skills name tools from every zigars tool group, but the server registers only
the `core` profile (75 tools) by default. When a skill names a tool the client
does not list, find it with `zigars_tool_search` and run it with
`zigars_tool_call` if it is read-only; otherwise restart zigars with the
`--profile` that `zigars_tool_search` reports (`standard` for static analysis,
lint, API, CI-report, and trust tools; `full` for toolchain, dependency,
release, profiling, performance, and runtime-diagnostics tools). Skills that
lean on those groups (`zigars-dependency-steward`, `zigars-zon-hash-sync`,
`zigars-toolchain-pin-and-doctor`, `zigars-ffi-abi-guardian`,
`zigars-performance-regression-investigator`, `zigars-runtime-crash-forensics`,
`zigars-memory-fuzz-forensics`, `zigars-release-claim-auditor`,
`zigars-cross-target-artifact-auditor`) work best with `--profile full`.
`zigars-safe-refactor`, `zigars-ci-forensics`, and `zigars-comptime-diagnose`
lean on static-analysis, trust, API, and CI-report tools and need at least
`--profile standard`.

## Shipped skills

The package ships 19 domain-specific skills. Each is advisory workflow guidance;
release decisions still need parser-backed, command-backed, ZLS, optional
backend, or CI evidence as described in [docs/evidence-tiers.md](evidence-tiers.md).

### Build and compile triage

| Skill | Use when |
| --- | --- |
| `zigars-compile-error-triage` | A `zig build`/`zig test`/zigars command fails with compile errors and diagnostics need routing to source. |
| `zigars-comptime-diagnose` | The compiler reports "unable to evaluate comptime expression", runtime-tainted operands, or backwards-branch limits. |
| `zigars-incremental-validation` | Choosing what to validate after edits and ordering risk-ranked checks (format → ast-check → focused tests → broad build/test). |

### Runtime and memory forensics

| Skill | Use when |
| --- | --- |
| `zigars-runtime-crash-forensics` | A program compiles but crashes, panics, emits sanitizer output, or needs an LLDB backtrace and a stable repro plan. |
| `zigars-memory-fuzz-forensics` | Investigating allocator leaks, GPA output, Valgrind/heaptrack findings, fuzz crashes, or corpus health. |

### Performance and artifacts

| Skill | Use when |
| --- | --- |
| `zigars-performance-regression-investigator` | Investigating benchmark slowdowns, coverage budget drops, profiler captures, or flamegraph comparisons. |
| `zigars-cross-target-artifact-auditor` | Inspecting binary size changes, symbols, DWARF/debug info, objdump summaries, or native-vs-cross-target differences. |

### Refactoring and interop

| Skill | Use when |
| --- | --- |
| `zigars-safe-refactor` | Planning, reviewing, or applying nontrivial Zig source changes, declaration moves, import updates, or public API edits. |
| `zigars-ffi-abi-guardian` | Authoring or reviewing C interop, extern/packed structs, ABI/memory layout, alignment, or translate-c output. |

### Dependencies and toolchain

| Skill | Use when |
| --- | --- |
| `zigars-dependency-steward` | Adding, removing, upgrading, or auditing dependencies for provenance, license, SBOM, OSV/ZAT, lock state, or cache health. |
| `zigars-zon-hash-sync` | `build.zig.zon` emits a hash mismatch or you are stuck in the "bogus hash, build, copy hash, rerun" loop. |
| `zigars-toolchain-pin-and-doctor` | Pinning Zig/ZLS versions, repairing `.zigars/profile.json`, or conforming optional backends. |
| `zigars-zig-version-migrator` | Bumping a project across toolchain versions for non-`std.Io` changes (the 0.16 → 0.17 `zig_io_migration_scan` table, build.zig, re-paths, langref drift). |
| `zigars-io-016-migration` | Migrating 0.15 → 0.16 `std.Io`/`std.net`/`std.time`/`std.fs`/`std.posix` call sites. |

### CI, docs, and release

| Skill | Use when |
| --- | --- |
| `zigars-ci-forensics` | Triaging CI failures, GitHub Actions logs, annotations, JUnit/SARIF, matrix or platform-only failures, or local repro plans. |
| `zigars-docs-example-steward` | Writing or reviewing docs, README commands, fenced Zig snippets, examples, or docs/release-claim drift. |
| `zigars-release-claim-auditor` | Preparing or reviewing release readiness, semver/support/backend claims, changelog entries, or publish/tag decisions. |
| `zigars-evidence-contract` | Auditing final claims ("done", "safe", "validated", "release-ready") against the strongest available zigars evidence. |

### Session continuity

| Skill | Use when |
| --- | --- |
| `zigars-handoff-resume` | Wrapping a session, switching clients/agents mid-task, or resuming a long-running refactor or release. |

## Keeping skills in sync

Skills reference zigars tool ids. When tool ids change, update the affected
skill directories so the guidance keeps pointing at live tools. The skill
drift check in `zig build artifact-hygiene` (part of `zig build release-check`)
fails the build when a skill references a backtick-quoted `zig_*`/`zigars_*`
tool id that is not registered in the compiled tool manifest.
