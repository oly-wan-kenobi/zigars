import assert from "node:assert/strict";
import { test } from "node:test";
import { EXPECTED_SKIPS, GENERIC_SCENARIOS, hasCapability, planScenarios } from "../src/lib/conformance-plan.mjs";

// What zigars advertises over HTTP: its SSE streams carry log lines and
// resource updates, so logging and resources.subscribe are present.
const httpCapabilities = {
  tools: { listChanged: false },
  resources: { listChanged: false, subscribe: true },
  prompts: { listChanged: false },
  logging: {},
  completions: {},
};

test("hasCapability distinguishes present objects from true flags", () => {
  assert.equal(hasCapability(httpCapabilities, "tools"), true);
  assert.equal(hasCapability(httpCapabilities, "completions"), true);
  assert.equal(hasCapability(httpCapabilities, "logging"), true);
  assert.equal(hasCapability(httpCapabilities, "resources.subscribe"), true);
  assert.equal(hasCapability({ resources: { subscribe: false } }, "resources.subscribe"), false);
  assert.equal(hasCapability({}, "resources.subscribe"), false);
  assert.equal(hasCapability({ logging: null }, "logging"), false);
});

test("the zigars HTTP capabilities run every generic scenario and skip none", () => {
  assert.deepEqual(EXPECTED_SKIPS, {});
  const plan = planScenarios(httpCapabilities);
  assert.deepEqual(plan.problems, []);
  assert.deepEqual(plan.run, [...GENERIC_SCENARIOS]);
  assert.deepEqual(plan.skip, []);
});

test("an expected skip whose capability is now advertised runs and is reported as stale", () => {
  const stale = { "logging-set-level": "logging is not advertised over HTTP" };
  const plan = planScenarios(httpCapabilities, GENERIC_SCENARIOS, stale);
  assert.deepEqual(plan.run, [...GENERIC_SCENARIOS]);
  assert.equal(plan.skip.length, 0);
  assert.equal(plan.problems.length, 1);
  assert.match(plan.problems[0], /^logging-set-level: listed in EXPECTED_SKIPS/);
});

test("an expected skip whose capability is absent is skipped with its reason", () => {
  const { logging: _logging, ...withoutLogging } = httpCapabilities;
  const expected = { "logging-set-level": "logging is not advertised" };
  const plan = planScenarios(withoutLogging, GENERIC_SCENARIOS, expected);
  assert.deepEqual(plan.problems, []);
  assert.deepEqual(plan.skip, [{ name: "logging-set-level", reason: "logging is not advertised" }]);
});

test("a capability that disappears unexpectedly is a problem, not a silent skip", () => {
  const { tools: _tools, ...withoutTools } = httpCapabilities;
  const plan = planScenarios(withoutTools);
  assert.ok(!plan.run.includes("tools-list"));
  assert.deepEqual(plan.skip.find((s) => s.name === "tools-list"), { name: "tools-list", reason: "tools is not advertised" });
  assert.equal(plan.problems.length, 1);
  assert.match(plan.problems[0], /^tools-list: the server does not advertise tools/);
});

test("a custom scenario list is planned as given", () => {
  const plan = planScenarios(httpCapabilities, ["ping", "resources-subscribe"]);
  assert.deepEqual(plan.run, ["ping", "resources-subscribe"]);
  assert.deepEqual(plan.skip, []);
});
