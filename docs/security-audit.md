# Security Readiness Audit

This checklist is for release reviews and MCP-client integration changes.

## Current Position

- zigars is a deterministic Zig workbench, not an OS sandbox.
- The configured workspace is the path boundary.
- Source writes require `apply=true`.
- stdout is reserved for MCP JSON-RPC.
- Build, test, profiler, and backend tools run with the user's privileges.

## Review Checklist

See [security-model.md](security-model.md) for the full statement of each
boundary below.

- The server refuses to start when the workspace (`--workspace`, or the current
  directory) is a filesystem root, the home directory, or a directory that
  contains it; `--allow-broad-workspace` lifts only the home-directory refusal.
- Path inputs call `Workspace.resolve` before reading.
- Output paths call `Workspace.resolveOutput` before writing.
- Generated artifacts use explicit workspace-local output paths and are written
  through `Workspace.writeArtifactFile`, which refuses Zig, ZON, and C-family
  source outside `.zigars-cache/` and `zig-out/`, and anything under `.git/`,
  with `protected_source_path`.
- Caller-chosen artifact outputs of `zig_flamegraph`, `zig_flamegraph_diff`,
  and `zig_analysis_graphs` outside `.zigars-cache/` or `zig-out/` (or, for the
  flamegraph tools, without the expected extension) return
  `artifact_output_requires_apply` unless `apply=true` is set.
- The workspace resolver rejects symlink escapes for existing inputs, existing
  outputs, and output ancestors, including nested outputs whose final parent
  directory does not exist yet.
- Reads, scans, deletes, and writes open the final component through the
  checked parent directory handle without following symlinks.
- Mutating source tools stay preview-first and require `apply=true`.
- Preview-capable edit tools return unified diffs and source/updated hashes
  before writes.
- `zig_zon_dep_sync` runs `zig fetch` only with `apply=true` and accepts only
  `https://`, `http://`, and `git+https://` URLs.
- Free-form `args` are split by `command.splitArgs` and never passed through a shell.
- Forwarded zig `args` pass the build-flag denylist in
  `src/domain/zig/build_flags.zig`: no flag may redirect install output,
  emitted files, caches, the toolchain, build or test logic, or system roots,
  or start a listener.
- zigars runs only executables chosen at startup: the `--*-path` flags,
  `--backend-path <name>=<path>`, `--extra-zig-path`, or the startup `PATH`.
  Per-call `*_path` arguments must equal the configured path.
- Spawned commands receive only the environment allowlist in
  `src/domain/process_env.zig`. `--inherit-env` widens it for zigars-managed
  commands only; `zig_profile_run` always uses the allowlist.
- Tool arguments are validated against typed metadata before handler execution.
- Command results include timeout and output-limit metadata.
- Backend failures use structured `backend_error` payloads.
- ZLS failures preserve status, restart count, timeout, and last-failure data.
- Every HTTP request must carry the per-launch bearer token (401 otherwise).
  `Host` must be loopback and a present `Origin` must be the server's own
  origin (403 otherwise), checked before the token; POST bodies must be
  `application/json`.
- HTTP smoke tests cover `initialize`, `tools/list`, `zigars_capabilities`,
  `zigars_doctor`, the bearer-token gate (owner-only token file, stderr that
  names the file but never the token, and `--http-no-auth`), the Streamable
  HTTP status, session, framing, Host, Origin, and media-type matrix, a
  streamed `tools/call` with progress, and preview/parser coverage for
  performance workflow tools.
- HTTP transport rejects non-loopback bind hosts at startup. There is no
  remote mode; adding one would need real network authentication and a new
  review.
- Stdio fixture tests cover transport framing, formatter write gating, optional
  backend command wiring, and workspace-local generated outputs.
- Coverage summaries are generated from installed Zig test binaries, including
  the pure-Zig release helper, with required kcov line-coverage floors in CI.
- Generated docs are checked against the manifest-derived catalog.

## Known Trust Boundaries

- `zig build`, `zig test`, and build scripts can execute project code.
- ZLS, ZLint, zwanzig, zflame, diff-folded, Samply, Tracy, and platform
  profilers are local executables.
- The workspace realpath boundary rejects symlink escapes through existing path
  ancestors. Concurrent filesystem races by untrusted local processes are only
  partly mitigated: reads, scans, deletes, and writes open the final component
  through the checked parent directory handle without following symlinks, and
  on Linux and macOS that handle's own path is checked against the workspace
  again. Windows skips that re-check, and a local process that can write inside
  the workspace can still change files between zigars' checks and later use.
- MCP clients decide when to call tools and how to display structured results.
- Vulnerabilities should be reported through `SECURITY.md`; confirm its private
  reporting channel is still valid before a public release.

## Release Gate

Run:

```sh
zig build release-check
```

Then inspect any tool or backend changes against this checklist before tagging.
