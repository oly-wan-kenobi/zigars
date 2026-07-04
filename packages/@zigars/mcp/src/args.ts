const VALUE_TAKING_FLAGS: ReadonlySet<string> = new Set([
  "--workspace",
  "--cache-dir",
  "--zig-path",
  "--zls-path",
  "--zls-timeout-ms",
  "--zwanzig-path",
  "--zflame-path",
  "--diff-folded-path",
  "--host",
  "--port",
  "--timeout-ms",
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
