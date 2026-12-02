# Documentation Index

Start here, then follow the path that matches what you are doing. New users
should read [QUICKSTART.md](../QUICKSTART.md) first; the full
[README.md](../README.md) is the complete reference.

## For users

- [QUICKSTART.md](../QUICKSTART.md) — install and first calls in under five minutes
- [getting-started.md](getting-started.md) — guided first-session walkthrough
- [why-zigars.md](why-zigars.md) — what problem zigars solves vs. plain shell
- [agent-clients.md](agent-clients.md) — wiring Codex, Claude, Gemini CLI, Hermes
- [codex.md](codex.md) — Codex-specific setup
- [cli.md](cli.md) — thin JSON CLI, exit codes, follow-up commands
- [tools.md](tools.md) — tool reference and evidence-tier overview
- [tool-index.generated.md](tool-index.generated.md) — generated catalog of every tool
- [tool-migration.md](tool-migration.md) — old tool calls and their merged or removed replacements
- [skills.md](skills.md) — the 19 shipped `@zigars/skills`
- [backends.md](backends.md) — optional backend setup (ZLS, ZLint, zwanzig, zflame, diff-folded)
- [troubleshooting.md](troubleshooting.md) — common errors and fixes

## For evaluating trust and evidence

- [evidence-tiers.md](evidence-tiers.md) — command/LSP/parser/heuristic labels
- [trust.md](trust.md) — process trust posture and the trust manifest
- [determinism.md](determinism.md) — what "deterministic" means here
- [maturity.md](maturity.md) — feature-area maturity rubric

## For contributors and maintainers

- [architecture.md](architecture.md) — layer boundaries and handler contracts
- [agent-workflows.md](agent-workflows.md) — agent workflow tool design
- [testing.md](testing.md) — test suites, fuzzing, coverage
- [perf.md](perf.md) — runtime observability and audit logging (audit JSONL, cancellation, latency metrics)
- [ci-artifacts.md](ci-artifacts.md) — CI ingestion tooling
- [build-server-protocol.md](build-server-protocol.md) — Zig 0.17 `zig build --listen=-` protocol, implemented for `zig_build_events`
- [dogfooding.md](dogfooding.md) — developing zigars with zigars

## For release managers

- [release.md](release.md) — release checklist and gates
- [release-evidence.md](release-evidence.md) — dated local release-hardening evidence notes for maintainer handoff
- [distribution.md](distribution.md) — npm shim, MCPB, GitHub release channels

## For security auditors

- [security-model.md](security-model.md) — workspace sandbox and path policy
- [security-audit.md](security-audit.md) — security readiness checklist for release reviews (report vulnerabilities through [SECURITY.md](../SECURITY.md))
