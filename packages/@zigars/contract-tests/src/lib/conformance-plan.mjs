// Which official conformance scenarios apply to a zigars HTTP server, based
// on the capabilities it advertises in its initialize result.

/** The generic server scenarios of @modelcontextprotocol/conformance that need no reference-server fixtures. */
export const GENERIC_SCENARIOS = Object.freeze([
  "server-initialize",
  "ping",
  "logging-set-level",
  "completion-complete",
  "tools-list",
  "resources-list",
  "resources-subscribe",
  "resources-unsubscribe",
  "prompts-list",
  "dns-rebinding-protection",
]);

/** The server capability each scenario exercises. Scenarios not listed always apply. */
export const SCENARIO_CAPABILITY = Object.freeze({
  "logging-set-level": "logging",
  "completion-complete": "completions",
  "tools-list": "tools",
  "resources-list": "resources",
  "resources-subscribe": "resources.subscribe",
  "resources-unsubscribe": "resources.subscribe",
  "prompts-list": "prompts",
});

const NO_SSE = "the zigars HTTP transport answers each POST with a single JSON body and has no SSE stream";

/**
 * Scenarios whose capability zigars deliberately does not advertise over
 * HTTP, with the reason. A scenario is skipped only when its capability is
 * absent AND it is listed here; any other absence fails the run.
 */
export const EXPECTED_SKIPS = Object.freeze({
  "logging-set-level": `logging is advertised only over stdio: ${NO_SSE} to carry notifications/message`,
  "resources-subscribe": `resources.subscribe is advertised only over stdio: ${NO_SSE} to deliver notifications/resources/updated`,
  "resources-unsubscribe": `resources.subscribe is advertised only over stdio: ${NO_SSE} to deliver notifications/resources/updated`,
});

/**
 * Whether `capabilities` advertises the dotted capability `path`. A
 * top-level capability counts when its object is present; a nested flag such
 * as `resources.subscribe` must be `true`.
 */
export function hasCapability(capabilities, path) {
  const parts = path.split(".");
  let node = capabilities;
  for (const part of parts) {
    if (node === null || typeof node !== "object" || !(part in node)) return false;
    node = node[part];
  }
  if (parts.length > 1) return node === true;
  return node !== null && node !== undefined && node !== false;
}

/** Splits `scenarios` into ones to run and ones to skip, and reports surprises. */
export function planScenarios(capabilities, scenarios = GENERIC_SCENARIOS, expectedSkips = EXPECTED_SKIPS) {
  const run = [];
  const skip = [];
  const problems = [];
  for (const name of scenarios) {
    const capability = SCENARIO_CAPABILITY[name];
    if (!capability || hasCapability(capabilities, capability)) {
      run.push(name);
      if (expectedSkips[name]) {
        problems.push(`${name}: listed in EXPECTED_SKIPS, but the server now advertises ${capability}; remove the entry from src/lib/conformance-plan.mjs so the scenario keeps running`);
      }
    } else if (expectedSkips[name]) {
      skip.push({ name, reason: expectedSkips[name] });
    } else {
      skip.push({ name, reason: `${capability} is not advertised` });
      problems.push(`${name}: the server does not advertise ${capability}, which this scenario needs; restore the capability or add an EXPECTED_SKIPS entry that explains why it is absent`);
    }
  }
  return { run, skip, problems };
}
