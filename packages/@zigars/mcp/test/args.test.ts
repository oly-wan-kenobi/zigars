import assert from "node:assert/strict";
import test from "node:test";
import { hasTransport, normalizeZigarsArgs } from "../src/args";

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
