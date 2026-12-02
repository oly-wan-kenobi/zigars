# @zigars/contract-tests

Private, never published. CI uses this package to check a built `zigars`
binary against the official MCP TypeScript SDKs and the official MCP
conformance suite. Every dependency is pinned to an exact version in
`package-lock.json`:

| Package | Version | Used for |
|---|---|---|
| `@modelcontextprotocol/sdk` | 1.32.2 | SDK v1 client (checks a to f) |
| `@modelcontextprotocol/client` | 2.4.0 | SDK v2 dual-era client (check g) |
| `@modelcontextprotocol/conformance` | 0.1.16 | official server scenarios |

The package is JavaScript because the root project is pure Zig and bans Python
helpers; `packages/` is where the repository keeps its JS and TS code.

## Setup

Node.js 20 or newer, plus a `zig` on `PATH` that matches the build (zigars
starts `zig` for its build tools):

```sh
zig build                         # Debug build, so leaks are reported
cd packages/@zigars/contract-tests
npm ci --ignore-scripts
npm test                          # unit tests for the runners' helpers
```

## SDK contract test

```sh
node src/contract.mjs ../../../zig-out/bin/zigars [fixture-dir] [--only a,b] [--json report.json]
```

Each check copies `fixtures/project` (or `fixture-dir`) into a fresh temporary
workspace, so a run never writes build output or caches into the repository.
The temporary directories are removed at the end unless `--keep` is passed.

| Check | What it proves |
|---|---|
| a | `initialize` and `tools/list` work for the default profile and `--profile full`; reports tool counts and `tools/list` byte sizes; the full profile contains every default tool; the number of tools whose `title` equals their `name` and of `"Tool argument."` input descriptions matches `baseline.json` |
| b | every tool that declares an `outputSchema` (full profile) answers a call with minimal valid arguments, and the SDK accepts its `structuredContent` against that schema (also with `output_format: "json"` where offered) |
| c | `ping` and `tools/list` are answered within 5 s while `zig_build` runs a slow build, and the call reports `notifications/progress` |
| d | cancelling a running `zig_build` (`notifications/cancelled`) leaves no process behind in the workspace (Linux only, it reads `/proc`) |
| e | after reading every static resource twice and every template once, the server exits on its own when stdin closes and prints no `leaked` line (needs a Debug build: only the DebugAllocator reports leaks) |
| f | every resource template, expanded with the SDK `UriTemplate`, matches back to its values and reads successfully (the runner seeds one entry in the workspace's artifact registry for `zigars://artifacts/{sha}`) |
| g | the SDK v2 client connects in default mode (the `2025-11-25` handshake: lists tools, pings, calls a tool) and, with `versionNegotiation: { mode: "auto" }`, in dual-era (`2026-07-28`, `2025-11-25`) and modern-only (`2026-07-28`) mode, where it must negotiate `2026-07-28`, list tools, and call a tool (2026-07-28 has no `ping`); modern-only mode is skipped with a note when `server/discover` does not offer `2026-07-28` |

Arguments for check b come from each tool's `inputSchema`: only required
properties are sent, with a fixture-relative value from `PREFERRED_ARGUMENTS` in
`src/lib/schema.mjs` when it fits the property's type, and otherwise a generic
valid value. No call ever sets `apply`.

### baseline.json

`baseline.json` records how many tools still have a `title` equal to their
`name` and how many input-schema descriptions are still the placeholder
`"Tool argument."`, per profile. Check a fails when a count goes above its
allowance (the problem came back) and also when it drops below (the allowance
is stale). Every count is 0 now, so a single tool with a placeholder title or
argument description fails the check.

## Official conformance scenarios

```sh
node src/conformance.mjs ../../../zig-out/bin/zigars [fixture-dir] [--port N] [--json report.json]
```

The runner starts one `zigars --transport http` server, reads the capabilities
from its `initialize` result, and runs the generic server scenarios back to
back against that one instance: `server-initialize`, `ping`,
`logging-set-level`, `completion-complete`, `tools-list`, `resources-list`,
`resources-subscribe`, `resources-unsubscribe`, `prompts-list`, and
`dns-rebinding-protection`.

zigars requires `Authorization: Bearer <token>` on every HTTP request by
default, and the conformance CLI has no option to send a header, so the
scenario server runs with `--http-no-auth`. The bearer gate is checked first,
as the `zigars-bearer-auth` result: a second server started with
`--http-token-file` must answer 401 with `WWW-Authenticate: Bearer
realm="zigars"` without the token, add `error="invalid_token"` for a wrong
token, and answer 200 with the right one. With `--port N` the scenario server
listens on N and the bearer-gate server on N+1.

No scenario is skipped: the HTTP transport answers requests with SSE streams
and serves a session GET stream, so it advertises `logging` and
`resources.subscribe` and `logging-set-level`, `resources-subscribe`, and
`resources-unsubscribe` run too. (`resources-subscribe` subscribes to the
reference server's `test://watched-resource`; zigars acknowledges a
subscription to a resource it does not watch with `_meta` saying no update
will follow.)

Expected skips would live in `EXPECTED_SKIPS` in `src/lib/conformance-plan.mjs`,
which is empty. The run fails if a scenario's capability disappears without an
entry there, and also if a listed capability starts being advertised, so the
list cannot go stale.
