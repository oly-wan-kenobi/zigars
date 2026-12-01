import * as childProcess from "node:child_process";
import os from "node:os";
import { normalizeZigarsArgs } from "./args";
import { installZigars, type InstallOptions } from "./install";
import { UnsupportedTargetError, resolveHostTarget } from "./targets";
import type { HostTarget } from "./targets";
import packageJson from "../package.json";

export function formatUsage(): string {
  return [
    "Usage: zigars-mcp [zigars arguments...]",
    "",
    "Example:",
    "  zigars-mcp --workspace /absolute/path/to/zig/project",
    "",
    "@zigars/mcp writes diagnostics to stderr only. stdout is reserved for MCP JSON-RPC.",
  ].join("\n");
}

function signalExitCode(signal: NodeJS.Signals | null): number {
  if (!signal) {
    return 1;
  }
  const signalNumber = os.constants.signals[signal];
  return typeof signalNumber === "number" ? 128 + signalNumber : 1;
}

/** Termination signals the launcher relays to the zigars child. */
export const FORWARDED_SIGNALS: readonly NodeJS.Signals[] = Object.freeze(["SIGINT", "SIGTERM", "SIGHUP"]);

type SignalSource = Pick<NodeJS.EventEmitter, "on" | "removeListener">;

// MCP clients usually stop a server by signalling the process they started,
// which is this launcher. Installing a handler also stops Node from exiting on
// the signal, so the launcher stays up until zigars has exited and reports its
// status instead of leaving an orphaned server behind.
function forwardSignals(
  child: childProcess.ChildProcess,
  source: SignalSource,
  platform: NodeJS.Platform | string,
): () => void {
  const handlers = FORWARDED_SIGNALS.map((signal) => {
    const handler = () => {
      if (child.exitCode === null && child.signalCode === null) {
        try {
          // Windows has no POSIX signals: Node rejects SIGHUP there and
          // terminates the process for SIGTERM, so always send SIGTERM.
          child.kill(platform === "win32" ? "SIGTERM" : signal);
        } catch {
          // The child exited between the check and the kill.
        }
      }
    };
    source.on(signal, handler);
    return [signal, handler] as const;
  });
  return () => {
    for (const [signal, handler] of handlers) {
      source.removeListener(signal, handler);
    }
  };
}

function waitForChild(
  child: childProcess.ChildProcess,
  signalSource: SignalSource,
  platform: NodeJS.Platform | string,
): Promise<number> {
  const stopForwarding = forwardSignals(child, signalSource, platform);
  return new Promise<number>((resolve, reject) => {
    child.once("error", reject);
    child.once("exit", (code, signal) => {
      resolve(code ?? signalExitCode(signal));
    });
  }).finally(stopForwarding);
}

type Writable = Pick<NodeJS.WritableStream, "write">;
type SpawnImpl = (
  command: string,
  args: readonly string[],
  options: childProcess.SpawnOptions,
) => childProcess.ChildProcess;

export interface RunOptions extends InstallOptions {
  stderr?: Writable;
  arch?: NodeJS.Architecture | string;
  installZigars?: (target: Readonly<HostTarget>, options: InstallOptions) => Promise<string>;
  spawn?: SpawnImpl;
  stdio?: childProcess.SpawnOptions["stdio"];
  /** Emitter of termination signals to relay to the child; defaults to `process`. */
  signalSource?: SignalSource;
}

export async function run(argv: unknown, options: RunOptions = {}): Promise<number> {
  const stderr = options.stderr ?? process.stderr;
  const args = Array.isArray(argv) ? argv : [];
  const first = args[0];

  if (first === "--help" || first === "-h") {
    stderr.write(`${formatUsage()}\n`);
    return 0;
  }

  if (first === "--version") {
    stderr.write(`${packageJson.version}\n`);
    return 0;
  }

  try {
    const target = resolveHostTarget({
      platform: options.platform,
      arch: options.arch,
    });
    const zigarsArgs = normalizeZigarsArgs(args);
    const executablePath = await (options.installZigars ?? installZigars)(target, {
      version: packageJson.version,
      cacheRoot: options.cacheRoot,
      env: options.env,
      fetch: options.fetch,
      fsPromises: options.fsPromises,
      platform: options.platform,
      spawnSync: options.spawnSync,
      stderr,
      downloadTimeouts: options.downloadTimeouts,
    });
    const child = (options.spawn ?? childProcess.spawn)(executablePath, zigarsArgs, {
      shell: false,
      stdio: options.stdio ?? "inherit",
    });
    return await waitForChild(child, options.signalSource ?? process, target.platform);
  } catch (error) {
    if (error instanceof UnsupportedTargetError) {
      stderr.write(`${error.message}\n`);
      return 1;
    }
    stderr.write(`${error instanceof Error ? error.message : String(error)}\n`);
    return 1;
  }
}

export function main(argv: string[], options?: RunOptions): void {
  run(argv, options).then((code) => {
    process.exitCode = code;
  }, (error) => {
    const stderr = options?.stderr ?? process.stderr;
    stderr.write(`${error.message}\n`);
    process.exitCode = 1;
  });
}
