// Minimal Streamable HTTP client helpers for readiness and capability probes.
import { createServer } from "node:net";

/** Parses a JSON-RPC response body sent as JSON or as an SSE stream. */
export function parseJsonRpcBody(contentType, text) {
  if ((contentType ?? "").includes("text/event-stream")) {
    for (const event of text.split(/\r?\n\r?\n/)) {
      const data = event
        .split(/\r?\n/)
        .filter((line) => line.startsWith("data:"))
        .map((line) => line.slice(5).trimStart())
        .join("\n");
      if (!data) continue;
      const message = JSON.parse(data);
      if (message && ("result" in message || "error" in message)) return message;
    }
    throw new Error("SSE body carried no JSON-RPC response");
  }
  return JSON.parse(text);
}

/** Asks the OS for a free loopback TCP port. */
export function freePort() {
  return new Promise((resolve, reject) => {
    const server = createServer();
    server.unref();
    server.on("error", reject);
    server.listen(0, "127.0.0.1", () => {
      const { port } = server.address();
      server.close(() => resolve(port));
    });
  });
}

/** Request headers for a JSON-RPC POST, with `Authorization: Bearer <token>` when a token is given. */
export function jsonRpcHeaders(token) {
  const headers = { "content-type": "application/json", accept: "application/json, text/event-stream" };
  if (token) headers.authorization = `Bearer ${token}`;
  return headers;
}

/** POSTs one JSON-RPC message and returns the raw reply: status, headers, and body text. */
export async function postJsonRpcRaw(url, message, { timeoutMs = 5000, token, headers = {} } = {}) {
  const response = await fetch(url, {
    method: "POST",
    headers: { ...jsonRpcHeaders(token), ...headers },
    body: JSON.stringify(message),
    signal: AbortSignal.timeout(timeoutMs),
  });
  return { status: response.status, headers: response.headers, text: await response.text() };
}

/** Sends one JSON-RPC request over Streamable HTTP and returns the response message. */
export async function postJsonRpc(url, message, { timeoutMs = 5000, token } = {}) {
  const response = await postJsonRpcRaw(url, message, { timeoutMs, token });
  if (response.status < 200 || response.status > 299) throw new Error(`HTTP ${response.status}: ${response.text.slice(0, 200)}`);
  return parseJsonRpcBody(response.headers.get("content-type"), response.text);
}
