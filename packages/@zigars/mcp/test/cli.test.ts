import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import type * as childProcess from "node:child_process";
import { EventEmitter } from "node:events";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import packageJson from "../package.json";
import { FORWARDED_SIGNALS, run, type RunOptions } from "../src/cli";

async function captureRun(argv: string[], options: RunOptions = {}) {
  let stdout = "";
  let stderr = "";
  const originalStdoutWrite = process.stdout.write.bind(process.stdout);
  // Under `node --test` with several files, each file runs in a worker that
  // streams binary-serialized result frames over its stdout, and a frame can
  // land while this run is pending. Those frames are Buffers; the launcher
  // only ever writes text, so only string chunks are attributed to it.
  process.stdout.write = ((chunk: string | Uint8Array, ...rest: unknown[]) => {
    if (typeof chunk !== "string") {
      return (originalStdoutWrite as (...args: unknown[]) => boolean)(chunk, ...rest);
    }
    stdout += chunk;
    return true;
  }) as typeof process.stdout.write;
  try {
    const code = await run(argv, {
      platform: "linux",
      arch: "x64",
      ...options,
      stderr: { write: (chunk: string | Uint8Array) => { stderr += chunk.toString(); return true; } },
    });

    return { code, stdout, stderr };
  } finally {
    process.stdout.write = originalStdoutWrite;
  }
}

function createChild({ code = 0, signal = null }: { code?: number | null; signal?: NodeJS.Signals | null } = {}) {
  const child = new EventEmitter();
  process.nextTick(() => {
    child.emit("exit", code, signal);
  });
  return child as childProcess.ChildProcess;
}

test("spawns installed zigars with normalized args and keeps stdout reserved", async () => {
  let spawnCall: {
    executable: string;
    args: readonly string[];
    spawnOptions: childProcess.SpawnOptions;
  } | undefined;
  const result = await captureRun(["--workspace", "/tmp/example"], {
    installZigars: async (target) => {
      assert.equal(target.archiveName, "zigars-x86_64-linux-musl.tar.gz");
      return "/cache/zigars";
    },
    spawn: (executable, args, spawnOptions) => {
      spawnCall = { executable, args, spawnOptions };
      return createChild({ code: 7 });
    },
    stdio: "pipe",
  });

  assert.equal(result.code, 7);
  assert.equal(result.stdout, "");
  assert.equal(result.stderr, "");
  assert.deepEqual(spawnCall, {
    executable: "/cache/zigars",
    args: ["--transport", "stdio", "--workspace", "/tmp/example"],
    spawnOptions: {
      shell: false,
      stdio: "pipe",
    },
  });
});

test("reports unsupported targets on stderr only", async () => {
  const result = await captureRun(["--workspace", "/tmp/example"], {
    platform: "sunos",
    arch: "x64",
  });

  assert.equal(result.code, 1);
  assert.equal(result.stdout, "");
  assert.match(result.stderr, /Unsupported zigars host target: sunos\/x64/);
});

test("prints help to stderr only", async () => {
  const result = await captureRun(["--help"]);

  assert.equal(result.code, 0);
  assert.equal(result.stdout, "");
  assert.match(result.stderr, /Usage: zigars-mcp/);
});

test("prints version to stderr only", async () => {
  const result = await captureRun(["--version"]);

  assert.equal(result.code, 0);
  assert.equal(result.stdout, "");
  assert.equal(result.stderr, `${packageJson.version}\n`);
});

test("ignores --help and --version when they are not the first argument", async () => {
  const result = await captureRun(["--workspace", "/tmp/example", "--help"], {
    installZigars: async () => "/cache/zigars",
    spawn: () => createChild({ code: 7 }),
    stdio: "pipe",
  });

  // The spawn proceeded (code 7 from the mock child) instead of exiting 0 with
  // help text: that proves --help was ignored when not the first argument. We
  // don't assert on stdout here because captureRun intercepts process.stdout,
  // which under `node --test` also carries the test runner's own IPC frames.
  assert.equal(result.code, 7);
});

test("bin entrypoint runs the CLI wrapper", () => {
  const result = spawnSync(process.execPath, [
    path.join(process.cwd(), "bin", "zigars-mcp.js"),
    "--help",
  ], {
    encoding: "utf8",
  });

  assert.equal(result.status, 0);
  assert.equal(result.stdout, "");
  assert.match(result.stderr, /Usage: zigars-mcp/);
});

// Unlike captureRun, this leaves process.stdout alone: these runs stay pending
// across event-loop turns, and under `node --test` the test runner's own
// result frames travel over the worker's stdout in the meantime.
async function runCapturingStderr(argv: string[], options: RunOptions) {
  let stderr = "";
  const code = await run(argv, {
    platform: "linux",
    arch: "x64",
    ...options,
    stderr: { write: (chunk: string | Uint8Array) => { stderr += chunk.toString(); return true; } },
  });
  return { code, stderr };
}

class FakeChild extends EventEmitter {
  exitCode: number | null = null;
  signalCode: NodeJS.Signals | null = null;
  kills: string[] = [];

  kill(signal: NodeJS.Signals) {
    this.kills.push(signal);
    process.nextTick(() => {
      this.signalCode = signal;
      this.emit("exit", null, signal);
    });
    return true;
  }
}

async function waitForListener(source: EventEmitter, signal: string) {
  for (let i = 0; i < 1000 && source.listenerCount(signal) === 0; i++) {
    await new Promise((resolve) => setImmediate(resolve));
  }
  assert.equal(source.listenerCount(signal), 1, `no ${signal} listener was installed`);
}

for (const signal of FORWARDED_SIGNALS) {
  test(`forwards ${signal} to the zigars child and reports its signal exit`, async () => {
    const signalSource = new EventEmitter();
    const child = new FakeChild();
    const pending = runCapturingStderr(["--workspace", "/tmp/example"], {
      installZigars: async () => "/cache/zigars",
      spawn: () => child as unknown as childProcess.ChildProcess,
      stdio: "pipe",
      signalSource,
    });

    await waitForListener(signalSource, signal);
    signalSource.emit(signal);
    const result = await pending;

    assert.deepEqual(child.kills, [signal]);
    assert.equal(result.code, 128 + (os.constants.signals[signal] ?? 0));
    for (const forwarded of FORWARDED_SIGNALS) {
      assert.equal(signalSource.listenerCount(forwarded), 0, `${forwarded} listener leaked after exit`);
    }
  });
}

test("sends SIGTERM for every forwarded signal on Windows", async () => {
  const signalSource = new EventEmitter();
  const child = new FakeChild();
  const pending = runCapturingStderr(["--workspace", "C:\\project"], {
    platform: "win32",
    arch: "x64",
    installZigars: async (target) => {
      assert.equal(target.executableName, "zigars.exe");
      return "C:\\cache\\zigars.exe";
    },
    spawn: () => child as unknown as childProcess.ChildProcess,
    stdio: "pipe",
    signalSource,
  });

  await waitForListener(signalSource, "SIGHUP");
  signalSource.emit("SIGHUP");
  await pending;

  assert.deepEqual(child.kills, ["SIGTERM"]);
});

test("does not signal a child that already exited and removes listeners", async () => {
  const signalSource = new EventEmitter();
  const child = new FakeChild();
  const pending = runCapturingStderr(["--workspace", "/tmp/example"], {
    installZigars: async () => "/cache/zigars",
    spawn: () => child as unknown as childProcess.ChildProcess,
    stdio: "pipe",
    signalSource,
  });

  await waitForListener(signalSource, "SIGTERM");
  child.exitCode = 0;
  signalSource.emit("SIGTERM");
  child.emit("exit", 0, null);
  const result = await pending;

  assert.equal(result.code, 0);
  assert.deepEqual(child.kills, []);
  assert.equal(signalSource.listenerCount("SIGTERM"), 0);
});

test("removes signal listeners when the child fails to spawn", async () => {
  const signalSource = new EventEmitter();
  const child = new FakeChild();
  const pending = runCapturingStderr(["--workspace", "/tmp/example"], {
    installZigars: async () => "/cache/zigars",
    spawn: () => {
      process.nextTick(() => child.emit("error", new Error("spawn /cache/zigars ENOENT")));
      return child as unknown as childProcess.ChildProcess;
    },
    stdio: "pipe",
    signalSource,
  });

  const result = await pending;

  assert.equal(result.code, 1);
  assert.match(result.stderr, /ENOENT/);
  for (const forwarded of FORWARDED_SIGNALS) {
    assert.equal(signalSource.listenerCount(forwarded), 0);
  }
});
