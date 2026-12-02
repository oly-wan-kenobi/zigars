import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { test } from "node:test";
import {
  DEFAULT_FIXTURE,
  SLOW_BUILD_TEMPLATE,
  makeRunRoot,
  makeSlowWorkspace,
  materializeWorkspace,
  removeRunRoot,
  seedArtifactRegistry,
  slowBuildScript,
} from "../src/lib/fixtures.mjs";

test("the bundled fixture is a Zig project", () => {
  for (const file of ["build.zig", "build.zig.zon", "src/main.zig", "src/root.zig"]) {
    assert.ok(existsSync(join(DEFAULT_FIXTURE, file)), `${file} missing`);
  }
});

test("materializeWorkspace copies sources but not build output or caches", (t) => {
  const root = makeRunRoot("zigars-contract-unit-");
  t.after(() => removeRunRoot(root));
  const source = join(root, "source");
  for (const dir of ["src", ".zig-cache/o", "zig-out/bin", ".zigars-cache/artifacts"]) mkdirSync(join(source, dir), { recursive: true });
  writeFileSync(join(source, "build.zig"), "// build\n");
  writeFileSync(join(source, "src", "main.zig"), "// main\n");
  writeFileSync(join(source, "zig-out", "bin", "app"), "binary");
  const ws = materializeWorkspace(source, root, "copy");
  assert.equal(readFileSync(join(ws, "src", "main.zig"), "utf8"), "// main\n");
  for (const skipped of [".zig-cache", "zig-out", ".zigars-cache"]) assert.equal(existsSync(join(ws, skipped)), false, `${skipped} was copied`);
});

test("slowBuildScript fills in the sleep duration and rejects bad values", () => {
  const template = readFileSync(SLOW_BUILD_TEMPLATE, "utf8");
  assert.ok(template.includes("SLEEP_SECONDS"));
  const script = slowBuildScript(7);
  assert.ok(script.includes('"sleep", "7"'));
  assert.ok(!script.includes("SLEEP_SECONDS"));
  assert.throws(() => slowBuildScript(0), /positive whole number/);
  assert.throws(() => slowBuildScript(1.5), /positive whole number/);
  assert.throws(() => slowBuildScript(3, "no placeholder"), /no SLEEP_SECONDS placeholder/);
});

test("makeSlowWorkspace replaces build.zig in a fixture copy", (t) => {
  const root = makeRunRoot("zigars-contract-unit-");
  t.after(() => removeRunRoot(root));
  const ws = makeSlowWorkspace(DEFAULT_FIXTURE, root, "slow", 4);
  assert.ok(readFileSync(join(ws, "build.zig"), "utf8").includes('"sleep", "4"'));
  assert.ok(existsSync(join(ws, "src", "root.zig")));
  // The fixture in the repository is untouched.
  assert.ok(!readFileSync(join(DEFAULT_FIXTURE, "build.zig"), "utf8").includes("sleep"));
});

test("seedArtifactRegistry registers an artifact whose sha256 matches its content", (t) => {
  const root = makeRunRoot("zigars-contract-unit-");
  t.after(() => removeRunRoot(root));
  const ws = materializeWorkspace(DEFAULT_FIXTURE, root, "ws");
  const sha = seedArtifactRegistry(ws);
  const lines = readFileSync(join(ws, ".zigars-cache", "artifacts", "registry.jsonl"), "utf8").trim().split("\n");
  assert.equal(lines.length, 1);
  const entry = JSON.parse(lines[0]);
  assert.equal(entry.sha256, sha);
  assert.match(sha, /^[0-9a-f]{64}$/);
  const content = readFileSync(join(ws, entry.path));
  assert.equal(entry.abs_path, join(ws, entry.path));
  assert.equal(entry.bytes, content.length);
  assert.equal(createHash("sha256").update(content).digest("hex"), sha);
  assert.ok(entry.provenance.producer && entry.provenance.artifact_kind && entry.provenance.toolchain);
});
