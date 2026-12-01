# zigars Quickstart

zigars is a **deterministic Zig development workbench for MCP clients** —
structured compiler diagnostics, ZLS code intelligence, parser-backed facts, and
preview-first refactors. It is **not** an AI code generator; the Zig compiler,
your tests, CI, and optional backends remain the source of truth.

## 1. Prerequisites

- Zig `0.17.1` (recommended) or a Zig `0.16.x` release on `PATH` (or pass
  `--zig-path`); zigars supports projects on Zig 0.16.x and 0.17.x
- Bun 1.3+ (preferred) or Node.js 18+ with `npx`
- An MCP client that can launch a stdio server

## 2. Run it

```sh
bunx --bun @zigars/mcp@0.2.0 --workspace /absolute/path/to/zig/project
# or
npx -y @zigars/mcp@0.2.0 --workspace /absolute/path/to/zig/project
```

Add it to an MCP client config:

```json
{
  "mcpServers": {
    "zigars": {
      "command": "bunx",
      "args": ["--bun", "@zigars/mcp@0.2.0", "--workspace", "/absolute/path/to/zig/project"]
    }
  }
}
```

## 3. First calls

From your MCP client, in order:

```text
zigars_workspace_info                       # confirm the served workspace
zigars_doctor {"probe_backends": false}     # basic health, no backend probes
zig_check {"file": "src/main.zig"}          # compiler-backed syntax check
zig_format {"file": "src/main.zig", "apply": false}   # preview-first edit gate
zigars_tool_search {"query": "imports"}     # find tools beyond the core profile
```

## 4. Pick a tool profile

zigars registers the `core` profile by default: 75 tools (about 68 KB of
`tools/list`) for build/test/check, formatting and edits, ZLS, docs, and agent
workflows. Add `--profile standard` (142 tools: plus static analysis, lint, API,
CI-report, and trust tools) or `--profile full` (all 262 tools) to the server
arguments to register more:

```sh
bunx --bun @zigars/mcp@0.2.0 --workspace /absolute/path/to/zig/project --profile standard
```

From any profile, `zigars_tool_search` finds every tool and `zigars_tool_call`
runs the read-only ones the profile does not register, for example
`zigars_tool_call {"name": "zig_import_cycles", "arguments": {"limit": 20}}`.
Tools that write or run code or backends are refused there with the
`--profile` that registers them.

## 5. Three things to try next

- **Diagnostics:** `zig_build` / `zig_test` for structured compiler output, or
  ZLS-backed `zig_diagnostics` when a ZLS on your Zig's release line is
  installed (`zls 0.17.0` for Zig 0.17.x, `zls 0.16.1` for Zig 0.16.x).
- **Preview a refactor:** any source-mutating tool previews by default; pass
  `apply=true` only when you want the write.
- **Stay in scope:** every path resolves under `--workspace`; nothing outside it
  is read or written.

## Where to go from here

- Full reference: [README.md](README.md)
- Documentation map: [docs/INDEX.md](docs/INDEX.md)
- Optional backends: [docs/backends.md](docs/backends.md)
- Agent skills: [docs/skills.md](docs/skills.md)
- Trust and evidence: [docs/evidence-tiers.md](docs/evidence-tiers.md)
