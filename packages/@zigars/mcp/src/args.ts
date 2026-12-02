// Every zigars server flag that takes a value (src/bootstrap/config.zig),
// spelled either `--flag value` (the next argv entry) or `--flag=value`.
// `--transport` is handled by hasTransport. Keep this list in sync with the
// server's usage text; test/args.test.ts compares it against
// src/bootstrap/config.zig when the repository checkout is present.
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

/** A command-line argument split into its flag name and optional inline value. */
export interface FlagArg {
  name: string;
  /** The text after the first `=` of `--name=value`; undefined when absent. */
  inlineValue?: string;
}

// Splits `--name=value` at the first `=`, as the zigars server does, so the
// value may itself contain `=` (`--backend-path=zvm=/opt/zvm`). Any other
// argument, including a single-dash one, is returned whole as the name.
export function splitFlag(arg: string): FlagArg {
  if (arg.startsWith("--")) {
    const eq = arg.indexOf("=");
    if (eq >= 0) {
      return { name: arg.slice(0, eq), inlineValue: arg.slice(eq + 1) };
    }
  }
  return { name: arg };
}

// True when the caller chose a transport, as `--transport <value>` or
// `--transport=<value>`. The separate value of a value-taking flag is skipped,
// so `--workspace --transport` names a directory, not a transport; an inline
// value never consumes the next argument.
export function hasTransport(args: string[]): boolean {
  for (let i = 0; i < args.length; i++) {
    const { name, inlineValue } = splitFlag(args[i]);
    if (name === "--transport") {
      return true;
    }
    if (VALUE_TAKING_FLAGS.has(name) && inlineValue === undefined) {
      i++;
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
