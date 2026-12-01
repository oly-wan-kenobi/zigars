# Security Policy

## Supported Versions

| Version | Security fixes |
| --- | --- |
| `main` | Yes |
| Latest published `0.x` release | Yes |
| Older `0.x` releases | At maintainer discretion, when a low-risk backport is practical |
| Unreleased forks and local builds | No |

Until `1.0`, a fix normally ships in the next `0.x` release rather than as a
patch to an older line. The npm packages `@zigars/mcp` and `@zigars/skills`
and the MCPB bundles follow the zigars release they were published with.

## Reporting a Vulnerability

Please report vulnerabilities privately to the maintainers rather than opening a
public issue first.

Preferred channel:

- Use GitHub private vulnerability reporting for this repository:
  <https://github.com/oly-wan-kenobi/zigars/security/advisories/new>

Fallback channel:

- If GitHub private reporting is unavailable because of repository visibility or
  account settings, email `oliver.guenthardt@digitecgalaxus.ch` with the subject
  prefix `[zigars security]`.

<!-- TODO(maintainers): add a role-based security alias for the project and list
it here once one exists; keep the address above as a fallback until then. -->

Include:

- Affected zigars version or commit.
- Operating system and Zig/ZLS versions.
- MCP client and server configuration.
- Minimal reproduction steps.
- Whether the issue can read or write files outside `--workspace`, execute
  unexpected commands, corrupt source files without `apply=true`, or leak data
  through stdout.

Do not include exploit details in a public issue or discussion before maintainers
have acknowledged and triaged the report.

## Response Expectations

Maintainers aim to acknowledge a private vulnerability report within 7 days and
provide an initial triage assessment within 14 days. The expected fix and
disclosure timeline depends on severity, available reproductions, and release
risk. When a fix ships, release notes should describe the impact and affected
versions without exposing unnecessary exploit detail.

## Security Boundaries

This section summarizes the guarantees; [docs/security-model.md](docs/security-model.md)
has the full model and threat matrix.

zigars' primary boundary is the configured workspace:

- User-provided paths must resolve under `--workspace`.
- Existing input paths, existing output paths, and the nearest existing output
  parent are realpathed before acceptance. Symlinks are supported only when the
  real target remains inside the workspace; symlink escapes are rejected.
- Source writes require `apply=true`.
- stdout is reserved for MCP JSON-RPC.
- Command-backed tools run in the configured workspace.
- Tool arguments are validated before handlers run, and free-form `args` values
  are split into argv vectors without shell execution.
- Optional backends such as ZLS, zwanzig, zflame, and platform profilers run as
  local tools with the user's privileges.
- The server refuses to start when the workspace is a filesystem root, the home
  directory, or a directory that contains it. `--allow-broad-workspace` lifts
  only the home-directory refusal.

zigars is not a sandbox for arbitrary untrusted code. Running `zig build`,
`zig test`, profilers, or project-provided build scripts can execute local code.
Open only projects whose build scripts you would run yourself.

### HTTP Transport

stdio is the default transport. `--transport http` is meant for local
integrations only:

- The listener binds only a loopback host (`127.0.0.1`, `localhost`, or
  `::1`); any other `--host` is refused at startup.
- Every request must carry a loopback `Host` header, which defeats DNS
  rebinding. A present `Origin` must be the server's own origin (`http`, a
  loopback host, and the bound port), so pages served from other local ports
  are rejected with 403. POST bodies must be `application/json`, which rules
  out CORS-simple form and `text/plain` posts, and zigars sends no CORS headers.
- Every request must send `Authorization: Bearer <token>` with the server's
  per-launch token; anything else gets 401 with `WWW-Authenticate: Bearer
  realm="zigars"`. zigars generates the token at startup (32 random bytes,
  hex) and writes it to `<cache-dir>/http-<port>.token` with mode 0600.
  stderr names the file but never prints the token, and a clean shutdown
  removes it. The server compares SHA-256 digests in constant time.
  `--http-token-file <path>` supplies the token instead. See
  [docs/security-model.md](docs/security-model.md) for details.
- `--http-no-auth` turns the token check off. Any local process or user that
  can reach the port can then call every tool the server registers, with the
  server's privileges. Use it only for local testing.
- The token is a local secret, not network authentication. Processes running
  as the same user can read the token file. Do not expose the endpoint through
  a proxy, tunnel, or port forward, and treat the token like a local password.
- `Mcp-Session-Id` values are 128-bit random identifiers that scope the MCP
  lifecycle per client. They are not credentials.
- Request bodies are capped at 4 MiB, and connection deadlines bound idle,
  read, write, and drain time.

### Executables and Backends

- zigars runs only executables chosen when the server starts: `--zig-path`,
  `--zls-path`, `--zlint-path`, `--zwanzig-path`, `--zflame-path`,
  `--diff-folded-path`, the repeatable `--backend-path <name>=<path>` for
  per-call backends, and `--extra-zig-path` for `zig_matrix_check`. An unset
  backend runs by name from the startup `PATH`.
- A per-call path argument such as `lldb_path` or `zvm_path` must equal the
  configured path; anything else is refused before a process starts.
- argv goes to the operating system verbatim: zigars never reads a `#!` line
  to pick an interpreter and never runs commands through a shell.
- Tools that run a backend are never advertised as read-only to MCP clients,
  so clients do not auto-approve process execution.
- Keep untrusted directories off the `PATH` the server starts with.

### Arguments and Build Flags

- Free-form `args` are split into argv vectors without shell expansion.
- Arguments forwarded to `zig` cannot redirect work outside the workspace. One
  policy covers every tool that forwards `args`: install prefixes, emitted
  output files, cache, global-cache, and `--zig-lib-dir` locations, replaced
  build files, build runners, and test runners, system roots, and the
  `--webui` listener (with the bare `--fuzz` and `--time-report` that imply
  it) are rejected in every operand form with an `argument_error`, and nothing
  runs.
- Direct compiler commands also reject absolute and `..` path operands, and
  file operands zigars passes to `zig` are always resolved workspace paths.
- `zig_zon_dep_sync` accepts only `https://`, `http://`, and `git+https://`
  URLs and runs `zig fetch` only with `apply=true`.

### Child Environment

Spawned commands receive an allowlisted environment, not the server's full
environment: `PATH`, `HOME`, user and locale variables, temp and cache
directories, `ZIG_*`, trace context, and the Windows system variables that
programs need. API tokens, cloud credentials, SSH agent sockets, and proxy
settings are dropped. The operator flag `--inherit-env` restores full
inheritance for zigars-managed commands (for example when `zig fetch` needs a
proxy); `zig_profile_run` always uses the allowlist. The trust manifest
resource reports the active policy. A command that times out, is cancelled, or
exceeds its output limit is stopped together with the processes it started.

### npm Launcher

`@zigars/mcp` downloads only from the GitHub release matching its own version,
verifies the archive SHA-256 against `zigars-checksums.txt` before extracting,
re-hashes its cached binary before every start, extracts with the system
`tar` (on Windows always `%SystemRoot%\System32\tar.exe` by absolute path),
runs zigars without a shell, and writes diagnostics only to stderr.

### Project Supply Chain

GitHub Actions are pinned to full commit SHAs and updated by Dependabot;
`zig build artifact-hygiene` rejects an unpinned action. Workflows run with
least-privilege tokens and do not persist checkout credentials. CodeQL scans
the TypeScript/JavaScript sources and the workflows, and OpenSSF Scorecard
tracks repository security practices. npm dependencies are installed from
committed lockfiles with lifecycle scripts disabled. Releases are built by a
read-only job and published by separate jobs behind the `release` environment.

## Verifying Releases

Each GitHub release published by the tag workflow carries the platform
archives, the MCPB bundles, `zigars-checksums.txt`, `zigars-mcpb-checksums.txt`,
and `zigars-sbom.spdx.json`. Verify a download before running it:

- Checksums. Download the archive and the checksum file from the same release,
  then compare:

  ```sh
  sha256sum --check --ignore-missing zigars-checksums.txt        # Linux
  shasum -a 256 --check --ignore-missing zigars-checksums.txt    # macOS
  ```

  On Windows, compare `(Get-FileHash zigars-x86_64-windows-gnu.tar.gz).Hash`
  with the matching line. Use `zigars-mcpb-checksums.txt` for `.mcpb` files.
- Build provenance. Releases built from the public repository have a GitHub
  build-provenance attestation for every archive, every `.mcpb` bundle, both
  checksum files, and the SBOM. With the GitHub CLI:

  ```sh
  gh attestation verify zigars-x86_64-linux-musl.tar.gz \
    --repo oly-wan-kenobi/zigars \
    --signer-workflow oly-wan-kenobi/zigars/.github/workflows/release.yml
  ```

  A file without a matching attestation was not produced by the release
  workflow. Releases published manually or while the repository was private
  have no attestations; their release notes say so.
- npm packages. `@zigars/mcp` and `@zigars/skills` are published with npm
  provenance from the same workflow. In a project that installed them, run
  `npm audit signatures`; the package page on npmjs.com also links the
  provenance to the source commit and workflow run.
- Launcher checks. `@zigars/mcp` downloads `zigars-checksums.txt` and the
  archive for your platform from the release that matches its own version,
  refuses an archive whose SHA-256 differs, and re-hashes its cached binary
  before every start.
- SBOM. `zigars-sbom.spdx.json` is an SPDX document of the tagged source tree
  (npm lockfiles, the GitHub Actions the workflows use, and other manifests the
  generator recognizes). The zigars binary itself has no Zig package
  dependencies; [NOTICE.md](NOTICE.md) lists the vendored code.
