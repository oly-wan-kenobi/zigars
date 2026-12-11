import * as childProcess from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { checksumForArchive, parseChecksums, sha256, sha256Equals, verifySha256 } from "./checksums";
import { checksumUrl, releaseAssetUrl } from "./releases";
import type { HostTarget } from "./targets";

export interface InstallErrorOptions {
  code?: string;
  cause?: unknown;
}

export class InstallError extends Error {
  code: string;

  constructor(message: string, options: InstallErrorOptions = {}) {
    super(message);
    this.name = "InstallError";
    this.code = options.code ?? "ERR_ZIGARS_INSTALL";
    if (options.cause !== undefined) {
      this.cause = options.cause;
    }
  }
}

type FsPromises = typeof fs.promises;
type WritableSink = Pick<NodeJS.WritableStream, "write">;

interface FetchHeaders {
  get(name: string): string | null;
}

interface FetchResponse {
  ok: boolean;
  status: number;
  headers?: FetchHeaders;
  text(): Promise<string>;
  arrayBuffer(): Promise<ArrayBufferLike>;
}

export interface FetchInit {
  signal?: AbortSignal;
}

type FetchImpl = (url: string, init?: FetchInit) => Promise<FetchResponse>;

/** Per-attempt download time limits in milliseconds. */
export interface DownloadTimeouts {
  /** Small release metadata such as zigars-checksums.txt. */
  checksumMs: number;
  /** The platform archive, which is capped at MAX_ARCHIVE_BYTES. */
  archiveMs: number;
}

export const DEFAULT_DOWNLOAD_TIMEOUTS: Readonly<DownloadTimeouts> = Object.freeze({
  checksumMs: 30_000,
  archiveMs: 300_000,
});

interface SpawnSyncResult {
  error?: Error;
  status: number | null;
  stderr?: string | Buffer | null;
}

type SpawnSyncImpl = (
  command: string,
  args: string[],
  options: childProcess.SpawnSyncOptionsWithStringEncoding,
) => SpawnSyncResult;

export interface InstallOptions {
  version?: string;
  cacheRoot?: string;
  env?: NodeJS.ProcessEnv;
  fetch?: FetchImpl;
  fsPromises?: FsPromises;
  platform?: NodeJS.Platform | string;
  spawnSync?: SpawnSyncImpl;
  stderr?: WritableSink;
  downloadTimeouts?: Partial<DownloadTimeouts>;
}

export function userCacheRoot(
  env: NodeJS.ProcessEnv = process.env,
  platform: NodeJS.Platform | string = process.platform,
  stderr?: WritableSink,
): string {
  if (env.ZIGARS_MCP_CACHE_DIR) {
    if (path.isAbsolute(env.ZIGARS_MCP_CACHE_DIR)) {
      return env.ZIGARS_MCP_CACHE_DIR;
    }
    stderr?.write(
      "zigars-mcp: ZIGARS_MCP_CACHE_DIR must be an absolute path; ignoring it and using the default cache location.\n",
    );
  }
  if (platform === "win32") {
    return path.join(env.LOCALAPPDATA ?? env.APPDATA ?? path.join(os.homedir(), "AppData", "Local"), "zigars-mcp");
  }
  if (platform === "darwin") {
    return path.join(os.homedir(), "Library", "Caches", "zigars-mcp");
  }
  if (env.XDG_CACHE_HOME) {
    if (path.isAbsolute(env.XDG_CACHE_HOME)) {
      return path.join(env.XDG_CACHE_HOME, "zigars-mcp");
    }
    stderr?.write(
      "zigars-mcp: XDG_CACHE_HOME must be an absolute path; ignoring it and using the default cache location.\n",
    );
  }
  return path.join(os.homedir(), ".cache", "zigars-mcp");
}

export function installDirFor(cacheRoot: string, version: string, target: Readonly<HostTarget>): string {
  return path.join(cacheRoot, version, `${target.platform}-${target.arch}`);
}

function markerPath(installDir: string): string {
  return path.join(installDir, "install.json");
}

// Re-hashes the cached binary at rest against its install marker before reuse, so a
// poisoned cache forces a fresh, checksum-verified download. A residual verify->exec
// window remains: a local attacker with write access to the cache dir could swap the
// file between this check and the spawn in cli.ts. The cache dir is therefore a trust
// boundary equivalent to any local binary on PATH; defending it further is out of scope
// for a shim that ultimately execs a file from disk.
export async function verifiedCachedExecutable(
  installDir: string,
  version: string,
  target: Readonly<HostTarget>,
  fsp: FsPromises = fs.promises,
  stderr?: WritableSink,
): Promise<string | null> {
  const executablePath = path.join(installDir, target.executableName);
  let markerText: string;
  try {
    markerText = await fsp.readFile(markerPath(installDir), "utf8");
  } catch (error) {
    // No marker is the normal state before the first install of a version.
    if (!isNotFoundError(error)) {
      stderr?.write(
        `zigars-mcp: cached install marker at ${markerPath(installDir)} was unreadable (${error instanceof Error ? error.message : String(error)}); re-downloading.\n`,
      );
    }
    return null;
  }
  try {
    const [executableStat, executableBytes] = await Promise.all([
      fsp.stat(executablePath),
      fsp.readFile(executablePath),
    ]);
    const marker = JSON.parse(markerText);
    if (
      executableStat.isFile()
      && marker.version === version
      && marker.archiveName === target.archiveName
      && marker.executableName === target.executableName
      && typeof marker.sha256 === "string"
    ) {
      if (sha256Equals(sha256(executableBytes), marker.sha256)) {
        return executablePath;
      }
      stderr?.write(
        `zigars-mcp: cached executable at ${executablePath} did not match its install marker; re-downloading.\n`,
      );
    }
  } catch (error) {
    stderr?.write(
      `zigars-mcp: cached install at ${installDir} was unreadable (${error instanceof Error ? error.message : String(error)}); re-downloading.\n`,
    );
    return null;
  }
  return null;
}

function isNotFoundError(error: unknown): boolean {
  return typeof error === "object" && error !== null && (error as { code?: unknown }).code === "ENOENT";
}

const MAX_FETCH_ATTEMPTS = 3;
const FETCH_BACKOFF_BASE_MS = 200;
const MAX_ARCHIVE_BYTES = 256 * 1024 * 1024;

function isRetriableStatus(status: number): boolean {
  return status === 429 || status >= 500;
}

function sleep(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function parseContentLength(value: string | null | undefined): number | null {
  if (typeof value !== "string" || value.length === 0) {
    return null;
  }
  const normalized = value.trim();
  if (!/^\d+$/.test(normalized)) {
    return null;
  }
  const parsed = Number(normalized);
  return Number.isSafeInteger(parsed) && parsed >= 0 ? parsed : null;
}

/**
 * Resolves the per-attempt download limits from explicit options, then the
 * ZIGARS_MCP_DOWNLOAD_TIMEOUT_MS archive override, then the defaults.
 */
export function resolveDownloadTimeouts(
  overrides: Partial<DownloadTimeouts> = {},
  env: NodeJS.ProcessEnv = process.env,
  stderr?: WritableSink,
): DownloadTimeouts {
  let archiveMs = DEFAULT_DOWNLOAD_TIMEOUTS.archiveMs;
  const envValue = env.ZIGARS_MCP_DOWNLOAD_TIMEOUT_MS;
  if (envValue !== undefined && envValue.length > 0) {
    const parsed = /^\d+$/.test(envValue.trim()) ? Number(envValue.trim()) : Number.NaN;
    if (Number.isSafeInteger(parsed) && parsed > 0) {
      archiveMs = parsed;
    } else {
      stderr?.write(
        "zigars-mcp: ZIGARS_MCP_DOWNLOAD_TIMEOUT_MS must be a positive integer of milliseconds; ignoring it.\n",
      );
    }
  }
  return {
    checksumMs: overrides.checksumMs ?? DEFAULT_DOWNLOAD_TIMEOUTS.checksumMs,
    archiveMs: overrides.archiveMs ?? archiveMs,
  };
}

function downloadTimeoutError(url: string, timeoutMs: number): InstallError {
  return new InstallError(`Timed out after ${timeoutMs} ms downloading ${url}`, {
    code: "ERR_ZIGARS_DOWNLOAD_TIMEOUT",
  });
}

// Like AbortSignal.timeout(), but the timer stays referenced: AbortSignal.timeout()
// uses an unref'd timer, so a download stalled without an open socket would let
// Node exit with status 0 mid-install instead of failing with a timeout error.
function attemptDeadline(timeoutMs: number): { signal: AbortSignal; clear(): void } {
  const controller = new AbortController();
  const timer = setTimeout(() => {
    controller.abort(new DOMException(`The operation timed out after ${timeoutMs} ms`, "TimeoutError"));
  }, timeoutMs);
  return { signal: controller.signal, clear: () => clearTimeout(timer) };
}

// Settles with `promise` unless `signal` aborts first. A fetch implementation
// that ignores its signal, or a body read the runtime cannot cancel, must not
// hold the launcher (and the MCP client waiting on it) open past the limit.
function untilAborted<T>(promise: Promise<T>, signal: AbortSignal): Promise<T> {
  if (signal.aborted) {
    return Promise.reject(signal.reason);
  }
  return new Promise<T>((resolve, reject) => {
    const onAbort = () => reject(signal.reason);
    signal.addEventListener("abort", onAbort, { once: true });
    promise.then(
      (value) => {
        signal.removeEventListener("abort", onAbort);
        resolve(value);
      },
      (error: unknown) => {
        signal.removeEventListener("abort", onAbort);
        reject(error);
      },
    );
  });
}

type AttemptOutcome<T> = { done: true; value: T } | { done: false; retryError: unknown };

// Runs one download attempt. Returns the value, or the error to retry after;
// throws errors that retrying cannot fix.
async function downloadAttempt<T>(
  url: string,
  fetchImpl: FetchImpl,
  timeoutMs: number,
  signal: AbortSignal,
  read: (response: FetchResponse) => Promise<T>,
): Promise<AttemptOutcome<T>> {
  let response: FetchResponse;
  try {
    response = await untilAborted(fetchImpl(url, { signal }), signal);
  } catch (error) {
    return { done: false, retryError: signal.aborted ? downloadTimeoutError(url, timeoutMs) : error };
  }
  if (response.ok) {
    try {
      return { done: true, value: await untilAborted(read(response), signal) };
    } catch (error) {
      // Size-cap and other install errors are final; a stalled or reset body is retried.
      if (error instanceof InstallError) {
        throw error;
      }
      return { done: false, retryError: signal.aborted ? downloadTimeoutError(url, timeoutMs) : error };
    }
  }
  const httpError = new InstallError(`Failed to download ${url}: HTTP ${response.status}`, {
    code: "ERR_ZIGARS_DOWNLOAD",
  });
  if (!isRetriableStatus(response.status)) {
    throw httpError;
  }
  return { done: false, retryError: httpError };
}

async function readResponse<T>(
  url: string,
  fetchImpl: FetchImpl,
  timeoutMs: number,
  read: (response: FetchResponse) => Promise<T>,
): Promise<T> {
  let lastError: unknown;
  for (let attempt = 1; attempt <= MAX_FETCH_ATTEMPTS; attempt++) {
    // One deadline covers the request and the body read of a single attempt.
    const deadline = attemptDeadline(timeoutMs);
    let outcome: AttemptOutcome<T>;
    try {
      outcome = await downloadAttempt(url, fetchImpl, timeoutMs, deadline.signal, read);
    } finally {
      deadline.clear();
    }
    if (outcome.done) {
      return outcome.value;
    }
    lastError = outcome.retryError;
    if (attempt < MAX_FETCH_ATTEMPTS) {
      await sleep(FETCH_BACKOFF_BASE_MS * 2 ** (attempt - 1));
    }
  }
  throw lastError instanceof InstallError
    ? lastError
    : new InstallError(
        `Failed to download ${url}: ${lastError instanceof Error ? lastError.message : String(lastError)}`,
        { code: "ERR_ZIGARS_DOWNLOAD", cause: lastError },
      );
}

async function fetchText(url: string, fetchImpl: FetchImpl, timeoutMs: number): Promise<string> {
  return readResponse(url, fetchImpl, timeoutMs, (response) => response.text());
}

async function fetchBuffer(url: string, fetchImpl: FetchImpl, timeoutMs: number): Promise<Buffer> {
  return readResponse(url, fetchImpl, timeoutMs, async (response) => {
    const declaredLength = parseContentLength(response.headers?.get("content-length"));
    if (declaredLength !== null && declaredLength > MAX_ARCHIVE_BYTES) {
      throw new InstallError(
        `Archive at ${url} reports ${declaredLength} bytes, exceeding the ${MAX_ARCHIVE_BYTES}-byte cap`,
        { code: "ERR_ZIGARS_DOWNLOAD_TOO_LARGE" },
      );
    }
    const buffer = Buffer.from(await response.arrayBuffer());
    if (buffer.length > MAX_ARCHIVE_BYTES) {
      throw new InstallError(
        `Archive at ${url} is ${buffer.length} bytes, exceeding the ${MAX_ARCHIVE_BYTES}-byte cap`,
        { code: "ERR_ZIGARS_DOWNLOAD_TOO_LARGE" },
      );
    }
    return buffer;
  });
}

async function findExecutable(root: string, executableName: string, fsp: FsPromises = fs.promises): Promise<string | null> {
  const entries = await fsp.readdir(root, { withFileTypes: true });
  for (const entry of entries) {
    const entryPath = path.join(root, entry.name);
    if (entry.isFile() && entry.name === executableName) {
      return entryPath;
    }
    if (entry.isDirectory()) {
      const found = await findExecutable(entryPath, executableName, fsp);
      if (found) {
        return found;
      }
    }
  }
  return null;
}

export function isContainedWithin(child: string, parent: string): boolean {
  const resolvedParent = path.resolve(parent);
  const resolvedChild = path.resolve(child);
  if (resolvedChild === resolvedParent) {
    return false;
  }
  const relative = path.relative(resolvedParent, resolvedChild);
  return relative.length > 0 && !relative.startsWith("..") && !path.isAbsolute(relative);
}

export async function assertContainedRegularFile(
  candidate: string,
  containerDir: string,
  fsp: FsPromises = fs.promises,
): Promise<void> {
  if (!isContainedWithin(candidate, containerDir)) {
    throw new InstallError(`Archive contents escaped the extraction directory`, {
      code: "ERR_ZIGARS_ARCHIVE_CONTENTS",
    });
  }
  const stat = await fsp.lstat(candidate);
  if (stat.isSymbolicLink() || !stat.isFile()) {
    throw new InstallError(`Archive executable ${path.basename(candidate)} is not a regular file`, {
      code: "ERR_ZIGARS_ARCHIVE_CONTENTS",
    });
  }
}

function scrubArchivePath(stderrText: string, sensitivePath: string): string {
  if (!sensitivePath || !stderrText.includes(sensitivePath)) {
    return stderrText;
  }
  const escaped = sensitivePath.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  return stderrText.replace(new RegExp(escaped, "g"), "<cachedir>");
}

/**
 * Returns the tar executable to run. On Windows a bare "tar" is resolved by
 * CreateProcess, which searches the launching process's current directory
 * before System32, so a tar.exe planted in the MCP client's working directory
 * would run. Windows therefore always uses the absolute System32 bsdtar
 * (shipped since Windows 10 1803). Elsewhere "tar" is looked up on PATH.
 */
export function tarCommand(
  platform: NodeJS.Platform | string,
  env: NodeJS.ProcessEnv = process.env,
): string {
  if (platform !== "win32") {
    return "tar";
  }
  const configuredRoot = env.SystemRoot ?? env.SYSTEMROOT ?? env.windir ?? env.WINDIR;
  const systemRoot = configuredRoot && path.win32.isAbsolute(configuredRoot) && /^[A-Za-z]:[\\/]/.test(configuredRoot)
    ? configuredRoot
    : "C:\\Windows";
  return path.win32.join(systemRoot, "System32", "tar.exe");
}

function extractArchive(
  archivePath: string,
  destination: string,
  workDir: string,
  tar: string,
  spawnSyncImpl: SpawnSyncImpl = childProcess.spawnSync,
): void {
  // cwd is the private install temp dir, never the client's working directory.
  const result = spawnSyncImpl(tar, ["-xzf", archivePath, "-C", destination], {
    cwd: workDir,
    shell: false,
    stdio: "pipe",
    encoding: "utf8",
    windowsHide: true,
  });
  if (result.error) {
    throw new InstallError(`Failed to extract zigars archive: ${result.error.message}`, {
      code: "ERR_ZIGARS_EXTRACT",
      cause: result.error,
    });
  }
  if (result.status !== 0) {
    const stderr = result.stderr?.toString();
    const detail = stderr ? `: ${scrubArchivePath(stderr.trim(), destination)}` : "";
    throw new InstallError(`Failed to extract zigars archive${detail}`, {
      code: "ERR_ZIGARS_EXTRACT",
    });
  }
}

async function replaceDir(src: string, dest: string, fsp: FsPromises): Promise<void> {
  try {
    await fsp.rename(src, dest);
    return;
  } catch {
    // dest exists and is non-empty, or is held open on Windows. Retire it.
  }
  const retired = `${dest}.old-${Date.now()}-${process.pid}`;
  await fsp.rename(dest, retired);
  try {
    await fsp.rename(src, dest);
  } catch (error) {
    await fsp.rename(retired, dest).catch(() => {});
    throw error;
  }
  await fsp.rm(retired, { recursive: true, force: true }).catch(() => {});
}

export async function installZigars(target: Readonly<HostTarget>, options: InstallOptions = {}): Promise<string> {
  const version = options.version;
  if (typeof version !== "string" || version.length === 0) {
    throw new TypeError("version must be a non-empty string");
  }

  const fsp = options.fsPromises ?? fs.promises;
  if (!options.fetch && typeof globalThis.fetch !== "function") {
    throw new InstallError("This Node.js runtime does not provide fetch", {
      code: "ERR_ZIGARS_FETCH_UNAVAILABLE",
    });
  }
  const fetchImpl: FetchImpl = options.fetch ?? ((url: string, init?: FetchInit) => globalThis.fetch(url, init));

  const stderrSink = options.stderr ?? process.stderr;
  const env = options.env ?? process.env;
  const timeouts = resolveDownloadTimeouts(options.downloadTimeouts, env, stderrSink);
  const cacheRoot = options.cacheRoot ?? userCacheRoot(env, options.platform ?? process.platform, stderrSink);
  const installDir = installDirFor(cacheRoot, version, target);
  const cached = await verifiedCachedExecutable(installDir, version, target, fsp, stderrSink);
  if (cached) {
    return cached;
  }

  await fsp.mkdir(cacheRoot, { recursive: true });

  const checksumsText = await fetchText(checksumUrl(version), fetchImpl, timeouts.checksumMs);
  const expectedChecksum = checksumForArchive(parseChecksums(checksumsText), target.archiveName);
  const archiveBuffer = await fetchBuffer(releaseAssetUrl(version, target.archiveName), fetchImpl, timeouts.archiveMs);
  verifySha256(archiveBuffer, expectedChecksum, target.archiveName);

  const tempRoot = await fsp.mkdtemp(path.join(cacheRoot, ".install-"));
  const extractedDir = path.join(tempRoot, "extracted");
  const stagedDir = path.join(tempRoot, "staged");
  const archivePath = path.join(tempRoot, target.archiveName);

  try {
    await fsp.mkdir(extractedDir);
    await fsp.mkdir(stagedDir);
    await fsp.writeFile(archivePath, archiveBuffer);
    extractArchive(
      archivePath,
      extractedDir,
      tempRoot,
      tarCommand(target.platform, env),
      options.spawnSync ?? childProcess.spawnSync,
    );

    const extractedExecutable = await findExecutable(extractedDir, target.executableName, fsp);
    if (!extractedExecutable) {
      throw new InstallError(`Archive did not contain ${target.executableName}`, {
        code: "ERR_ZIGARS_ARCHIVE_CONTENTS",
      });
    }
    await assertContainedRegularFile(extractedExecutable, extractedDir, fsp);

    const stagedExecutable = path.join(stagedDir, target.executableName);
    await fsp.copyFile(extractedExecutable, stagedExecutable);
    if (target.platform !== "win32") {
      await fsp.chmod(stagedExecutable, 0o755);
    }
    const executableSha = sha256(await fsp.readFile(stagedExecutable));
    await fsp.writeFile(markerPath(stagedDir), `${JSON.stringify({
      version,
      archiveName: target.archiveName,
      executableName: target.executableName,
      sha256: executableSha,
    }, null, 2)}\n`);

    await fsp.mkdir(path.dirname(installDir), { recursive: true });
    // Another launcher may have installed this version while we downloaded.
    // Its install is verified the same way, so keep it: replacing it would
    // rename a directory whose executable may already be running, which
    // Windows refuses and which briefly removes the path on other hosts.
    const concurrent = await verifiedCachedExecutable(installDir, version, target, fsp);
    if (concurrent) {
      return concurrent;
    }
    try {
      await replaceDir(stagedDir, installDir, fsp);
    } catch (error) {
      const raced = await verifiedCachedExecutable(installDir, version, target, fsp);
      if (raced) {
        return raced;
      }
      throw error;
    }
    return path.join(installDir, target.executableName);
  } finally {
    await fsp.rm(tempRoot, { recursive: true, force: true });
  }
}
