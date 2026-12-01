// An MCP stdio transport over a zigars child process. Unlike the SDK's
// StdioClientTransport it keeps the full stderr text and the exit status, and
// it lets a check wait for the server to exit on its own after stdin closes,
// which is when a Debug build reports leaked allocations.
import { spawn } from "node:child_process";
import { ReadBuffer, serializeMessage } from "@modelcontextprotocol/sdk/shared/stdio.js";

/** Every started server that has not exited yet, so a run can always clean up. */
const liveServers = new Set();

/** Kills every server this process started that is still running. */
export function killLiveServers() {
  for (const server of liveServers) {
    try {
      server._child?.kill("SIGKILL");
    } catch {
      // Already exited.
    }
  }
  liveServers.clear();
}

/** Counts DebugAllocator leak reports in a server's stderr. */
export function countLeaks(stderr) {
  return stderr.split("\n").filter((line) => line.includes("leaked")).length;
}

/** Returns the first `limit` stderr lines that report a leak, with their stack lines. */
export function leakExcerpt(stderr, limit = 3, context = 6) {
  const lines = stderr.split("\n");
  const out = [];
  for (let i = 0; i < lines.length && out.length < limit; i++) {
    if (lines[i].includes("leaked")) out.push(lines.slice(i, i + context).join("\n"));
  }
  return out;
}

export class ServerProcess {
  /**
   * @param {object} options
   * @param {string} options.bin zigars executable
   * @param {string[]} options.args server arguments
   * @param {string} [options.cwd]
   */
  constructor({ bin, args, cwd }) {
    this.bin = bin;
    this.args = args;
    this.cwd = cwd;
    this.stderr = "";
    this.exit = null;
    this._readBuffer = new ReadBuffer();
    this._exited = null;
  }

  get pid() {
    return this._child?.pid;
  }

  async start() {
    if (this._child) throw new Error("ServerProcess already started");
    await new Promise((resolve, reject) => {
      const child = spawn(this.bin, this.args, { cwd: this.cwd, env: process.env, stdio: ["pipe", "pipe", "pipe"] });
      this._child = child;
      liveServers.add(this);
      this._exited = new Promise((done) => {
        child.on("exit", (code, signal) => {
          this.exit = { code, signal };
          liveServers.delete(this);
          done(this.exit);
        });
      });
      child.on("close", () => this.onclose?.());
      child.on("error", (error) => {
        reject(error);
        this.onerror?.(error);
      });
      child.on("spawn", resolve);
      child.stdin.on("error", (error) => this.onerror?.(error));
      child.stderr.on("data", (chunk) => {
        this.stderr += chunk.toString();
      });
      child.stdout.on("data", (chunk) => {
        this._readBuffer.append(chunk);
        for (;;) {
          let message;
          try {
            message = this._readBuffer.readMessage();
          } catch (error) {
            this.onerror?.(error);
            continue;
          }
          if (message === null) break;
          this.onmessage?.(message);
        }
      });
    });
  }

  async send(message) {
    const child = this._child;
    if (!child?.stdin || child.stdin.destroyed) throw new Error("zigars stdin is closed");
    const json = serializeMessage(message);
    if (!child.stdin.write(json)) await new Promise((resolve) => child.stdin.once("drain", resolve));
  }

  /**
   * Closes stdin and waits up to `graceMs` for the server to exit by itself,
   * then terminates it. Returns whether it exited on its own and how.
   */
  async shutdown({ graceMs = 10000 } = {}) {
    const child = this._child;
    if (!child) return { exitedOnItsOwn: false, code: null, signal: null };
    if (this.exit) return { exitedOnItsOwn: true, ...this.exit };
    try {
      child.stdin.end();
    } catch {
      // The pipe is already closed; waiting for exit below still applies.
    }
    const timer = (ms) => new Promise((resolve) => setTimeout(resolve, ms).unref());
    let status = await Promise.race([this._exited, timer(graceMs).then(() => null)]);
    if (status) return { exitedOnItsOwn: true, ...status };
    child.kill("SIGTERM");
    status = await Promise.race([this._exited, timer(3000).then(() => null)]);
    if (!status) {
      child.kill("SIGKILL");
      status = await this._exited;
    }
    return { exitedOnItsOwn: false, ...status };
  }

  /** Transport.close: used by Client.close(). */
  async close() {
    await this.shutdown();
  }
}
