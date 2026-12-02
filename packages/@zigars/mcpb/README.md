# zigars MCPB Release Package

This package stages and packs release-grade MCPB artifacts for Claude Desktop.
It consumes the ReleaseSafe archives produced by `zig build dist` and writes
`.mcpb` bundles under `dist/assets`.

The current MCPB CLI package on npm is `@anthropic-ai/mcpb`; `mcpb` and
`@modelcontextprotocol/mcpb` are not published package names at the time this
tooling was added. `@anthropic-ai/mcpb` is an exact-version devDependency
(`2.1.2`) locked by `package-lock.json` and `bun.lock`. The build script runs
that locally installed CLI with the runtime that runs the script, refuses to
run when the installed version differs from the pin, and never downloads a CLI
at run time, so maintainers do not need a global MCPB CLI install.

## Artifact Strategy

The release ships true binary MCPB bundles, not a Node dispatcher. MCPB platform
compatibility currently supports OS selectors (`darwin`, `win32`, `linux`) and
does not expose CPU architecture selectors, so the bundle filenames carry the
architecture policy:

| Artifact | Bundled server | Manifest platform |
|---|---|---|
| `zigars-darwin-universal.mcpb` | macOS universal `zigars` built from x86_64 and aarch64 release archives | `darwin` |
| `zigars-linux-x64.mcpb` | `zigars-x86_64-linux-musl` | `linux` |
| `zigars-windows-x64.mcpb` | `zigars-x86_64-windows-gnu` | `win32` |

Linux arm64 and Windows arm64 users should use `@zigars/mcp` or the direct
release archive until MCPB consumers have an architecture-selectable package
flow or those bundles are separately smoke-tested.

## Bundle Settings

Each manifest runs
`zigars --transport stdio --workspace ${user_config.workspace} --zig-path ${user_config.zig_path} --profile ${user_config.profile}`
and asks the user for:

| Key | Type | Required | Default | Purpose |
|---|---|---|---|---|
| `workspace` | directory | yes | none | The Zig project to serve. There is deliberately no default: a `${HOME}` default would make the whole home directory, including SSH keys and dotfiles, the zigars sandbox. The server also refuses to start on the home directory, a directory that contains it, or a drive root. |
| `zig_path` | file | no | `zig` | Zig `0.17.1` executable (projects on Zig `0.16.x` are also supported). Claude Desktop launched from the Dock, Finder, or Start menu usually does not inherit the shell `PATH`, so users whose zig comes from Homebrew, a version manager, or a manual install should pick the binary (for example `/opt/homebrew/bin/zig` or `C:\zig\zig.exe`). The default `zig` looks it up on the `PATH` Claude Desktop sees. |
| `profile` | string | no | `core` | `core` (75 tools) registers the everyday build, test, format, ZLS, docs, and agent workflow tools; `standard` (142 tools) adds static analysis, lint, API, CI-report, and trust tools; `full` (262 tools) registers every tool. Every profile includes `zigars_tool_search` and `zigars_tool_call` for tools it does not register. zigars refuses any other value at startup. |

An MCPB host passes an unset `${user_config.<key>}` through as that literal
text, and zigars refuses empty flag values and unsubstituted placeholders at
startup. So every optional setting the arguments reference carries a non-empty
default, and no flag is ever passed empty.

Before writing a manifest, the build script checks that:

- `workspace` is a required directory with no default;
- every `${user_config.<key>}` in the arguments names a setting that is
  required or has a non-empty default;
- the `profile` default is `core`, `standard`, or `full`;
- every listed tool appears in `docs/tool-index.generated.md` in a group the
  `core` profile registers (`src/manifest/profiles.zig`).

`npm --prefix packages/@zigars/mcpb run manifest` (or `bun run --cwd
packages/@zigars/mcpb manifest:bun`) runs those checks and prints the manifests
for every target, without release archives or the MCPB CLI.

## Commands

From the repository root:

```sh
zig build dist
npm --prefix packages/@zigars/mcpb ci --ignore-scripts
npm --prefix packages/@zigars/mcpb run pack
```

The npm/Node path compiles `src/build.ts` to `dist/build.js` before running.
Bun can run the same TypeScript source directly:

```sh
bun --cwd packages/@zigars/mcpb install --frozen-lockfile --ignore-scripts
bun run --cwd packages/@zigars/mcpb pack:bun
```

Useful variants:

```sh
npm --prefix packages/@zigars/mcpb run manifest
npm --prefix packages/@zigars/mcpb run stage
npm --prefix packages/@zigars/mcpb run validate
npm --prefix packages/@zigars/mcpb run build:darwin
npm --prefix packages/@zigars/mcpb run build:linux
npm --prefix packages/@zigars/mcpb run build:windows
npm --prefix packages/@zigars/mcpb run sign:dev
bun run --cwd packages/@zigars/mcpb validate:bun
bun run --cwd packages/@zigars/mcpb build:darwin:bun
```

The scripts validate manifests with `mcpb validate`, pack with `mcpb pack`,
inspect with `mcpb info`, and write SHA-256 hashes to
`dist/assets/zigars-mcpb-checksums.txt`.

For registry metadata, use the hash of the final published `.mcpb` file. If a
bundle is signed after packing, recompute and publish the hash of the signed
file.
