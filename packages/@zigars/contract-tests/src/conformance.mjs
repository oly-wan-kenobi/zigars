#!/usr/bin/env node
// Runs the generic server scenarios of the official MCP conformance suite
// (@modelcontextprotocol/conformance, pinned in package-lock.json) back to
// back against ONE zigars HTTP server. Scenarios whose capability zigars
// deliberately does not advertise over HTTP are skipped with their reason;
// see src/lib/conformance-plan.mjs.
//
// zigars requires `Authorization: Bearer <token>` on every HTTP request by
// default, but the conformance CLI has no option to send a header, so the
// scenario server runs with --http-no-auth. Before the scenarios, a second
// server started with --http-token-file checks the bearer gate itself
// (zigars-bearer-auth): 401 with WWW-Authenticate without the token or with a
// wrong one, 200 with it.
// Usage: node src/conformance.mjs <zigars-binary> [fixture-dir] [options]
import { spawn } from "node:child_process";
import { randomBytes } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { parseArgs } from "node:util";
import { GENERIC_SCENARIOS, planScenarios } from "./lib/conformance-plan.mjs";
import { DEFAULT_FIXTURE, PACKAGE_ROOT, makeRunRoot, materializeWorkspace, removeRunRoot } from "./lib/fixtures.mjs";
import { freePort, postJsonRpc, postJsonRpcRaw } from "./lib/http.mjs";

const pkg = JSON.parse(readFileSync(join(PACKAGE_ROOT, "package.json"), "utf8"));
const CONFORMANCE_CLI = join(PACKAGE_ROOT, "node_modules", "@modelcontextprotocol", "conformance", "dist", "index.js");
const SCENARIO_TIMEOUT_MS = 180000;

const usage = `Usage: node src/conformance.mjs <zigars-binary> [fixture-dir] [options]

  fixture-dir         Zig project copied into the server's temporary workspace
                      (default: fixtures/project).
  --port N            Port for the zigars HTTP server (default: a free port);
                      the bearer-gate check then uses port N+1.
  --scenario a,b,...  Scenarios to consider (default: ${GENERIC_SCENARIOS.join(",")}).
  --json FILE         Also write the results as JSON.
  --keep              Keep the temporary workspace and conformance results.
`;

/** A bad command line: reported without a stack trace. */
class UsageError extends Error {}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function startServer(bin, port, workspace, authArgs) {
  const child = spawn(bin, ["--transport", "http", "--port", String(port), "--workspace", workspace, ...authArgs], { stdio: ["ignore", "pipe", "pipe"] });
  const state = { child, output: "", exit: null };
  const keep = (chunk) => {
    state.output = (state.output + chunk.toString()).slice(-200000);
  };
  child.stdout.on("data", keep);
  child.stderr.on("data", keep);
  state.exited = new Promise((done) => {
    child.on("exit", (code, signal) => {
      state.exit = { code, signal };
      done(state.exit);
    });
  });
  child.on("error", (error) => {
    state.exit = { code: null, signal: null, error: error.message };
  });
  return state;
}

async function stopServer(state) {
  if (state.exit) return state.exit;
  state.child.kill("SIGTERM");
  const status = await Promise.race([state.exited, sleep(5000).then(() => null)]);
  if (status) return status;
  state.child.kill("SIGKILL");
  return state.exited;
}

const initializeRequest = () => ({
  jsonrpc: "2.0",
  id: 1,
  method: "initialize",
  params: { protocolVersion: "2025-11-25", capabilities: {}, clientInfo: { name: "zigars-conformance-runner", version: pkg.version } },
});

/** Polls with initialize until the server answers; returns its InitializeResult. */
async function waitForInitialize(url, state, { token, timeoutMs = 30000 } = {}) {
  const deadline = Date.now() + timeoutMs;
  let lastError;
  while (Date.now() < deadline) {
    if (state.exit) throw new Error(`zigars exited before it answered (${JSON.stringify(state.exit)})`);
    try {
      const response = await postJsonRpc(url, initializeRequest(), { token });
      if (response.error) throw new Error(`initialize failed: ${JSON.stringify(response.error)}`);
      return response.result;
    } catch (error) {
      lastError = error;
      await sleep(200);
    }
  }
  throw new Error(`zigars did not answer initialize within ${timeoutMs / 1000} s: ${lastError?.message}`);
}

/**
 * Checks the bearer-token gate that the scenario server runs without: a
 * server started with --http-token-file must answer 401 with
 * `WWW-Authenticate: Bearer realm="zigars"` without the token, add
 * `error="invalid_token"` for a wrong one, and serve the right one.
 */
async function checkBearerGate(bin, workspace, root, port) {
  const started = Date.now();
  const token = randomBytes(32).toString("hex");
  const tokenFile = join(root, "http-bearer.token");
  writeFileSync(tokenFile, `${token}\n`, { mode: 0o600 });
  const url = `http://127.0.0.1:${port}/mcp`;
  const server = startServer(bin, port, workspace, ["--http-token-file", tokenFile]);
  const problems = [];
  try {
    await waitForInitialize(url, server, { token });
    const missing = await postJsonRpcRaw(url, initializeRequest());
    if (missing.status !== 401 || missing.headers.get("www-authenticate") !== 'Bearer realm="zigars"') {
      problems.push(`no token: expected 401 with WWW-Authenticate: Bearer realm="zigars", got ${missing.status} ${missing.headers.get("www-authenticate")}`);
    }
    const wrong = await postJsonRpcRaw(url, initializeRequest(), { token: "0".repeat(64) });
    if (wrong.status !== 401 || !(wrong.headers.get("www-authenticate") ?? "").includes('error="invalid_token"')) {
      problems.push(`wrong token: expected 401 with error="invalid_token", got ${wrong.status} ${wrong.headers.get("www-authenticate")}`);
    }
    const right = await postJsonRpcRaw(url, initializeRequest(), { token });
    if (right.status !== 200) problems.push(`right token: expected 200, got ${right.status}`);
  } catch (error) {
    problems.push(error.message);
  } finally {
    await stopServer(server);
  }
  if (problems.length > 0) console.log(`zigars server output (tail):\n${server.output.slice(-4000)}`);
  return { name: "zigars-bearer-auth", passed: problems.length === 0, seconds: (Date.now() - started) / 1000, ...(problems.length > 0 ? { error: problems.join("; ") } : {}) };
}

function runScenario(url, name, cwd) {
  return new Promise((resolve) => {
    const started = Date.now();
    const child = spawn(process.execPath, [CONFORMANCE_CLI, "server", "--url", url, "--scenario", name], { cwd, stdio: ["ignore", "pipe", "pipe"] });
    child.stdout.on("data", (chunk) => process.stdout.write(chunk));
    child.stderr.on("data", (chunk) => process.stdout.write(chunk));
    const timer = setTimeout(() => child.kill("SIGKILL"), SCENARIO_TIMEOUT_MS);
    child.on("exit", (code, signal) => {
      clearTimeout(timer);
      resolve({ name, passed: code === 0, code, signal, seconds: (Date.now() - started) / 1000 });
    });
  });
}

async function main() {
  const { values, positionals } = parseArgs({
    allowPositionals: true,
    options: {
      port: { type: "string" },
      scenario: { type: "string" },
      json: { type: "string" },
      keep: { type: "boolean", default: false },
      help: { type: "boolean", short: "h", default: false },
    },
  });
  if (values.help || positionals.length < 1 || positionals.length > 2) {
    process.stderr.write(usage);
    process.exit(values.help ? 0 : 2);
  }
  const bin = resolve(positionals[0]);
  const fixture = resolve(positionals[1] ?? DEFAULT_FIXTURE);
  if (!existsSync(bin)) throw new UsageError(`zigars binary not found: ${bin}`);
  if (!existsSync(fixture)) throw new UsageError(`fixture directory not found: ${fixture}`);
  if (!existsSync(CONFORMANCE_CLI)) throw new UsageError(`conformance CLI not found at ${CONFORMANCE_CLI}; run npm ci in ${PACKAGE_ROOT}`);
  const scenarios = values.scenario ? values.scenario.split(",").map((s) => s.trim()) : [...GENERIC_SCENARIOS];
  const port = values.port ? Number(values.port) : await freePort();
  if (!Number.isInteger(port) || port < 1 || port > 65534) throw new UsageError(`--port needs a TCP port number below 65535, got ${values.port}`);
  const gatePort = values.port ? port + 1 : await freePort();

  const root = makeRunRoot("zigars-conformance-");
  const workspace = materializeWorkspace(fixture, root, "project");
  const resultsDir = join(root, "results");
  mkdirSync(resultsDir, { recursive: true });
  const url = `http://127.0.0.1:${port}/mcp`;
  console.log(`zigars conformance run: ${bin}`);
  console.log(`server: ${url} (workspace ${workspace})`);

  const results = [];
  console.log("\n=== zigars-bearer-auth");
  results.push(await checkBearerGate(bin, workspace, root, gatePort));

  // The conformance CLI cannot send an Authorization header, so the scenario
  // server runs without the bearer-token check.
  const server = startServer(bin, port, workspace, ["--http-no-auth"]);
  let plan = { run: [], skip: [], problems: [] };
  let fatal = null;
  try {
    const init = await waitForInitialize(url, server);
    console.log(`initialize: ${init.serverInfo?.name} ${init.serverInfo?.version}, protocol ${init.protocolVersion}, capabilities ${JSON.stringify(init.capabilities)}`);
    plan = planScenarios(init.capabilities ?? {}, scenarios);
    for (const { name, reason } of plan.skip) console.log(`skip ${name}: ${reason}`);
    for (const name of plan.run) {
      if (server.exit) {
        results.push({ name, passed: false, error: `zigars exited before this scenario (${JSON.stringify(server.exit)})` });
        continue;
      }
      console.log(`\n=== ${name}`);
      results.push(await runScenario(url, name, resultsDir));
    }
  } catch (error) {
    fatal = error;
  } finally {
    // The one server must survive every scenario; an early exit is a failure.
    if (server.exit && !fatal) fatal = new Error(`zigars exited during the run (${JSON.stringify(server.exit)})`);
    await stopServer(server);
    if (fatal || results.some((r) => !r.passed)) {
      console.log(`\nzigars server output (tail):\n${server.output.slice(-4000)}`);
    }
    if (!values.keep) removeRunRoot(root);
    else console.log(`kept ${root}`);
  }

  console.log("\nconformance summary:");
  for (const r of results) console.log(`  ${r.passed ? "PASS" : "FAIL"} ${r.name}${r.seconds !== undefined ? ` (${r.seconds.toFixed(1)} s)` : ""}${r.error ? `: ${r.error}` : ""}`);
  for (const s of plan.skip) console.log(`  SKIP ${s.name}: ${s.reason}`);
  for (const p of plan.problems) console.log(`  PROBLEM ${p}`);
  if (fatal) console.log(`  ERROR ${fatal.message}`);
  if (values.json) writeFileSync(values.json, `${JSON.stringify({ bin, url, results, skipped: plan.skip, problems: plan.problems, error: fatal?.message ?? null }, null, 2)}\n`);
  const failed = fatal !== null || plan.problems.length > 0 || results.some((r) => !r.passed);
  process.exit(failed ? 1 : 0);
}

main().catch((error) => {
  // Bad arguments get a one-line message; anything else keeps its stack.
  const usageError = error instanceof UsageError || String(error?.code ?? "").startsWith("ERR_PARSE_ARGS");
  console.error(usageError ? `error: ${error.message}` : (error?.stack ?? error));
  process.exit(2);
});
