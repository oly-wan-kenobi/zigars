// Every zigars server flag that consumes the next argv entry as its value
// (src/bootstrap/config.zig). `--transport` is handled by hasTransport. Keep
// this list in sync with the server's usage text; test/args.test.ts compares
// it against src/bootstrap/config.zig when the repository checkout is present.
export const VALUE_TAKING_FLAGS: ReadonlySet<string> = new Set([
  "--workspace",
  "--cache-dir",
  "--zig-path",
  "--zls-path",
  "--zls-timeout-ms",
  "--zlint-path",
  "--zwanzig-path",
  "--zflame-path",
  "--diff-folded-path",
  "--host",
  "--port",
  "--http-token-file",
  "--timeout-ms",
  "--audit-log",
  "--audit-log-mode",
  "--profile",
  "--backend-path",
  "--extra-zig-path",
]);

export function hasTransport(args: string[]): boolean {
  for (let i = 0; i < args.length; i++) {
    const arg = args[i];
    if (VALUE_TAKING_FLAGS.has(arg)) {
      i++;
      continue;
    }
    if (arg === "--transport" || arg.startsWith("--transport=")) {
      return true;
    }
  }
  return false;
}

export function normalizeZigarsArgs(args: unknown): string[] {
  if (!Array.isArray(args)) {
    throw new TypeError("args must be an array");
  }
  for (const arg of args) {
    if (typeof arg !== "string") {
      throw new TypeError("args must contain only strings");
    }
  }

  if (hasTransport(args)) {
    return [...args];
  }
  return ["--transport", "stdio", ...args];
}
