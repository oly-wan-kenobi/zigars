# Public Trust Checklist

This page is the short answer to "why should a developer trust zigars in a real
Zig project?" It lists the release-facing quality guarantees, the checks that
enforce them, and the product boundaries that should stay visible.

## Runtime Correctness

1. MCP result ownership is explicit. `tools/call`, `resources/read`, and
   `prompts/get` keep zigars-owned results alive through JSON-RPC serialization
   and release those allocations immediately after the response is sent.
2. Command-backed tools execute argv vectors directly, without a shell. Command
   output is bounded, truncation is reported in structured fields, and command
   timeouts are total wall-clock deadlines.
3. Source writes are preview-first. Mutating tools require `apply=true`, expose
   risk metadata, and report source-write behavior through the manifest. Patch
   sessions add preimage matching and rollback records for applied multi-file
   edits.

## Workspace And Security Boundaries

4. The configured workspace is the primary safety boundary. User paths are
   resolved under `--workspace`, symlink escapes are rejected, and writes use the
   workspace file helper.
5. zigars is not an OS sandbox. `zig build`, `zig test`, profilers, build
   scripts, and optional backends run with the user's local privileges.
6. HTTP transport is loopback-only and requires a per-launch bearer token.
   stdio remains the default MCP transport for agent clients. Every HTTP
   request must send `Authorization: Bearer <token>`; anything else gets 401
   with `WWW-Authenticate: Bearer realm="zigars"`. By default zigars generates
   the token at startup (32 random bytes as 64 hex characters) and writes it
   to `<cache-dir>/http-<port>.token` with mode 0600, after the port is bound;
   stderr names that file but never prints the token. A `shutdown` request,
   Ctrl-C, or SIGTERM (on Windows also Ctrl-Break or closing the console)
   removes it; a killed or crashed server leaves it until the next launch on
   that port replaces it. `--http-token-file <path>` supplies the token
   instead (zigars never removes that file), and
   `--http-no-auth` turns the check off for local testing. The token keeps
   other local processes and users out; it is not network authentication, so
   non-loopback binds stay refused. The Streamable HTTP endpoint also rejects
   cross-origin browser traffic: a present `Origin` must be the server's own
   origin and `Host` must be loopback (403), checked before the token. POST
   bodies must be `application/json` (415), so a web page cannot use a
   CORS-simple request. Sessions use random `Mcp-Session-Id` values. They are
   not an authentication mechanism.

## Public Contract Stability

7. Tool names, schemas, grouping, discovery keywords, risk flags, planning
   metadata, and static-analysis tiers are generated from the typed manifest.
8. `tools/list`, `zigars_capabilities`, and `zigars://tools/schema` expose the
   public contract. Compatibility-sensitive
   changes should be called out in the changelog before a tag.
9. Release notes must include a clean-tree validation evidence block before a
   public tag. This prevents maturity docs from claiming readiness without the
   exact source commit, local gate results, and real-backend validation status.

## Connection-Time Trust Manifest

The MCP `initialize` result (2025-era sessions) and the `server/discover`
result (2026-07-28 clients) link the manifest under
`_meta["dev.zigars/trustManifest"]` as `{"uri": "zigars://trust/manifest",
"mimeType": "application/json"}`. zigars keeps vendor data in `_meta` with a
`dev.zigars/` prefix, like the `dev.zigars/correlation` block on tool results,
so the result carries no non-standard top-level fields. Clients can also
discover the same URI through `resources/list` (resource name
`trust-manifest`) and read it with `resources/read`.

The manifest is JSON with a text fallback through normal MCP resource
serialization. It reports the schema version, workspace root, cache root, path
policy, `apply=true` source-write policy, subprocess classes, the child-process
environment policy (`child_environment`: the allowlisted variable names and
prefixes, whether `--inherit-env` widened it for zigars-managed commands, and
that agent-chosen commands stay on the allowlist), output/body limits,
local-only HTTP posture (`http_transport`: `authentication` is `bearer`,
`none` with `--http-no-auth`, or `not_applicable` over stdio, and
`bearer_token` names the token source and token file, never the token),
configured backend identities, audit-log status
when projected into the runtime, release checksum posture, the command timeout
policy (`timeouts`: the quick and long-running command defaults, the per-call
maximum, and the ZLS request timeout), and known limitations. Backend
availability is only evidence-backed after a doctor probe; otherwise the
manifest points clients to `zigars_doctor`.

Audit logging is disabled unless `--audit-log <workspace-path>` is configured.
When enabled, the default mode records metadata only. Redacted mode masks
secret-like JSON fields, and full mode records raw MCP payloads only after an
explicit `--audit-log-mode full` startup flag and stderr privacy warning.

The manifest does not claim OS sandboxing, byte-identical build determinism, or
verified npm attestations. The npm shim currently verifies release archive
SHA-256 checksums against `zigars-checksums.txt`; npm attestation verification is
not implemented in this phase.

## Trust Tools

`zigars_trust_report` is the machine-readable trust summary for the current
server process. It reports the configured workspace/cache roots, path policy,
source-write policy, the connection-time trust manifest, backend identities,
dependency hash references from `build.zig.zon`, manifest risk audit, and
optional clean-tree evidence. By default it does not run git; pass
`include_clean_tree=true` to include the same clean-tree gate used by
`zigars_clean_tree_gate`.

`zigars_doctor {"probe_backends":true}` adds a Zig version preflight when
`build.zig.zon` declares `minimum_zig_version`. It reports `compatible`,
`incompatible`, `unavailable`, or `unprobed` and includes resolution text for
mismatches. At startup, zigars emits a stderr warning with the same resolution
when that declared minimum exists and the configured `--zig-path` cannot be
confirmed compatible. The server does not fail fast for this policy.

`zigars_command_provenance` reports how registered tools are planned: exact Zig
argv, dynamic command, ZLS request, apply-gated mutation, workspace artifact,
pure analysis, or explicitly unsupported. `zigars_risk_audit` summarizes source
writes, artifact writes, apply gates, backend execution, project-code
execution, and arbitrary user-command execution from the typed manifest.
`zigars_clean_tree_gate` runs `git status --porcelain` with a bounded timeout and
classifies changed paths, including generated or vendored paths.
`zig_generated_file_trace`, `zigars_edit_policy_check`, and
`zigars_generated_route` expose the same generated/vendor policy for individual
edit decisions and route derived paths back to likely source inputs or
regeneration commands.

The clean-tree gate is evidence, not a repository policy engine. It reports what
git returned for the configured workspace and asks the caller to review, commit,
stash, or account for changed paths. It does not reset files, delete generated
outputs, install backends, or prove hosted branch protection. Use the full
`release-check`, release-asset smoke, and clean `Release Readiness` artifact for
public release claims.

## Feature Maturity

10. ZLS-backed tools are bounded and degraded-mode aware. Missing or unsupported
    ZLS capabilities return structured errors instead of generic MCP failures.
11. Docs lookup is provenance-first. Builtin docs are curated, stdlib lookup is
    source-scan based, and language-reference search reports whether it used
    installed or bundled data.
12. Static-analysis tools are tiered. `advisory_orientation` tools are for
    navigation; parser-backed, compiler-backed, ZLS-backed, ZLint-backed, and
    zwanzig-backed tools should be preferred for release decisions.
13. Optional backends are explicit. ZLS, ZLint, zwanzig, zflame, diff-folded,
    Samply, Tracy, and platform profilers are local dependencies with documented
    setup, probe, and compatibility expectations.
14. CI artifact tools disclose parser confidence and scope. `zig_junit` is
    command-level JUnit unless Zig exposes a stable per-test event stream.
15. Agent workflow tools are deterministic advisory helpers. They expose
    included sections, omitted sections, skipped phases, and heuristic limits so
    clients can decide when stronger validation is required.
16. Transactional editing tools are bounded by preimage hashes, apply gates, and
    generated/vendor policy. Refactor helpers return diffs and limitations rather
    than claiming semantic completeness.

## Release Gates

Before a public release, run:

```sh
zig build release-check
zig build dist release-asset-smoke
```

`release-check` covers formatting, generated docs, generated JSON/catalog
fixtures, unit tests, ReleaseSafe compilation, HTTP and stdio MCP smoke tests,
kcov coverage floors, fake-backend conformance report contracts, structured
error-contract scans, least-privilege GitHub Actions permissions, security and
maturity docs, artifact hygiene, and line-budget headroom.

`release-asset-smoke` builds ReleaseSafe archives for all published targets,
checks `zigars-checksums.txt`, verifies archive shape, extracts the native
archive, and runs `zigars --version`.

## External Validation

Some quality signals cannot be forced by the local repository alone:

- GitHub branch protection and release permissions must be configured on the
  hosted repository. Repository workflows declare least-privilege token
  permissions, but hosted branch/release policy still lives outside git.
- Real ZLS, ZLint, zwanzig, zflame, diff-folded, Samply, Tracy, and
  platform-profiler validation is optional because those backends are not
  bundled. The manual `Backend Conformance` workflow and
  `.github/scripts/backend-conformance.sh` exercise real ZLS, ZLint, zwanzig,
  zflame, and diff-folded; use them when release notes need to claim exact
  real-backend validation for those backends. They do not run Samply, Tracy,
  or platform profilers, so their evidence cannot support a claim about those
  profilers. Every public release note should still state real-backend
  validation status explicitly, using `not run` when no real-backend evidence
  artifact exists.
- Public optional-backend claims should come from a clean-tree manual
  `Release Readiness` artifact, including the generated backend compatibility
  matrix and the `ZLS Conformance` report for real ZLS behavior. A run with
  `source_tree_clean: false` is useful for debugging but is not citable release
  evidence.
- Agent-client behavior varies by client. zigars documents Codex, Claude, Gemini,
  Hermes, and generic stdio setup, but clients still own launch environment and
  workspace selection.

When an external signal is absent, release notes should say so directly instead
of implying coverage that did not run.
