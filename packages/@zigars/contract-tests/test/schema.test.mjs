import assert from "node:assert/strict";
import { test } from "node:test";
import {
  PLACEHOLDER_DESCRIPTION,
  compareToBaseline,
  countPlaceholderDescriptions,
  matchesSchemaType,
  minimalArguments,
  outputSchemaVariants,
  toolsListStats,
} from "../src/lib/schema.mjs";

test("countPlaceholderDescriptions finds nested placeholders and ignores instance data", () => {
  const schema = {
    type: "object",
    properties: {
      a: { type: "string", description: PLACEHOLDER_DESCRIPTION },
      b: { type: "array", items: { type: "object", properties: { c: { type: "integer", description: PLACEHOLDER_DESCRIPTION } } } },
      d: { anyOf: [{ type: "string", description: PLACEHOLDER_DESCRIPTION }, { type: "null" }] },
      e: { type: "object", description: "Real text.", default: { description: PLACEHOLDER_DESCRIPTION } },
      f: { enum: [{ description: PLACEHOLDER_DESCRIPTION }] },
    },
  };
  assert.equal(countPlaceholderDescriptions(schema), 3);
  assert.equal(countPlaceholderDescriptions(undefined), 0);
});

test("toolsListStats reports counts, bytes, and naming problems", () => {
  const list = {
    tools: [
      { name: "zig_a", title: "zig_a", inputSchema: { type: "object", properties: { x: { type: "string", description: PLACEHOLDER_DESCRIPTION } } } },
      { name: "zig_b", title: "Build B", inputSchema: { type: "object" }, outputSchema: { type: "object" } },
    ],
  };
  const stats = toolsListStats(list);
  assert.equal(stats.count, 2);
  assert.equal(stats.bytes, Buffer.byteLength(JSON.stringify(list)));
  assert.equal(stats.withOutputSchema, 1);
  assert.equal(stats.titleEqualsName, 1);
  assert.deepEqual(stats.titleEqualsNameTools, ["zig_a"]);
  assert.equal(stats.placeholderDescriptions, 1);
  assert.deepEqual(stats.placeholderTools, ["zig_a"]);
});

test("matchesSchemaType honors type lists and enums", () => {
  assert.equal(matchesSchemaType("x", { type: "string" }), true);
  assert.equal(matchesSchemaType(1.5, { type: "integer" }), false);
  assert.equal(matchesSchemaType(null, { type: ["string", "null"] }), true);
  assert.equal(matchesSchemaType("json", { type: "string", enum: ["text", "json"] }), true);
  assert.equal(matchesSchemaType("yaml", { type: "string", enum: ["text", "json"] }), false);
  assert.equal(matchesSchemaType([], { type: "object" }), false);
  assert.equal(matchesSchemaType({ any: 1 }, {}), true);
});

test("minimalArguments fills only required properties with valid values", () => {
  const schema = {
    type: "object",
    properties: {
      path: { type: "string" },
      edits: { type: "array", items: { type: "object" } },
      mode: { type: "string", enum: ["compact", "standard"] },
      limit: { type: "integer", minimum: 3 },
      strict: { type: "boolean" },
      tags: { type: "array", items: { type: "string" }, minItems: 2 },
      options: { type: "object", properties: { level: { type: "integer", exclusiveMinimum: 0 } }, required: ["level"] },
      name: { type: ["string", "null"], minLength: 3 },
      withDefault: { type: "string", default: "kept" },
      optional: { type: "string" },
    },
    required: ["path", "edits", "mode", "limit", "strict", "tags", "options", "name", "withDefault"],
  };
  assert.deepEqual(minimalArguments(schema, { path: "src/main.zig", edits: "[]" }), {
    path: "src/main.zig",
    // The preferred string does not fit an array schema, so a generic value is used.
    edits: [],
    mode: "compact",
    limit: 3,
    strict: false,
    tags: ["x", "x"],
    options: { level: 1 },
    name: "xxx",
    withDefault: "kept",
  });
  assert.deepEqual(minimalArguments({ type: "object" }), {});
  assert.deepEqual(minimalArguments(undefined), {});
});

test("outputSchemaVariants adds an output_format=json call only when the tool accepts it", () => {
  const plain = { name: "t", inputSchema: { type: "object", properties: {} } };
  assert.deepEqual(outputSchemaVariants(plain), [{ label: "t", args: {} }]);
  const json = { name: "g", inputSchema: { type: "object", properties: { output_format: { type: "string", enum: ["text", "json"] } } } };
  assert.deepEqual(outputSchemaVariants(json).map((v) => v.args), [{}, { output_format: "json" }]);
  const noJson = { name: "h", inputSchema: { type: "object", properties: { output_format: { type: "string", enum: ["text", "dot"] } } } };
  assert.equal(outputSchemaVariants(noJson).length, 1);
});

test("compareToBaseline flags regressions and stale allowances", () => {
  const stats = { titleEqualsName: 2, placeholderDescriptions: 0 };
  assert.deepEqual(compareToBaseline(stats, { titleEqualsName: 2, placeholderDescriptions: 0 }, "full"), []);
  const up = compareToBaseline(stats, { titleEqualsName: 1, placeholderDescriptions: 0 }, "full");
  assert.equal(up.length, 1);
  assert.match(up[0], /titleEqualsName is 2, above the allowed 1/);
  const stale = compareToBaseline(stats, { titleEqualsName: 5, placeholderDescriptions: 0 }, "default");
  assert.equal(stale.length, 1);
  assert.match(stale[0], /lower toolsList\.default\.titleEqualsName in baseline\.json to 2/);
  // A missing allowance means none are allowed.
  assert.equal(compareToBaseline(stats, undefined, "full").length, 1);
});
