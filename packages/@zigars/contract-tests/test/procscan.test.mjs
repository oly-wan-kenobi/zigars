import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { test } from "node:test";
import { isAlive, killAll, procState, processesInDirectory } from "../src/lib/procscan.mjs";
import { makeRunRoot, removeRunRoot } from "../src/lib/fixtures.mjs";

test("procState reads the state after a command name with spaces and parentheses", () => {
  assert.equal(procState("4242 (sleep) S 1 4242 4242 0 -1"), "S");
  assert.equal(procState("17 (my (odd) name) Z 1 17"), "Z");
  assert.equal(procState("garbage"), "?");
});

test("processesInDirectory finds a child by its working directory", { skip: process.platform !== "linux" && "needs Linux /proc" }, async (t) => {
  const dir = makeRunRoot("zigars-contract-unit-");
  const child = spawn(process.execPath, ["-e", "setInterval(() => {}, 1000)"], { cwd: dir, stdio: "ignore" });
  t.after(() => {
    killAll([child.pid]);
    removeRunRoot(dir);
  });
  await new Promise((resolve) => child.once("spawn", resolve));
  const found = processesInDirectory(dir);
  assert.deepEqual(found.map((p) => p.pid), [child.pid]);
  assert.ok(found[0].cmdline.includes("setInterval"));
  assert.equal(isAlive(child.pid), true);
  const exited = new Promise((resolve) => child.once("exit", resolve));
  killAll([child.pid]);
  await exited;
  assert.equal(isAlive(child.pid), false);
  assert.deepEqual(processesInDirectory(dir), []);
});
