// Linux /proc helpers for finding the processes a tool call left behind.
import { readdirSync, readFileSync, readlinkSync } from "node:fs";

/** Extracts the one-letter state field from the text of /proc/<pid>/stat. */
export function procState(statText) {
  // The command name is parenthesized and may itself contain spaces or ")".
  const close = statText.lastIndexOf(")");
  if (close < 0) return "?";
  return statText.slice(close + 2, close + 3) || "?";
}

/**
 * Lists live (non-zombie) processes whose working directory is `dir`. Every
 * process a `zig build` tool call starts in a fixture workspace (zig, the
 * build runner, and the runner's `sleep` step) runs with that directory as
 * its cwd, and the workspace is unique to one check, so this finds them even
 * after they have been reparented.
 */
export function processesInDirectory(dir) {
  const found = [];
  for (const entry of readdirSync("/proc")) {
    if (!/^\d+$/.test(entry)) continue;
    try {
      if (readlinkSync(`/proc/${entry}/cwd`) !== dir) continue;
      const state = procState(readFileSync(`/proc/${entry}/stat`, "utf8"));
      if (state === "Z" || state === "X") continue;
      const cmdline = readFileSync(`/proc/${entry}/cmdline`, "utf8").replace(/\0+$/, "").replace(/\0/g, " ");
      found.push({ pid: Number(entry), state, cmdline });
    } catch {
      // The process exited while it was being inspected, or is not ours.
    }
  }
  return found;
}

/** Whether `pid` names a live, non-zombie process. */
export function isAlive(pid) {
  try {
    return !["Z", "X"].includes(procState(readFileSync(`/proc/${pid}/stat`, "utf8")));
  } catch {
    return false;
  }
}

/** Sends SIGKILL to each pid, ignoring ones that are already gone. */
export function killAll(pids) {
  for (const pid of pids) {
    try {
      process.kill(pid, "SIGKILL");
    } catch {
      // Already exited.
    }
  }
}
