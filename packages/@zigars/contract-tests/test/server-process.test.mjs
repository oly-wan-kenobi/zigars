import assert from "node:assert/strict";
import { test } from "node:test";
import { ServerProcess, countLeaks, killLiveServers, leakExcerpt } from "../src/lib/server-process.mjs";

// A stand-in stdio server: answers each request line with its id, writes a
// line to stderr, and exits when stdin closes (unless told to ignore EOF).
const echoServer = `
const rl = require("node:readline").createInterface({ input: process.stdin });
process.stderr.write("fake server started\\n");
rl.on("line", (line) => {
  const msg = JSON.parse(line);
  process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id: msg.id, result: { echo: msg.method } }) + "\\n");
});
rl.on("close", () => { if (!process.argv.includes("stay")) process.exit(3); });
setInterval(() => {}, 1000);
`;

test("countLeaks and leakExcerpt read DebugAllocator reports", () => {
  const stderr = ["info: start", "error(DebugAllocator): memory address 0x1 leaked: ", "  frame a", "  frame b", "error(gpa): memory address 0x2 leaked: ", "  frame c"].join("\n");
  assert.equal(countLeaks(stderr), 2);
  assert.equal(countLeaks("all good\n"), 0);
  const excerpt = leakExcerpt(stderr, 1, 3);
  assert.equal(excerpt.length, 1);
  assert.equal(excerpt[0], "error(DebugAllocator): memory address 0x1 leaked: \n  frame a\n  frame b");
});

test("ServerProcess exchanges messages, keeps stderr, and sees a clean exit", async () => {
  const server = new ServerProcess({ bin: process.execPath, args: ["-e", echoServer] });
  const received = [];
  server.onmessage = (message) => received.push(message);
  await server.start();
  await server.send({ jsonrpc: "2.0", id: 7, method: "ping" });
  for (let i = 0; i < 100 && received.length === 0; i++) await new Promise((r) => setTimeout(r, 20));
  assert.deepEqual(received, [{ jsonrpc: "2.0", id: 7, result: { echo: "ping" } }]);
  const status = await server.shutdown({ graceMs: 5000 });
  assert.deepEqual(status, { exitedOnItsOwn: true, code: 3, signal: null });
  assert.match(server.stderr, /fake server started/);
  await assert.rejects(server.send({ jsonrpc: "2.0", id: 8, method: "ping" }), /stdin is closed/);
});

test("ServerProcess terminates a server that ignores end of input", async () => {
  const server = new ServerProcess({ bin: process.execPath, args: ["-e", echoServer, "stay"] });
  await server.start();
  const status = await server.shutdown({ graceMs: 300 });
  assert.equal(status.exitedOnItsOwn, false);
  assert.equal(status.signal, "SIGTERM");
});

test("killLiveServers stops servers that were never shut down", async () => {
  const server = new ServerProcess({ bin: process.execPath, args: ["-e", echoServer, "stay"] });
  await server.start();
  const exited = new Promise((resolve) => server._child.once("exit", (code, signal) => resolve(signal)));
  killLiveServers();
  assert.equal(await exited, "SIGKILL");
});

test("ServerProcess.start rejects when the binary does not exist", async () => {
  const server = new ServerProcess({ bin: "/nonexistent/zigars", args: [] });
  server.onerror = () => {};
  await assert.rejects(server.start(), /ENOENT/);
});
