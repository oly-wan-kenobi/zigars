# Security Policy

## Supported Versions

Security fixes target the current `main` branch and the latest published `0.x`
release tag when one exists. Until `1.0`, older `0.x` releases may receive
fixes at maintainer discretion when a low-risk backport is practical.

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

zigars is not a sandbox for arbitrary untrusted code. Running `zig build`,
`zig test`, profilers, or project-provided build scripts can execute local code.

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
