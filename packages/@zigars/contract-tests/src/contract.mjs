#!/usr/bin/env node
// MCP SDK contract test for a zigars binary. Drives zigars over stdio with
// the official TypeScript SDK clients and checks:
//   a  initialize + tools/list for the default and full profiles
//   b  every tool with an outputSchema, called with minimal valid arguments
//      (the SDK validates structuredContent against the schema)
//   c  ping and tools/list answered while a slow tool call runs
//   d  cancelling a slow tool call leaves no processes behind (Linux)
//   e  resource reads leak nothing (Debug build: no "leaked" on stderr)
//   f  every resource template, expanded with the SDK UriTemplate, reads
//   g  the SDK v2 client connects in default (2025-11-25) mode, and in
//      dual-era and modern-only mode negotiates 2026-07-28 once the server
//      offers it through server/discover
// Usage: node src/contract.mjs <zigars-binary> [fixture-dir] [options]
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";
import { parseArgs } from "node:util";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { UriTemplate } from "@modelcontextprotocol/sdk/shared/uriTemplate.js";
import { DEFAULT_FIXTURE, PACKAGE_ROOT, makeRunRoot, makeSlowWorkspace, materializeWorkspace, removeRunRoot, seedArtifactRegistry } from "./lib/fixtures.mjs";
import { isAlive, killAll, processesInDirectory } from "./lib/procscan.mjs";
import { Report } from "./lib/report.mjs";
import { compareToBaseline, minimalArguments, outputSchemaVariants, toolsListStats } from "./lib/schema.mjs";
import { ServerProcess, countLeaks, killLiveServers, leakExcerpt } from "./lib/server-process.mjs";

const ALL_CHECKS = ["a", "b", "c", "d", "e", "f", "g"];
const MODERN_VERSION = "2026-07-28";
const LEGACY_VERSION = "2025-11-25";
const pkg = JSON.parse(readFileSync(resolve(PACKAGE_ROOT, "package.json"), "utf8"));
const clientInfo = { name: "zigars-contract-tests", version: pkg.version };

const usage = `Usage: node src/contract.mjs <zigars-binary> [fixture-dir] [options]

  fixture-dir         Zig project copied into a temporary workspace for each
                      check (default: fixtures/project).
  --only a,b,...      Run only these checks (default: ${ALL_CHECKS.join(",")}).
  --slow-tool NAME    Command-backed tool used by checks c and d (default: zig_build).
  --slow-seconds N    How long the slow build sleeps in check c (default: 6).
  --json FILE         Also write the results as JSON.
  --keep              Keep the temporary workspaces.
`;

/** A bad command line: reported without a stack trace. */
class UsageError extends Error {}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const now = () => Date.now();

/** Arguments that start zigars over stdio for `ws`. */
function stdioArgs(ws, extra = []) {
  return ["--transport", "stdio", "--workspace", ws, ...extra];
}

/** Starts zigars and connects an SDK v1 client to it. */
async function connectV1(bin, ws, extra = []) {
  const server = new ServerProcess({ bin, args: stdioArgs(ws, extra) });
  const client = new Client(clientInfo, { capabilities: {} });
  await client.connect(server);
  return { client, server };
}

/** Follows nextCursor so a paginated list is checked whole. */
async function listAll(fetchPage, key) {
  const pages = [];
  let cursor;
  do {
    const page = await fetchPage(cursor ? { cursor } : undefined);
    pages.push(page);
    cursor = page.nextCursor;
  } while (cursor && pages.length < 100);
  return { [key]: pages.flatMap((p) => p[key] ?? []), pages };
}

function loadBaseline() {
  return JSON.parse(readFileSync(resolve(PACKAGE_ROOT, "baseline.json"), "utf8"));
}

// ---------------------------------------------------------------------------
// a: initialize + tools/list for the default and full profiles

async function checkToolsList(ctx, env) {
  const baseline = loadBaseline();
  const names = {};
  for (const [profile, extra] of [["default", []], ["full", ["--profile", "full"]]]) {
    const { client, server } = await connectV1(env.bin, env.workspace, extra);
    try {
      const version = client.getServerVersion();
      const listed = await listAll((params) => client.listTools(params), "tools");
      const stats = toolsListStats({ tools: listed.tools });
      stats.bytes = listed.pages.reduce((n, page) => n + Buffer.byteLength(JSON.stringify(page)), 0);
      names[profile] = new Set(listed.tools.map((t) => t.name));
      // The JSON report keeps the tool names with placeholders, not the full title list.
      const { titleEqualsNameTools: _names, ...summary } = stats;
      ctx.data[profile] = { server: version, ...summary };
      ctx.note(
        `${profile}: ${version?.name} ${version?.version}, ${stats.count} tools, tools/list ${stats.bytes} bytes, ` +
          `${stats.withOutputSchema} with outputSchema, title == name: ${stats.titleEqualsName}, ` +
          `"Tool argument." descriptions: ${stats.placeholderDescriptions} in ${stats.placeholderTools.length} tools`,
      );
      if (stats.count === 0) ctx.fail(`${profile}: tools/list returned no tools`);
      for (const problem of compareToBaseline(stats, baseline.toolsList?.[profile], profile)) ctx.fail(problem);
    } finally {
      await client.close();
      env.recordLeaks(`a/${profile}`, server);
    }
  }
  const missing = [...names.default].filter((n) => !names.full.has(n));
  if (missing.length > 0) ctx.fail(`profiles do not nest: the full profile lacks ${missing.join(", ")}`);
}

// ---------------------------------------------------------------------------
// b: call every outputSchema tool; the SDK validates structuredContent

async function checkOutputSchemas(ctx, env) {
  const { client, server } = await connectV1(env.bin, env.workspace, ["--profile", "full"]);
  try {
    // listTools caches each tool's outputSchema; callTool then validates
    // structuredContent against it and throws on a mismatch.
    const { tools } = await listAll((params) => client.listTools(params), "tools");
    const withSchema = tools.filter((t) => t.outputSchema);
    if (withSchema.length === 0) ctx.fail("no tool in the full profile declares an outputSchema");
    let calls = 0;
    let toolErrors = 0;
    for (const tool of withSchema) {
      for (const variant of outputSchemaVariants(tool)) {
        calls++;
        try {
          const result = await client.callTool({ name: tool.name, arguments: variant.args }, undefined, { timeout: 180000 });
          if (result.isError) toolErrors++;
        } catch (error) {
          ctx.fail(`${variant.label} ${JSON.stringify(variant.args)}: ${String(error?.message ?? error).slice(0, 400)}`);
        }
      }
    }
    ctx.data = { tools: withSchema.length, calls, toolErrors };
    ctx.note(`${withSchema.length} tools with an outputSchema, ${calls} calls, ${toolErrors} returned isError (structuredContent validated either way)`);
  } finally {
    await client.close();
    env.recordLeaks("b", server);
  }
}

// ---------------------------------------------------------------------------
// c: ping and tools/list stay answered while a slow tool call runs

async function checkResponsiveDuringSlowCall(ctx, env) {
  const ws = makeSlowWorkspace(env.fixture, env.root, "slow-responsive", env.slowSeconds);
  const { client, server } = await connectV1(env.bin, ws);
  try {
    const { tools } = await listAll((params) => client.listTools(params), "tools");
    if (!tools.some((t) => t.name === env.slowTool)) return ctx.fail(`${env.slowTool} is not in the default profile; pass --slow-tool`);
    let progress = 0;
    let slowDoneAt = null;
    const started = now();
    const slow = client
      .callTool({ name: env.slowTool, arguments: {} }, undefined, { timeout: 600000, onprogress: () => progress++ })
      .then(
        (result) => ({ result }),
        (error) => ({ error }),
      )
      .finally(() => {
        slowDoneAt = now();
      });
    await sleep(500);

    const pingStart = now();
    await client.ping({ timeout: 10000 });
    const pingAt = now();
    const listStart = now();
    const listed = await client.listTools(undefined, { timeout: 10000 });
    const listAt = now();
    const outcome = await slow;
    const elapsed = slowDoneAt - started;

    ctx.note(`ping answered in ${pingAt - pingStart} ms and tools/list (${listed.tools.length} tools) in ${listAt - listStart} ms while ${env.slowTool} ran`);
    ctx.note(`${env.slowTool} finished after ${(elapsed / 1000).toFixed(1)} s with ${progress} progress notifications`);
    for (const [label, start, end] of [["ping", pingStart, pingAt], ["tools/list", listStart, listAt]]) {
      if (end - start > 5000) ctx.fail(`${label} took ${end - start} ms while ${env.slowTool} ran (limit 5000 ms)`);
      if (end >= slowDoneAt) ctx.fail(`${label} was only answered after ${env.slowTool} finished`);
    }
    if (outcome.error) ctx.fail(`${env.slowTool} failed: ${outcome.error.message}`);
    else if (outcome.result.isError) ctx.fail(`${env.slowTool} returned isError: ${JSON.stringify(outcome.result.content).slice(0, 400)}`);
    if (elapsed < env.slowSeconds * 1000) ctx.fail(`${env.slowTool} finished in ${elapsed} ms, before the ${env.slowSeconds} s sleep could have run`);
    // zigars reports progress about every 2 s during a command-backed call.
    if (elapsed >= 4000 && progress === 0) ctx.fail(`no notifications/progress arrived during a ${(elapsed / 1000).toFixed(1)} s call that sent a progressToken`);
  } finally {
    await client.close();
    env.recordLeaks("c", server);
  }
}

// ---------------------------------------------------------------------------
// d: cancellation leaves no orphaned processes

async function checkCancellation(ctx, env) {
  if (process.platform !== "linux") return ctx.skip("the process scan reads /proc, which only Linux has");
  const ws = makeSlowWorkspace(env.fixture, env.root, "slow-cancel", 600);
  const { client, server } = await connectV1(env.bin, ws);
  const ours = (list) => list.filter((p) => p.pid !== server.pid);
  let survivors = [];
  try {
    const controller = new AbortController();
    const call = client
      .callTool({ name: env.slowTool, arguments: {} }, undefined, { signal: controller.signal, timeout: 900000 })
      .then(
        (result) => ({ result }),
        (error) => ({ error }),
      );
    let before = [];
    const deadline = now() + 180000;
    while (now() < deadline) {
      before = ours(processesInDirectory(ws));
      if (before.some((p) => /(^|\/)sleep\s/.test(`${p.cmdline} `))) break;
      await sleep(100);
    }
    if (!before.some((p) => /(^|\/)sleep\s/.test(`${p.cmdline} `))) ctx.fail("the slow build's sleep step never started");
    ctx.note(`before cancel: ${before.length} processes in the workspace (${before.map((p) => p.cmdline.split(" ")[0].split("/").pop()).join(", ")})`);

    const cancelledAt = now();
    controller.abort("zigars contract test cancellation");
    const outcome = await call;
    if (outcome.result) ctx.fail(`${env.slowTool} completed instead of being cancelled`);

    // Give the server a moment to kill the process group, then look again.
    const until = now() + 5000;
    do {
      await sleep(100);
      const byCwd = ours(processesInDirectory(ws));
      const byPid = before.filter((p) => isAlive(p.pid) && !byCwd.some((q) => q.pid === p.pid));
      survivors = [...byCwd, ...byPid];
    } while (survivors.length > 0 && now() < until);
    if (survivors.length > 0) {
      ctx.fail(`${survivors.length} processes survived the cancellation:\n${survivors.map((p) => `${p.pid} ${p.cmdline.slice(0, 160)}`).join("\n")}`);
    } else {
      ctx.note(`no processes left ${now() - cancelledAt} ms after notifications/cancelled`);
    }

    const pingStart = now();
    try {
      await client.ping({ timeout: 5000 });
      ctx.note(`ping after cancel answered in ${now() - pingStart} ms`);
    } catch (error) {
      ctx.fail(`ping after cancel failed: ${error.message}`);
    }
  } finally {
    killAll(survivors.map((p) => p.pid));
    await client.close();
    env.recordLeaks("d", server);
  }
}

// ---------------------------------------------------------------------------
// e + f: template reads through the SDK UriTemplate, then a leak check over
// every resource read of the session

async function resourcesSession(env) {
  const { client, server } = await connectV1(env.bin, env.workspace);
  const templateValues = { path: "src/main.zig", file: "src/main.zig", sha: env.artifactSha };
  const f = { problems: [], notes: [] };
  const e = { problems: [], notes: [], reads: 0 };
  try {
    const { resourceTemplates } = await listAll((params) => client.listResourceTemplates(params), "resourceTemplates");
    if (resourceTemplates.length === 0) f.problems.push("resources/templates/list returned no templates");
    for (const template of resourceTemplates) {
      const parsed = new UriTemplate(template.uriTemplate);
      const values = {};
      const unknown = parsed.variableNames.filter((v) => templateValues[v] === undefined);
      if (unknown.length > 0) {
        f.problems.push(`${template.uriTemplate}: no fixture value for ${unknown.map((v) => `{${v}}`).join(", ")}; add one to templateValues in src/contract.mjs`);
        continue;
      }
      for (const v of parsed.variableNames) values[v] = templateValues[v];
      const uri = parsed.expand(values);
      const matched = parsed.match(uri);
      if (!matched || parsed.variableNames.some((v) => matched[v] !== values[v])) {
        f.problems.push(`${template.uriTemplate}: the SDK cannot match its own expansion ${uri} back to ${JSON.stringify(values)} (got ${JSON.stringify(matched)})`);
      }
      try {
        const read = await client.readResource({ uri });
        e.reads++;
        const contents = read.contents ?? [];
        if (contents.length === 0 || contents.some((c) => typeof c.text !== "string" && typeof c.blob !== "string")) {
          f.problems.push(`${uri}: resources/read returned no text or blob contents`);
        } else {
          f.notes.push(`${template.uriTemplate} -> ${uri}: ${contents.length} content item(s), ${contents[0].mimeType ?? "no mimeType"}`);
        }
      } catch (error) {
        f.problems.push(`${uri} (from ${template.uriTemplate}): ${error.message}`);
      }
    }

    const { resources } = await listAll((params) => client.listResources(params), "resources");
    for (let round = 0; round < 2; round++) {
      for (const resource of resources) {
        try {
          const read = await client.readResource({ uri: resource.uri });
          e.reads++;
          if ((read.contents ?? []).length === 0) e.problems.push(`${resource.uri}: resources/read returned no contents`);
        } catch (error) {
          e.problems.push(`${resource.uri}: ${error.message}`);
        }
      }
    }
    e.notes.push(`${e.reads} resource reads (${resources.length} static resources twice, ${resourceTemplates.length} templates once)`);
  } finally {
    const status = await server.shutdown({ graceMs: 15000 });
    await client.close();
    env.recordLeaks("e/f", server);
    const leaks = countLeaks(server.stderr);
    if (!status.exitedOnItsOwn) {
      e.problems.push(`zigars did not exit within 15 s after stdin closed (it was killed with ${status.signal}), so a Debug build could not report leaks`);
    } else {
      e.notes.push(`zigars exited with code ${status.code} after stdin closed; ${leaks} "leaked" lines on stderr`);
    }
    if (leaks > 0) e.problems.push(`DebugAllocator reported ${leaks} leaks:\n${leakExcerpt(server.stderr).join("\n---\n")}`);
  }
  return { e, f };
}

// ---------------------------------------------------------------------------
// g: the SDK v2 client connects in each protocol-era mode

/** Sends server/discover as the first message; reports whether 2026-07-28 is offered. */
async function probeDiscover(env) {
  const server = new ServerProcess({ bin: env.bin, args: stdioArgs(env.workspace) });
  await server.start();
  try {
    const response = await new Promise((resolve) => {
      const timer = setTimeout(() => resolve(null), 10000);
      server.onmessage = (message) => {
        if (message.id === "discover-1") {
          clearTimeout(timer);
          resolve(message);
        }
      };
      server
        .send({
          jsonrpc: "2.0",
          id: "discover-1",
          method: "server/discover",
          params: {
            _meta: {
              "io.modelcontextprotocol/protocolVersion": MODERN_VERSION,
              "io.modelcontextprotocol/clientInfo": clientInfo,
              "io.modelcontextprotocol/clientCapabilities": {},
            },
          },
        })
        .catch(() => resolve(null));
    });
    const versions = response?.result?.supportedVersions;
    return {
      modern: Array.isArray(versions) && versions.includes(MODERN_VERSION),
      summary: response ? (response.error ? `error ${response.error.code} ${response.error.message}` : `supportedVersions ${JSON.stringify(versions)}`) : "no response within 10 s",
    };
  } finally {
    await server.shutdown({ graceMs: 5000 });
    env.recordLeaks("g/discover", server);
  }
}

async function checkV2Client(ctx, env) {
  const { Client: ClientV2 } = await import("@modelcontextprotocol/client");
  const { StdioClientTransport } = await import("@modelcontextprotocol/client/stdio");
  const discover = await probeDiscover(env);
  const modes = [
    ["default", undefined],
    ["dual-era", [MODERN_VERSION, LEGACY_VERSION]],
  ];
  if (discover.modern) modes.push(["modern-only", [MODERN_VERSION]]);
  else ctx.note(`modern-only (${MODERN_VERSION}) skipped: server/discover is not implemented (${discover.summary})`);

  for (const [label, versions] of modes) {
    // The SDK negotiates eras only when asked: its default negotiation mode
    // runs the 2025-11-25 handshake without probing server/discover.
    const negotiation = versions ? { supportedProtocolVersions: versions, versionNegotiation: { mode: "auto" } } : {};
    const client = new ClientV2(clientInfo, { capabilities: {}, ...negotiation });
    const transport = new StdioClientTransport({ command: env.bin, args: stdioArgs(env.workspace), stderr: "pipe" });
    // Drain stderr so the server never blocks on a full pipe.
    transport.stderr?.on("data", () => {});
    try {
      await client.connect(transport);
      const era = client.getProtocolEra?.() ?? "unknown era";
      const { tools } = await listAll((params) => client.listTools(params), "tools");
      // 2026-07-28 removed ping; the SDK refuses to send it in that era.
      const ping = era === "modern" ? "no ping (removed in 2026-07-28)" : (await client.ping(), "ping ok");
      const tool = tools.find((t) => t.outputSchema);
      let call = "no outputSchema tool to call";
      if (tool) {
        const result = await client.callTool({ name: tool.name, arguments: minimalArguments(tool.inputSchema) });
        call = `${tool.name} isError=${Boolean(result.isError)}`;
      }
      const version = client.getNegotiatedProtocolVersion?.() ?? "unknown version";
      ctx.note(`${label}: ${era} ${version}, ${tools.length} tools, ${ping}, ${call}`);
      if (tools.length === 0) ctx.fail(`${label}: tools/list returned no tools`);
      // A dual-era or modern-only client must stay modern against a server
      // that offers 2026-07-28; the default client stays on the handshake.
      const wantModern = versions !== undefined && discover.modern;
      if (wantModern && version !== MODERN_VERSION) ctx.fail(`${label}: negotiated ${era} ${version}, expected ${MODERN_VERSION}`);
      if (!versions && era === "modern") ctx.fail(`${label}: the default client negotiated the modern era`);
    } catch (error) {
      ctx.fail(`${label}${versions ? ` ${JSON.stringify(versions)}` : ""}: ${String(error?.message ?? error).slice(0, 400)}`);
    } finally {
      await client.close().catch(() => {});
    }
  }
}

// ---------------------------------------------------------------------------

async function main() {
  const { values, positionals } = parseArgs({
    allowPositionals: true,
    options: {
      only: { type: "string" },
      "slow-tool": { type: "string", default: "zig_build" },
      "slow-seconds": { type: "string", default: "6" },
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
  const only = values.only ? values.only.split(",").map((s) => s.trim()) : ALL_CHECKS;
  const unknown = only.filter((c) => !ALL_CHECKS.includes(c));
  if (unknown.length > 0) throw new UsageError(`unknown checks: ${unknown.join(", ")} (known: ${ALL_CHECKS.join(", ")})`);
  const slowSeconds = Number(values["slow-seconds"]);
  if (!Number.isInteger(slowSeconds) || slowSeconds < 1) throw new UsageError("--slow-seconds needs a positive whole number");

  const root = makeRunRoot();
  const workspace = materializeWorkspace(fixture, root, "project");
  const sessionLeaks = {};
  const env = {
    bin,
    fixture,
    root,
    workspace,
    artifactSha: seedArtifactRegistry(workspace),
    slowTool: values["slow-tool"],
    slowSeconds,
    recordLeaks: (label, server) => {
      sessionLeaks[label] = countLeaks(server.stderr);
    },
  };
  console.log(`zigars contract test: ${bin}`);
  console.log(`workspace: ${workspace}`);

  const report = new Report();
  const want = (id) => only.includes(id);
  try {
    if (want("a")) await report.run("a", "initialize + tools/list (default and full profiles)", (ctx) => checkToolsList(ctx, env));
    if (want("b")) await report.run("b", "outputSchema tools return valid structuredContent", (ctx) => checkOutputSchemas(ctx, env));
    if (want("e") || want("f")) {
      // One server session serves both checks: f's template reads are part
      // of what e's leak check covers.
      let session;
      const asCheck = (part) => async (ctx) => {
        session ??= resourcesSession(env);
        const s = (await session)[part];
        s.notes.forEach((n) => ctx.note(n));
        s.problems.forEach((p) => ctx.fail(p));
      };
      if (want("f")) await report.run("f", "resource templates expanded with the SDK UriTemplate read successfully", asCheck("f"));
      if (want("e")) await report.run("e", "resource reads leak nothing (Debug build)", asCheck("e"));
    }
    if (want("g")) await report.run("g", "SDK v2 client connects in each protocol-era mode", (ctx) => checkV2Client(ctx, env));
    if (want("c")) await report.run("c", "ping and tools/list answered while a slow tool runs", (ctx) => checkResponsiveDuringSlowCall(ctx, env));
    if (want("d")) await report.run("d", "cancellation leaves no orphaned processes", (ctx) => checkCancellation(ctx, env));
  } finally {
    killLiveServers();
    if (!values.keep) removeRunRoot(root);
  }

  const leakyOther = Object.entries(sessionLeaks).filter(([label, n]) => n > 0 && label !== "e/f");
  if (leakyOther.length > 0) console.log(`note: other sessions reported leaks: ${leakyOther.map(([l, n]) => `${l}=${n}`).join(", ")}`);
  console.log(`\n${report.summary()}`);
  if (values.json) {
    writeFileSync(values.json, `${JSON.stringify({ bin, results: report.results, sessionLeaks }, null, 2)}\n`);
  }
  process.exit(report.failed.length > 0 ? 1 : 0);
}

main().catch((error) => {
  killLiveServers();
  // Bad arguments get a one-line message; anything else keeps its stack.
  const usageError = error instanceof UsageError || String(error?.code ?? "").startsWith("ERR_PARSE_ARGS");
  console.error(usageError ? `error: ${error.message}` : (error?.stack ?? error));
  process.exit(2);
});
