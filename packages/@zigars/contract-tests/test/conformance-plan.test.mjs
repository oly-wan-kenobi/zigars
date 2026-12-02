import assert from "node:assert/strict";
import { test } from "node:test";
import { EXPECTED_SKIPS, GENERIC_SCENARIOS, hasCapability, planScenarios } from "../src/lib/conformance-plan.mjs";

// What zigars advertises over HTTP: no logging and no resources.subscribe.
const httpCapabilities = {
  tools: { listChanged: false },
  resources: { listChanged: false, subscribe: false },
  prompts: { listChanged: false },
  completions: {},
};

test("hasCapability distinguishes present objects from true flags", () => {
  assert.equal(hasCapability(httpCapabilities, "tools"), true);
  assert.equal(hasCapability(httpCapabilities, "completions"), true);
  assert.equal(hasCapability(httpCapabilities, "logging"), false);
  assert.equal(hasCapability(httpCapabilities, "resources.subscribe"), false);
  assert.equal(hasCapability({ resources: { subscribe: true } }, "resources.subscribe"), true);
  assert.equal(hasCapability({}, "resources.subscribe"), false);
  assert.equal(hasCapability({ logging: null }, "logging"), false);
});

test("the zigars HTTP capabilities run seven scenarios and skip the three expected ones", () => {
  const plan = planScenarios(httpCapabilities);
  assert.deepEqual(plan.problems, []);
  assert.deepEqual(plan.run, ["server-initialize", "ping", "completion-complete", "tools-list", "resources-list", "prompts-list", "dns-rebinding-protection"]);
  assert.deepEqual(
    plan.skip.map((s) => s.name),
    ["logging-set-level", "resources-subscribe", "resources-unsubscribe"],
  );
  for (const s of plan.skip) assert.equal(s.reason, EXPECTED_SKIPS[s.name]);
});

test("an expected skip whose capability is now advertised runs and is reported as stale", () => {
  const plan = planScenarios({ ...httpCapabilities, logging: {}, resources: { subscribe: true } });
  assert.deepEqual(plan.run, [...GENERIC_SCENARIOS]);
  assert.equal(plan.skip.length, 0);
  assert.equal(plan.problems.length, 3);
  assert.match(plan.problems[0], /^logging-set-level: listed in EXPECTED_SKIPS/);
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
  assert.deepEqual(plan.run, ["ping"]);
  assert.deepEqual(plan.skip.map((s) => s.name), ["resources-subscribe"]);
});
