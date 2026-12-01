// Copies fixture projects into throwaway workspaces so a run never writes
// build output, caches, or artifact registries into the repository.
import { createHash } from "node:crypto";
import { cpSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

export const PACKAGE_ROOT = resolve(dirname(fileURLToPath(import.meta.url)), "..", "..");
export const DEFAULT_FIXTURE = join(PACKAGE_ROOT, "fixtures", "project");
export const SLOW_BUILD_TEMPLATE = join(PACKAGE_ROOT, "fixtures", "slow", "build.zig");

/** Directories a copy leaves out: build output and caches from earlier runs. */
const SKIPPED_DIRS = new Set([".zig-cache", "zig-cache", "zig-out", ".zigars-cache", "zig-pkg"]);

/** A fresh temporary root that holds every workspace one run creates. */
export function makeRunRoot(prefix = "zigars-contract-") {
  return realpathSync(mkdtempSync(join(tmpdir(), prefix)));
}

/** Copies `fixtureDir` to `<root>/<name>` without caches; returns its real path. */
export function materializeWorkspace(fixtureDir, root, name) {
  const target = join(root, name);
  cpSync(fixtureDir, target, {
    recursive: true,
    filter: (source) => !SKIPPED_DIRS.has(basename(source)),
  });
  return realpathSync(target);
}

/** The slow fixture's build.zig with the sleep duration filled in. */
export function slowBuildScript(seconds, template = readFileSync(SLOW_BUILD_TEMPLATE, "utf8")) {
  if (!Number.isInteger(seconds) || seconds < 1) throw new Error(`slow build needs a positive whole number of seconds, got ${seconds}`);
  if (!template.includes("SLEEP_SECONDS")) throw new Error("slow build template has no SLEEP_SECONDS placeholder");
  return template.replaceAll("SLEEP_SECONDS", String(seconds));
}

/** A copy of the fixture whose `zig build` install step sleeps `seconds`. */
export function makeSlowWorkspace(fixtureDir, root, name, seconds) {
  const ws = materializeWorkspace(fixtureDir, root, name);
  writeFileSync(join(ws, "build.zig"), slowBuildScript(seconds));
  return ws;
}

/**
 * Registers one text artifact in the workspace's artifact registry, in the
 * JSONL format zigars workflows write, so `zigars://artifacts/{sha}` has an
 * entry to resolve. Returns the artifact's sha256.
 */
export function seedArtifactRegistry(ws) {
  const dir = join(ws, ".zigars-cache", "artifacts");
  mkdirSync(dir, { recursive: true });
  const relPath = ".zigars-cache/artifacts/contract-sample.txt";
  const absPath = join(ws, relPath);
  const content = "zigars contract-test sample artifact\n";
  writeFileSync(absPath, content);
  const sha256 = createHash("sha256").update(content).digest("hex");
  const entry = {
    path: relPath,
    abs_path: absPath,
    bytes: Buffer.byteLength(content),
    sha256,
    indexed_at_unix_ms: 0,
    provenance: { producer: "zigars-contract-tests", artifact_kind: "text", toolchain: { zig_path: "zig" } },
  };
  writeFileSync(join(dir, "registry.jsonl"), `${JSON.stringify(entry)}\n`);
  return sha256;
}

export function removeRunRoot(root) {
  rmSync(root, { recursive: true, force: true, maxRetries: 3 });
}
