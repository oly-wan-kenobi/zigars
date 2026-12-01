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

/** Sends one JSON-RPC request over Streamable HTTP and returns the response message. */
export async function postJsonRpc(url, message, { timeoutMs = 5000 } = {}) {
  const response = await fetch(url, {
    method: "POST",
    headers: { "content-type": "application/json", accept: "application/json, text/event-stream" },
    body: JSON.stringify(message),
    signal: AbortSignal.timeout(timeoutMs),
  });
  const text = await response.text();
  if (!response.ok) throw new Error(`HTTP ${response.status}: ${text.slice(0, 200)}`);
  return parseJsonRpcBody(response.headers.get("content-type"), text);
}
