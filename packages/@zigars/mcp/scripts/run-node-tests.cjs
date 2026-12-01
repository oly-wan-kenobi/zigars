"use strict";

// Runs the compiled node:test files without shell glob expansion. Windows
// cmd.exe does not expand `dist/test/*.test.js`, and Node 18's `--test` does
// not accept glob patterns, so the file list is built here instead.
const { spawnSync } = require("node:child_process");
const fs = require("node:fs");
const path = require("node:path");

const testDir = path.join(__dirname, "..", "dist", "test");
const files = fs.readdirSync(testDir)
  .filter((name) => name.endsWith(".test.js"))
  .sort()
  .map((name) => path.join(testDir, name));

if (files.length === 0) {
  console.error(`no compiled tests found in ${testDir}; run the build first`);
  process.exit(1);
}

const result = spawnSync(process.execPath, ["--test", ...files], { stdio: "inherit" });
if (result.error) {
  throw result.error;
}
process.exit(result.status ?? 1);
