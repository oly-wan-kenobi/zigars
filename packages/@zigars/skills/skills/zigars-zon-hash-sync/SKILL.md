---
name: zigars-zon-hash-sync
description: Use when build.zig.zon emits a hash mismatch, when adding, bumping, or relocating a Zig dependency, when a user is stuck in the "bogus hash, build, copy hash, rerun" loop, or when a CI build fails on dependency hash verification.
---

# Zigars Zon Hash Sync

## Purpose

Use this skill to collapse the `build.zig.zon` hash-mismatch dance into one
preview-first edit. The skill restricts itself to repairing hash entries and
routes provenance, license, and security audits to the broader dependency
steward.

`zig_zon_dep_sync` is registered only when zigars runs with `--profile full`.
It writes `build.zig.zon` and, when applied, runs `zig fetch`, so
`zigars_tool_call` cannot run it: if it is missing from the client's tool
list, ask for zigars to be restarted with `--profile full`.

## Workflow

1. Identify the dependency from the failing build text or current manifest:
   name, declared URL or path, declared hash, and the hash the compiler
   reported.
2. Confirm `build.zig.zon` is workspace-local and not on a generated or vendor
   path with `zigars_patch_guard`.
3. Call `zig_zon_dep_sync` with `apply: false` and the `dependency` name (plus
   `url` to override the declared one). The preview runs nothing: read
   `current_manifest_entry`, `url`, and `planned_fetch_command`, the exact
   `zig fetch` argv that apply would run. Only `https://`, `http://`, and
   `git+https://` URLs are accepted; `file://` URLs and bare paths are refused
   because `zig fetch` would read them from outside the workspace. Use a
   `.path` dependency for a local package.
4. Cross-check the URL against the intended source before applying; apply
   makes a network request to it and writes the global package cache.
5. Apply with `apply: true` (and `expected_preimage_sha256` to pin the manifest
   you reviewed). Apply runs the fetch, then replaces the hash behind the
   patch-session preimage check; read `fetched_hash`, `unified_diff`,
   `fetch_command`, and `applied`.
6. Re-run the failing build (or `zigars_validation_run` for the dependency
   resolution phase) to confirm the new hash resolves.
7. For deeper dependency provenance, license, mirror, or security review,
   switch to `zigars-dependency-steward`.

## Claim Boundary

- Hash sync proves the manifest now matches the fetched bytes for the stored
  URL; it does not authenticate that the dependency is trustworthy or that the
  URL points to the intended publisher.
- `apply: true` mutates `build.zig.zon`; always rerun the failing command after
  apply.
- A successful fetch is not a license, provenance, or supply-chain audit.

## Finish

Report:

- dependency identity (name, URL or path, version where pinned);
- old hash and new hash;
- apply status and `unified_diff`;
- post-apply build verification.
