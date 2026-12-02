import assert from "node:assert/strict";
import { test } from "node:test";
import { freePort, jsonRpcHeaders, parseJsonRpcBody } from "../src/lib/http.mjs";

test("parseJsonRpcBody reads a plain JSON body", () => {
  assert.deepEqual(parseJsonRpcBody("application/json", '{"jsonrpc":"2.0","id":1,"result":{}}'), { jsonrpc: "2.0", id: 1, result: {} });
  assert.deepEqual(parseJsonRpcBody(null, '{"jsonrpc":"2.0","id":2,"error":{"code":-1,"message":"x"}}').error.code, -1);
});

test("parseJsonRpcBody finds the response among SSE events", () => {
  const body = [
    "event: message",
    'data: {"jsonrpc":"2.0","method":"notifications/message","params":{}}',
    "",
    "event: message",
    'data: {"jsonrpc":"2.0","id":1,',
    'data: "result":{"ok":true}}',
    "",
    "",
  ].join("\n");
  assert.deepEqual(parseJsonRpcBody("text/event-stream; charset=utf-8", body), { jsonrpc: "2.0", id: 1, result: { ok: true } });
  assert.throws(() => parseJsonRpcBody("text/event-stream", "event: ping\n\n"), /no JSON-RPC response/);
});

test("freePort returns a usable TCP port", async () => {
  const port = await freePort();
  assert.ok(Number.isInteger(port) && port > 0 && port < 65536);
});

test("jsonRpcHeaders adds the bearer token only when one is given", () => {
  assert.equal(jsonRpcHeaders().authorization, undefined);
  assert.equal(jsonRpcHeaders("").authorization, undefined);
  assert.equal(jsonRpcHeaders("abc").authorization, "Bearer abc");
  assert.equal(jsonRpcHeaders("abc")["content-type"], "application/json");
});
