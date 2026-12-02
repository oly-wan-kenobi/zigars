import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import test from "node:test";
import { VALUE_TAKING_FLAGS, hasTransport, normalizeZigarsArgs, splitFlag } from "../src/args";

test("adds stdio transport when caller does not provide one", () => {
  assert.deepEqual(
    normalizeZigarsArgs(["--workspace", "/tmp/example"]),
    ["--transport", "stdio", "--workspace", "/tmp/example"],
  );
});

test("preserves explicit transport flag and forwards args unchanged", () => {
  const args = ["--workspace", "/tmp/example", "--transport", "stdio", "--zig", "/opt/zig"];

  assert.equal(hasTransport(args), true);
  assert.deepEqual(normalizeZigarsArgs(args), args);
});

test("does not mistake a value of a value-taking flag for --transport", () => {
  assert.equal(hasTransport(["--workspace", "--transport"]), false);
  assert.equal(hasTransport(["--zig-path", "--transport", "--cache-dir", "/x"]), false);
  assert.equal(hasTransport(["--workspace", "/tmp", "--transport=stdio"]), true);
  assert.equal(hasTransport(["--workspace", "/path", "--transport", "stdio"]), true);
});

test("normalizes to stdio when a path value collides with the transport flag name", () => {
  assert.deepEqual(
    normalizeZigarsArgs(["--workspace", "--transport"]),
    ["--transport", "stdio", "--workspace", "--transport"],
  );
});

test("preserves explicit transport assignment", () => {
  const args = ["--transport=stdio", "--workspace", "/tmp/example"];

  assert.equal(hasTransport(args), true);
  assert.deepEqual(normalizeZigarsArgs(args), args);
});

test("rejects non-string argv values", () => {
  assert.throws(() => normalizeZigarsArgs(["--workspace", 123]), {
    name: "TypeError",
  });
});

test("skips the values of every value-taking server flag", () => {
  for (const flag of VALUE_TAKING_FLAGS) {
    assert.equal(hasTransport([flag, "--transport"]), false, `${flag} value mistaken for --transport`);
    assert.deepEqual(
      normalizeZigarsArgs([flag, "--transport", "--workspace", "/tmp/example"]),
      ["--transport", "stdio", flag, "--transport", "--workspace", "/tmp/example"],
    );
  }
  for (const flag of ["--audit-log", "--audit-log-mode", "--profile", "--backend-path", "--extra-zig-path", "--zlint-path", "--http-token-file"]) {
    assert.equal(VALUE_TAKING_FLAGS.has(flag), true, `${flag} missing from VALUE_TAKING_FLAGS`);
  }
});

test("boolean server flags do not consume the next argument", () => {
  assert.equal(hasTransport(["--inherit-env", "--transport", "http"]), true);
  assert.equal(hasTransport(["--allow-broad-workspace", "--transport", "http"]), true);
  assert.equal(hasTransport(["--http-no-auth", "--transport", "http"]), true);
  assert.equal(VALUE_TAKING_FLAGS.has("--http-no-auth"), false);
});

test("the HTTP token file path is never mistaken for a transport flag", () => {
  assert.equal(hasTransport(["--http-token-file", "--transport"]), false);
  assert.deepEqual(
    normalizeZigarsArgs(["--transport", "http", "--http-token-file", "/run/user/1000/zigars.token"]),
    ["--transport", "http", "--http-token-file", "/run/user/1000/zigars.token"],
  );
});

// Reads the server's usage text so a new value-taking flag in
// src/bootstrap/config.zig cannot silently break transport detection.
// Skipped when the package runs outside a repository checkout.
test("value-taking flags match the zigars server usage text", (t) => {
  const configPath = path.resolve(process.cwd(), "..", "..", "..", "src", "bootstrap", "config.zig");
  if (!fs.existsSync(configPath)) {
    t.skip("src/bootstrap/config.zig is not available outside the repository checkout");
    return;
  }
  const source = fs.readFileSync(configPath, "utf8");
  const usageStart = source.indexOf("\\\\Usage:");
  const usageEnd = source.indexOf("\\\\  zigars cli", usageStart);
  assert.ok(usageStart >= 0 && usageEnd > usageStart, "could not locate the usage block in config.zig");
  const usage = source.slice(usageStart, usageEnd);

  const usageValueFlags = new Set<string>();
  const usageFlags = new Set<string>();
  for (const match of usage.matchAll(/\[(--[a-z0-9-]+)(\s+[^\]]+)?\]/g)) {
    usageFlags.add(match[1]);
    if (match[2] && match[1] !== "--transport") {
      usageValueFlags.add(match[1]);
    }
  }
  assert.deepEqual([...VALUE_TAKING_FLAGS].sort(), [...usageValueFlags].sort());
  // hasTransport mirrors the server's `--name=value` split (splitFlagArg).
  assert.match(source, /pub fn splitFlagArg\(/);

  // Every flag the parser recognizes by literal must appear in the usage text,
  // otherwise the comparison above would miss it.
  for (const match of source.matchAll(/std\.mem\.eql\(u8, arg, "(--[a-z0-9-]+)"\)/g)) {
    if (match[1] === "--help" || match[1] === "--version") {
      continue;
    }
    assert.equal(usageFlags.has(match[1]), true, `${match[1]} is parsed but missing from the usage text`);
  }
});

test("splitFlag splits --name=value at the first equals sign only", () => {
  assert.deepEqual(splitFlag("--backend-path=zvm=/opt/zvm"), { name: "--backend-path", inlineValue: "zvm=/opt/zvm" });
  assert.deepEqual(splitFlag("--workspace="), { name: "--workspace", inlineValue: "" });
  assert.deepEqual(splitFlag("--workspace"), { name: "--workspace" });
  assert.deepEqual(splitFlag("/tmp/a=b"), { name: "/tmp/a=b" });
  assert.deepEqual(splitFlag("-h=1"), { name: "-h=1" });
});

test("an inline --flag=value never consumes the next argument", () => {
  for (const flag of VALUE_TAKING_FLAGS) {
    assert.equal(hasTransport([`${flag}=x`, "--transport", "http"]), true, `${flag}=x consumed the next argument`);
    assert.equal(hasTransport([`${flag}=x`, "--transport=http"]), true);
    assert.equal(hasTransport([`${flag}=--transport`]), false, `${flag}=--transport mistaken for --transport`);
  }
  assert.equal(hasTransport(["--workspace=/tmp/example", "--profile=full"]), false);
  assert.deepEqual(
    normalizeZigarsArgs(["--workspace=/tmp/example", "--profile=full"]),
    ["--transport", "stdio", "--workspace=/tmp/example", "--profile=full"],
  );
  assert.deepEqual(
    normalizeZigarsArgs(["--backend-path=zvm=/opt/zvm", "--transport=stdio", "--workspace=/tmp/example"]),
    ["--backend-path=zvm=/opt/zvm", "--transport=stdio", "--workspace=/tmp/example"],
  );
});

test("both spellings of --transport count as an explicit transport", () => {
  assert.equal(hasTransport(["--transport=http"]), true);
  assert.equal(hasTransport(["--transport", "http"]), true);
  // A bare --transport is still the caller's choice; the server reports the missing value.
  assert.equal(hasTransport(["--transport"]), true);
  assert.equal(hasTransport(["--transports=http"]), false);
});
