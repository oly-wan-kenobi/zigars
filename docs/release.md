# Release Checklist

Before publishing, run the same gate CI uses and the release-asset gate:

```sh
zig build release-check
zig build dist release-asset-smoke
npm --prefix packages/@zigars/mcp ci --ignore-scripts
npm --prefix packages/@zigars/mcp run test:node
(cd packages/@zigars/mcp && npm pack --dry-run)
npm --prefix packages/@zigars/mcpb ci --ignore-scripts
npm --prefix packages/@zigars/mcpb run pack
```

`npm test` in `packages/@zigars/mcp` runs the Bun suite (`test:bun`) and needs
Bun on `PATH`; the release workflow runs `test:node`, and CI runs both.

For a public release candidate, also run the manual `Release Readiness`
workflow. That workflow creates one evidence package containing the local
release gate, release-asset smoke result, real optional-backend conformance
report, real ZLS conformance report, and generated backend compatibility
matrix. Treat this workflow as release-required when the release notes claim
support for optional backends. The package is release-citable only when
`release-readiness.json` records the exact `source_commit` being tagged and
`source_tree_clean: true`. When maintainers use repo-pinned optional backend
setup, the evidence package also includes `backend-provisioning/real_backend_pins.json`
and `backend-provisioning/checksums.sha256`.

The gate includes formatting, generated docs/JSON drift checks, `zig build
test`, ReleaseSafe compilation, the HTTP smoke and stdio fixtures against the
ReleaseSafe binary, kcov coverage (unit binaries plus the HTTP/stdio fixtures
against the Debug binary), backend conformance contract smoke, backend scenario
manifest drift, artifact hygiene, architecture guard, hex architecture
inventory, and public MCP contracts.

It also checks [trust.md](trust.md) and [maturity.md](maturity.md) so release
readiness cannot drift away from the documented product boundaries. The gate
verifies that the build wires `mcp` to the vendored protocol module under
`src/adapters/mcp/protocol/` (with its MIT notice) instead of a URL dependency
or a patched MCP server wrapper, and that the first-party
adapter still exposes explicit `tools/call`, `resources/read`, and `prompts/get`
post-serialization cleanup hooks.

The release drift tools provide the same contract as MCP-facing preflight
checks: `zigars_docs_drift_check` verifies public documentation markers and
generated-index coverage, `zigars_release_claim_check` scans public docs for
conservative overclaim tokens, and `zigars_tool_index_check` compares registered
tools to `docs/tool-index.generated.md`. These tools are read-only convenience
checks; the release authority remains the build targets above.

Release-intelligence tools can organize supporting evidence before the gate:
`zig_release_plan` lists observed and missing release evidence,
`zig_semver_suggest` suggests a conservative bump from supplied API/release
text, `zig_release_notes_draft` drafts editable notes, and
`zig_release_evidence_pack` packages evidence pointers and verification
commands. They do not execute release gates, tag, publish, or certify skipped
checks.

Use [release-evidence.md](release-evidence.md) for local phase handoff notes
when docs, package, skills, or adoption hardening changes need exact command
evidence before a public release note is drafted. A phase note is useful
maintenance context, but public optional-backend claims still require clean-tree
`Release Readiness` evidence for the exact release commit.

The default GitHub Actions PR/main workflow then runs
`zig build dist release-asset-smoke` in the same Zig job, so archive shape,
checksums, and native archive runtime behavior are verified before a tag workflow
can publish anything. The HTTP JSON-RPC smoke test covers `initialize`,
`tools/list`, `zigars_capabilities`, and `zigars_doctor` using
`tests/fixtures/http-smoke.expect.json`, the bearer-token gate and Streamable
HTTP transport matrix, a streamed `tools/call`, and parser/preview coverage for
coverage maps, benchmark comparison, Samply profile import/summary, Tracy
planning/probe/capture preview, and performance evidence bundles. The stdio
fixture covers newline JSON transport, formatting preview/apply, zwanzig SARIF
passthrough, zflame SVG output metadata, ZLint diagnostics/SARIF/rules/fix
preview normalization, CI annotation contracts, structured profiling plans, and
diff-folded flamegraph flow with fake backend executables.

## Release Gate Topology

`build.zig` is the authoritative topology for local release gates:

| Gate | Command or owner | Purpose |
|---|---|---|
| Format and drift | `zig build fmt-check`, `zig build docs-check`, `zig build json-check` | Check Zig formatting, generated `docs/tool-index.generated.md`, and JSON fixture/catalog syntax. |
| Unit binaries | `zig build test` | Run the library, executable, tools, fuzz, and cancellation test binaries. |
| ReleaseSafe | `zig build release-safe` | Compile the release binary with ReleaseSafe optimization. |
| Coverage and fixtures | `zig build coverage` and the release coverage command in `release-check` | Enforce kcov floors, with the HTTP/stdio fixtures run under kcov against the Debug binary; `release-check` also runs those fixtures against the ReleaseSafe binary without kcov. |
| Backend contracts | `zig build backend-contract-scenarios`, `zig build backend-conformance-contract` | Detect scenario manifest drift and smoke-test fake backend conformance report shape. |
| Architecture | `zig build architecture-guard`, `zig build hex-architecture-inventory` | Enforce target-layer import/effect rules and root/retired-surface inventory. |
| Public contracts | `zig build public-contracts` | Check no-patch MCP behavior, advertised capabilities, public schema/result/error shape, resource/prompt fixtures, and report contracts. |
| Hygiene | `zig build artifact-hygiene` | Check generated artifact paths, line budgets, pure-Zig tree policy, stale/forbidden tokens, workflow permissions, security policy, public claims, and tool/resource/CLI error contracts. |

`zig build dist release-asset-smoke` is the separate package gate. It builds the
archives, verifies checksums and required archive contents, and runs the native
archive when one matches the current host.

## Public Contracts

`tools/release/public_contracts.zig` aggregates the MCP contract checks used by
`zig build public-contracts` and `zig build release-check`. The current public
contract practice is:

- no MCP URL dependency or patched MCP module in `build.zig` or
  `build.zig.zon`; `mcp` is the vendored module under
  `src/adapters/mcp/protocol/` with its MIT notice intact;
- first-party MCP server cleanup hooks for tool results, resources, and prompts;
- advertised capabilities for completions, resource subscriptions, tasks, and
  pagination;
- manifest-to-MCP schema projection, required-field counts, structured
  invalid-argument results, apply gates, and plan metadata;
- resource and prompt fixture coverage, public resource URI and prompt names,
  and resource/prompt routing contracts;
- backend conformance, release-readiness, and real-ZLS report invariants;
- backend scenario manifest drift between
  `tests/integration/backend-contract/scenarios.zig`,
  `tests/integration/backend-contract/SCENARIOS.md`,
  `.github/scripts/backend-conformance.sh`, and
  `.github/scripts/backend-conformance-contract-smoke.sh`.

Release notes must include a short validation evidence block. At minimum, record
the source commit, clean-tree status, `zig build release-check`, `zig build dist
release-asset-smoke`, fake-backend fixtures, and real-backend validation status.
For real optional backends, cite only clean-tree `Release Readiness` evidence or
say `not run`; do not claim real backend coverage from fake-backend fixtures.
The evidence block must name the backend executable paths, probe/version status,
scenario matrix status, and artifact hashes used for every optional backend
claim, or explicitly state that the backend was not claimed for that release.

When the `Release Readiness` workflow runs, use its generated
`release-readiness.md`, `backend-conformance/summary.md`, and
`zls-conformance/summary.md` files as the release-note source of truth. The
backend compatibility matrix is generated from executable paths, SHA-256 hashes,
version/probe output, platform metadata, tested capabilities, and pass/fail
status. Do not hand-write broader compatibility claims than the generated matrix
supports. If the script was run with `ZIGARS_ALLOW_DIRTY_RELEASE_READINESS=1`,
the generated summary is non-release evidence and must not be used as final
release-note validation until rerun from a clean tree.

CI also uploads a `zigars-coverage` artifact. The artifact includes
`coverage/summary.json` with the installed library, executable, tooling, and fuzz
test binary results, per-suite floors, measured kcov coverage, configured coverage
floors, and floor pass/fail fields. It also includes the per-binary kcov reports
under `coverage/kcov/`, plus a `<binary>.failure.log` with the full output of
any test binary that failed under kcov.

`release-check` includes `zig build artifact-hygiene`, which fails if known
generated directories such as `.zig-cache/`, `zig-out/`, `zig-pkg/`, `dist/`, or
`coverage/` are tracked by git. The tracked-artifact gate scopes `dist/` to the
top-level release-asset directory. The npm package output
`packages/@zigars/mcp/dist/*.js` is a deliberate exception: it is compiled from
the package TypeScript `src/` and committed so the shim runs via `npx`/`bunx`
without a build step. `packages/@zigars/mcp/.gitignore` keeps `node_modules/`
and `dist/test/` untracked while tracking the runtime `dist/` output, and the
hygiene gate does not flag this package `dist/`.

`artifact-hygiene` is broader than generated-file detection. Its policy tables
live in `tools/release/release_rules.zig`, and its checker lives in
`tools/release/release_checks.zig`. The hygiene gate also enforces:

- line budgets and required headroom for large or trust-critical files;
- pure-Zig project-owned trees by rejecting tracked `.py` files under `.github`,
  `docs`, `examples`, `scripts`, `src`, `tests`, and `tools`. The gate matches
  the `.py` extension only and intentionally does not cover the npm `packages/`
  tree, which is JS/TS by design. Vetted inline Python inside
  `.github/scripts/*.sh` conformance heredocs is CI-only embedded scripting, not
  a shipped `.py` file, so it is out of scope for this gate (see AGENTS.md);
- forbidden global/runtime/logging tokens and known stale-code tokens;
- ignored-error hygiene for LSP, smoke, fixture, fake-backend, release-check,
  and CLI helper paths;
- workflow permission minima, including read-only contents for CI/conformance
  workflows, `permissions: {}` defaults with job-level `security-events: write`
  for CodeQL and Scorecard (plus Scorecard's `id-token: write` and published
  results), and write/id-token/attestation permissions for release publishing,
  plus the release workflow's job split, `release` environment, unpersisted
  checkout credentials, and lockfile installs without lifecycle scripts;
- action pinning: every `uses:` in `.github/workflows/` names a full
  40-character commit SHA, a local `./` action, or a `docker://` image pinned
  by `@sha256:` digest;
- structured tool, resource, and CLI error contract scans;
- static-analysis capability tier and source-read-only/apply-gated write
  checks;
- optional-backend, command-running, agent-workflow, CI-artifact,
  docs-lookup, release-evidence, maturity, trust, foundation, adoption,
  security-policy, and public-claim documentation checks.

`zig build dist` builds all release targets with ReleaseSafe optimization and
writes archives plus `zigars-checksums.txt` under `dist/assets`.
`zig build release-asset-smoke` verifies every checksum, checks required files in
each archive, extracts the native archive for the current runner OS/architecture,
and runs `zigars --version` from it.

`npm --prefix packages/@zigars/mcpb run pack` consumes those release archives and
writes MCPB desktop bundles plus `zigars-mcpb-checksums.txt` under `dist/assets`.
The package is TypeScript; the npm/Node path compiles `src/build.ts` to
`dist/build.js`, while `bun run --cwd packages/@zigars/mcpb pack:bun` runs the
same TypeScript source directly. The scripts run `mcpb validate`, `mcpb pack`,
and `mcpb info` from the `@anthropic-ai/mcpb` devDependency, pinned to an exact
version in `package.json` and locked by `package-lock.json` and `bun.lock`; the
build refuses to run when the installed CLI differs from the pin and never
downloads one at run time. Use
`npm --prefix packages/@zigars/mcpb run sign:dev` for a self-signed development
bundle only; production `fileSha256` values must be computed from the exact
final `.mcpb` files that will be published.

## Publishing

1. Work from a clean checkout of the zigars repository at the commit to tag.
2. Confirm `zig build version` matches the intended release version.
3. Run `zig build release-check`.
4. Run `zig build dist release-asset-smoke`.
5. Run npm package checks:

```sh
npm --prefix packages/@zigars/mcp ci --ignore-scripts
npm --prefix packages/@zigars/mcp run test:node
bun run --cwd packages/@zigars/mcp test:bun   # needs Bun
git diff --exit-code -- packages/@zigars/mcp/dist
(cd packages/@zigars/mcp && npm pack --dry-run)
npm --prefix packages/@zigars/skills ci --ignore-scripts
npm --prefix packages/@zigars/skills test
```

6. Build and inspect MCPB artifacts:

```sh
npm --prefix packages/@zigars/mcpb ci --ignore-scripts
npm --prefix packages/@zigars/mcpb run pack
unzip -l dist/assets/zigars-darwin-universal.mcpb
unzip -l dist/assets/zigars-linux-x64.mcpb
unzip -l dist/assets/zigars-windows-x64.mcpb
cat dist/assets/zigars-mcpb-checksums.txt
```

The expected MCPB release files are:

- `zigars-darwin-universal.mcpb`
- `zigars-linux-x64.mcpb`
- `zigars-windows-x64.mcpb`
- `zigars-mcpb-checksums.txt`

`zigars-darwin-universal.mcpb` requires `lipo` or `llvm-lipo` to combine the
macOS x86_64 and aarch64 release binaries. The Linux and Windows MCPB files
currently contain x86_64 binaries because MCPB compatibility metadata does not
provide CPU architecture selectors.

7. Run the manual `Release Readiness` workflow with the real backend paths that
   the release intends to claim. Prefer `pinned_backend_setup: true` when the
   release should cite the repo-owned backend pins. Confirm
   `release-readiness.json` records the intended `source_commit`,
   `source_tree_clean: true`, matching subreport commits, backend pin evidence
   when used, and a passed scenario matrix for every claimed backend. If only
   ZLS is being refreshed, cite the `ZLS Conformance` workflow run for the
   tagged commit (it runs on pushes to `main` and on pull requests, and can be
   dispatched manually): its `current` lane covers Zig 0.17.1 with ZLS 0.17.0
   and its `support-window` lane covers a Zig 0.16.0 project with ZLS 0.16.1.
8. Smoke-test MCPB installation in Claude Desktop on macOS, Windows, and Linux
   where those platforms will be claimed. If a platform cannot be tested before
   publication, state that explicitly in the release notes.
9. Confirm [maturity.md](maturity.md) still says every major feature area is at
   the intended public rating without hiding known limitations.
10. Confirm [trust.md](trust.md) still matches the release notes, especially any
   absent external validation for branch protection, optional backends, or
   client-specific behavior.
11. Add a validation evidence block to the release notes, including real-backend
   validation status. If the manual backend conformance script or workflow did
   not run, say `not run` instead of implying coverage.
12. Confirm the tag and GitHub release do not already exist.
13. Confirm npm publishing credentials. The preferred path is npm trusted
   publishing: on npmjs.com, add a trusted publisher to `@zigars/mcp` and to
   `@zigars/skills` with repository `oly-wan-kenobi/zigars`, workflow
   `release.yml`, and environment `release`. The publish job requests an
   OIDC token (`id-token: write`) and installs npm 11.6.2, which exchanges it
   for a short-lived publish token. Until trusted publishing is configured, npm
   falls back to the `NPM_TOKEN` secret (a granular token with publish access
   to the `@zigars` scope), exposed as `NODE_AUTH_TOKEN`; delete that secret
   once a trusted-publishing release has succeeded. npm provenance requires a
   public repository; while the repository is private the workflow skips npm
   publishing and the packages must not be claimed as installable.
   Also confirm the `release` environment exists (Settings > Environments;
   GitHub creates it on first use) and has the required reviewers who must
   approve each publication.
14. Tag the release:

```sh
version="$(zig build version)"
git tag -a "v${version}" -m "zigars ${version}"
git push origin "v${version}"
```

The tag workflow (`.github/workflows/release.yml`) runs four jobs:

1. `build` (token: `contents: read`, checkout credentials not persisted)
   generates an SPDX SBOM of the tagged source tree with `anchore/sbom-action`,
   installs Zig from a mirror or ziglang.org against the SHA-256 pinned in
   `.github/scripts/install-zig-release.sh` (no Actions cache is restored),
   verifies the tag against `zig build version`, the `@zigars/mcp`,
   `@zigars/skills`, and `@zigars/mcpb` package manifests, and `server.json`
   (its `version` and its npm package `version`), reruns
   `zig build release-check`, runs `zig build dist release-asset-smoke`,
   builds the MCPB bundles, runs the npm package tests from lockfiles with
   `npm ci --ignore-scripts`, checks that `packages/@zigars/mcp/dist` matches
   its TypeScript source, packs both npm tarballs, and uploads everything as
   workflow artifacts.
2. `attest` (`id-token: write`, `attestations: write`) downloads the release
   assets and creates one build-provenance attestation covering every archive,
   every `.mcpb` bundle, `zigars-checksums.txt`,
   `zigars-mcpb-checksums.txt`, and `zigars-sbom.spdx.json`. It runs no
   repository code. The job runs only for a public repository; on a private
   one it is skipped and the release notes must not claim provenance
   attestations.
3. `release` (environment `release`, `contents: write`) uploads the archives,
   bundles, checksum files, and SBOM to the GitHub release, then, for a public
   repository only, verifies that the published release serves every archive
   the npm launcher resolves with a matching checksum.
4. `publish-npm` (environment `release`, `id-token: write`) publishes the
   exact `@zigars/mcp` and `@zigars/skills` tarballs the build job tested, in
   that order, with `npm publish --provenance --access public`, after the
   GitHub release exists, so release assets exist before any npm version
   becomes installable. It is skipped for a private repository.

GitHub Actions are pinned to full commit SHAs with the version in a trailing
`# vX.Y.Z` comment on the same line, and `zig build artifact-hygiene` rejects an
unpinned `uses:`. Dependabot (`.github/dependabot.yml`) proposes weekly bumps
and updates the SHA and the comment together.

After the npm packages are public, publish the MCP Registry entry by hand with
the `mcp-publisher` steps in
[distribution.md](distribution.md#mcp-registry).

The manual `Release Readiness` and `Backend Conformance` workflows expose an
optional `setup_command` `workflow_dispatch` input that is interpolated directly
into a `run:` step (arbitrary command execution by design). This is an accepted
risk: those workflows are manual-dispatch only, runnable only by write-access
actors, and execute under a `contents: read` token. The decision is to keep the
input as-is (documented with an inline comment at each `Optional … setup`
step). Do not connect this input to an untrusted trigger such as
`pull_request`. The `ZLS Conformance` workflow has no `setup_command` input: it
provisions only the repo-pinned, checksum-verified ZLS releases, which is why
it can also run on `push` and `pull_request` under the same `contents: read`
token.

A workflow-published version is public only after the tag workflow finishes,
the GitHub release contains all expected archives and `zigars-checksums.txt`,
and `gh attestation verify` finds the build-provenance attestations in GitHub's
attestation store (they are not release assets). Do not advertise archive
installation for a version until that verification is complete.

If GitHub Actions are unavailable and a manual release is unavoidable, the
release notes must say so explicitly. Include the exact source commit, the local
gates that passed, and the fact that the checksum file is the verification
record for that release. Do not claim GitHub provenance attestations for a
manual release unless `gh attestation verify` finds them for its files.

```sh
version="$(zig build version)"
gh release view "v${version}" --json tagName,assets
```

Release assets are named:

- `zigars-x86_64-linux-gnu.tar.gz`
- `zigars-aarch64-linux-gnu.tar.gz`
- `zigars-x86_64-linux-musl.tar.gz`
- `zigars-aarch64-linux-musl.tar.gz`
- `zigars-x86_64-macos.tar.gz`
- `zigars-aarch64-macos.tar.gz`
- `zigars-x86_64-windows-gnu.tar.gz`
- `zigars-aarch64-windows-gnu.tar.gz`
- `zigars-checksums.txt`
- `zigars-darwin-universal.mcpb`
- `zigars-linux-x64.mcpb`
- `zigars-windows-x64.mcpb`
- `zigars-mcpb-checksums.txt`
- `zigars-sbom.spdx.json`

See [SECURITY.md](../SECURITY.md#verifying-releases) for how users verify
these files.

## Package Hygiene

- `build.zig.zon` declares no package dependencies. The `mcp` module is a
  trimmed copy of `mcp.zig` 0.0.5 vendored under `src/adapters/mcp/protocol/`;
  keep its `LICENSE` and the `NOTICE.md` entry in sync with it. Do not add
  patches under `third_party` or route `mcp` through a wrapper module; if zigars
  needs server-side behavior, keep it in the first-party adapter under `src/`.
- Dependency review can use `zig_dependency_update_plan`,
  `zig_dependency_fetch_check`, `zig_dependency_lock_audit`, `zig_sbom`,
  `zig_dependency_security_report`, `zig_dependency_provenance`,
  `zig_dependency_license_summary`, and
  `zig_github_dependency_submit_plan` as local evidence helpers. Scanner tools
  ingest supplied ZAT or OSV reports but do not contact external services.
- Release targets are defined once in `tools/release/release_targets.zig`; update that
  table when adding or removing a published archive target.
- `zig-pkg/`, `.zig-cache/`, `.zigars-cache/`, and `zig-out/` are local artifacts
  and are not part of the published package.
- `coverage/` is generated by `zig build coverage` and is not part of the
  published package.
- Keep the typed manifest under `src/manifest/` as the single authority for
  tool names, schemas, grouping, discovery keywords, risk flags, planning
  metadata, and handler references when adding, renaming, or removing tools.
- Regenerate `docs/tool-index.generated.md` with `zig build tool-index` after
  manifest or static catalog note changes.
- Keep `tests/fixtures/http-smoke.expect.json` synchronized with public MCP
  discovery surfaces when changing tool names or schema fields.

## Repository Hygiene

- Avoid committing generated cache output.
- Before tagging, run `git status --short` from the repository root and confirm
  only intentional source, docs, and workflow changes are present.
