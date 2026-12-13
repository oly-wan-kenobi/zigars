"use strict";
var __createBinding = (this && this.__createBinding) || (Object.create ? (function(o, m, k, k2) {
    if (k2 === undefined) k2 = k;
    var desc = Object.getOwnPropertyDescriptor(m, k);
    if (!desc || ("get" in desc ? !m.__esModule : desc.writable || desc.configurable)) {
      desc = { enumerable: true, get: function() { return m[k]; } };
    }
    Object.defineProperty(o, k2, desc);
}) : (function(o, m, k, k2) {
    if (k2 === undefined) k2 = k;
    o[k2] = m[k];
}));
var __setModuleDefault = (this && this.__setModuleDefault) || (Object.create ? (function(o, v) {
    Object.defineProperty(o, "default", { enumerable: true, value: v });
}) : function(o, v) {
    o["default"] = v;
});
var __importStar = (this && this.__importStar) || (function () {
    var ownKeys = function(o) {
        ownKeys = Object.getOwnPropertyNames || function (o) {
            var ar = [];
            for (var k in o) if (Object.prototype.hasOwnProperty.call(o, k)) ar[ar.length] = k;
            return ar;
        };
        return ownKeys(o);
    };
    return function (mod) {
        if (mod && mod.__esModule) return mod;
        var result = {};
        if (mod != null) for (var k = ownKeys(mod), i = 0; i < k.length; i++) if (k[i] !== "default") __createBinding(result, mod, k[i]);
        __setModuleDefault(result, mod);
        return result;
    };
})();
var __importDefault = (this && this.__importDefault) || function (mod) {
    return (mod && mod.__esModule) ? mod : { "default": mod };
};
Object.defineProperty(exports, "__esModule", { value: true });
exports.DEFAULT_DOWNLOAD_TIMEOUTS = exports.InstallError = void 0;
exports.userCacheRoot = userCacheRoot;
exports.installDirFor = installDirFor;
exports.verifiedCachedExecutable = verifiedCachedExecutable;
exports.resolveDownloadTimeouts = resolveDownloadTimeouts;
exports.isContainedWithin = isContainedWithin;
exports.assertContainedRegularFile = assertContainedRegularFile;
exports.tarCommand = tarCommand;
exports.installZigars = installZigars;
const childProcess = __importStar(require("node:child_process"));
const node_fs_1 = __importDefault(require("node:fs"));
const node_os_1 = __importDefault(require("node:os"));
const node_path_1 = __importDefault(require("node:path"));
const checksums_1 = require("./checksums");
const releases_1 = require("./releases");
class InstallError extends Error {
    code;
    constructor(message, options = {}) {
        super(message);
        this.name = "InstallError";
        this.code = options.code ?? "ERR_ZIGARS_INSTALL";
        if (options.cause !== undefined) {
            this.cause = options.cause;
        }
    }
}
exports.InstallError = InstallError;
exports.DEFAULT_DOWNLOAD_TIMEOUTS = Object.freeze({
    checksumMs: 30_000,
    archiveMs: 300_000,
});
function userCacheRoot(env = process.env, platform = process.platform, stderr) {
    if (env.ZIGARS_MCP_CACHE_DIR) {
        if (node_path_1.default.isAbsolute(env.ZIGARS_MCP_CACHE_DIR)) {
            return env.ZIGARS_MCP_CACHE_DIR;
        }
        stderr?.write("zigars-mcp: ZIGARS_MCP_CACHE_DIR must be an absolute path; ignoring it and using the default cache location.\n");
    }
    if (platform === "win32") {
        return node_path_1.default.join(env.LOCALAPPDATA ?? env.APPDATA ?? node_path_1.default.join(node_os_1.default.homedir(), "AppData", "Local"), "zigars-mcp");
    }
    if (platform === "darwin") {
        return node_path_1.default.join(node_os_1.default.homedir(), "Library", "Caches", "zigars-mcp");
    }
    if (env.XDG_CACHE_HOME) {
        if (node_path_1.default.isAbsolute(env.XDG_CACHE_HOME)) {
            return node_path_1.default.join(env.XDG_CACHE_HOME, "zigars-mcp");
        }
        stderr?.write("zigars-mcp: XDG_CACHE_HOME must be an absolute path; ignoring it and using the default cache location.\n");
    }
    return node_path_1.default.join(node_os_1.default.homedir(), ".cache", "zigars-mcp");
}
function installDirFor(cacheRoot, version, target) {
    return node_path_1.default.join(cacheRoot, version, `${target.platform}-${target.arch}`);
}
function markerPath(installDir) {
    return node_path_1.default.join(installDir, "install.json");
}
// Re-hashes the cached binary at rest against its install marker before reuse, so a
// poisoned cache forces a fresh, checksum-verified download. A residual verify->exec
// window remains: a local attacker with write access to the cache dir could swap the
// file between this check and the spawn in cli.ts. The cache dir is therefore a trust
// boundary equivalent to any local binary on PATH; defending it further is out of scope
// for a shim that ultimately execs a file from disk.
async function verifiedCachedExecutable(installDir, version, target, fsp = node_fs_1.default.promises, stderr) {
    const executablePath = node_path_1.default.join(installDir, target.executableName);
    let markerText;
    try {
        markerText = await fsp.readFile(markerPath(installDir), "utf8");
    }
    catch (error) {
        // No marker is the normal state before the first install of a version.
        if (!isNotFoundError(error)) {
            stderr?.write(`zigars-mcp: cached install marker at ${markerPath(installDir)} was unreadable (${error instanceof Error ? error.message : String(error)}); re-downloading.\n`);
        }
        return null;
    }
    try {
        const [executableStat, executableBytes] = await Promise.all([
            fsp.stat(executablePath),
            fsp.readFile(executablePath),
        ]);
        const marker = JSON.parse(markerText);
        if (executableStat.isFile()
            && marker.version === version
            && marker.archiveName === target.archiveName
            && marker.executableName === target.executableName
            && typeof marker.sha256 === "string") {
            if ((0, checksums_1.sha256Equals)((0, checksums_1.sha256)(executableBytes), marker.sha256)) {
                return executablePath;
            }
            stderr?.write(`zigars-mcp: cached executable at ${executablePath} did not match its install marker; re-downloading.\n`);
        }
    }
    catch (error) {
        stderr?.write(`zigars-mcp: cached install at ${installDir} was unreadable (${error instanceof Error ? error.message : String(error)}); re-downloading.\n`);
        return null;
    }
    return null;
}
function isNotFoundError(error) {
    return typeof error === "object" && error !== null && error.code === "ENOENT";
}
const MAX_FETCH_ATTEMPTS = 3;
const FETCH_BACKOFF_BASE_MS = 200;
const MAX_ARCHIVE_BYTES = 256 * 1024 * 1024;
function isRetriableStatus(status) {
    return status === 429 || status >= 500;
}
function sleep(ms) {
    return new Promise((resolve) => setTimeout(resolve, ms));
}
function parseContentLength(value) {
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
function resolveDownloadTimeouts(overrides = {}, env = process.env, stderr) {
    let archiveMs = exports.DEFAULT_DOWNLOAD_TIMEOUTS.archiveMs;
    const envValue = env.ZIGARS_MCP_DOWNLOAD_TIMEOUT_MS;
    if (envValue !== undefined && envValue.length > 0) {
        const parsed = /^\d+$/.test(envValue.trim()) ? Number(envValue.trim()) : Number.NaN;
        if (Number.isSafeInteger(parsed) && parsed > 0) {
            archiveMs = parsed;
        }
        else {
            stderr?.write("zigars-mcp: ZIGARS_MCP_DOWNLOAD_TIMEOUT_MS must be a positive integer of milliseconds; ignoring it.\n");
        }
    }
    return {
        checksumMs: overrides.checksumMs ?? exports.DEFAULT_DOWNLOAD_TIMEOUTS.checksumMs,
        archiveMs: overrides.archiveMs ?? archiveMs,
    };
}
function downloadTimeoutError(url, timeoutMs) {
    return new InstallError(`Timed out after ${timeoutMs} ms downloading ${url}`, {
        code: "ERR_ZIGARS_DOWNLOAD_TIMEOUT",
    });
}
// Like AbortSignal.timeout(), but the timer stays referenced: AbortSignal.timeout()
// uses an unref'd timer, so a download stalled without an open socket would let
// Node exit with status 0 mid-install instead of failing with a timeout error.
function attemptDeadline(timeoutMs) {
    const controller = new AbortController();
    const timer = setTimeout(() => {
        controller.abort(new DOMException(`The operation timed out after ${timeoutMs} ms`, "TimeoutError"));
    }, timeoutMs);
    return { signal: controller.signal, clear: () => clearTimeout(timer) };
}
// Settles with `promise` unless `signal` aborts first. A fetch implementation
// that ignores its signal, or a body read the runtime cannot cancel, must not
// hold the launcher (and the MCP client waiting on it) open past the limit.
function untilAborted(promise, signal) {
    if (signal.aborted) {
        return Promise.reject(signal.reason);
    }
    return new Promise((resolve, reject) => {
        const onAbort = () => reject(signal.reason);
        signal.addEventListener("abort", onAbort, { once: true });
        promise.then((value) => {
            signal.removeEventListener("abort", onAbort);
            resolve(value);
        }, (error) => {
            signal.removeEventListener("abort", onAbort);
            reject(error);
        });
    });
}
// Runs one download attempt. Returns the value, or the error to retry after;
// throws errors that retrying cannot fix.
async function downloadAttempt(url, fetchImpl, timeoutMs, signal, read) {
    let response;
    try {
        response = await untilAborted(fetchImpl(url, { signal }), signal);
    }
    catch (error) {
        return { done: false, retryError: signal.aborted ? downloadTimeoutError(url, timeoutMs) : error };
    }
    if (response.ok) {
        try {
            return { done: true, value: await untilAborted(read(response), signal) };
        }
        catch (error) {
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
async function readResponse(url, fetchImpl, timeoutMs, read) {
    let lastError;
    for (let attempt = 1; attempt <= MAX_FETCH_ATTEMPTS; attempt++) {
        // One deadline covers the request and the body read of a single attempt.
        const deadline = attemptDeadline(timeoutMs);
        let outcome;
        try {
            outcome = await downloadAttempt(url, fetchImpl, timeoutMs, deadline.signal, read);
        }
        finally {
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
        : new InstallError(`Failed to download ${url}: ${lastError instanceof Error ? lastError.message : String(lastError)}`, { code: "ERR_ZIGARS_DOWNLOAD", cause: lastError });
}
async function fetchText(url, fetchImpl, timeoutMs) {
    return readResponse(url, fetchImpl, timeoutMs, (response) => response.text());
}
async function fetchBuffer(url, fetchImpl, timeoutMs) {
    return readResponse(url, fetchImpl, timeoutMs, async (response) => {
        const declaredLength = parseContentLength(response.headers?.get("content-length"));
        if (declaredLength !== null && declaredLength > MAX_ARCHIVE_BYTES) {
            throw new InstallError(`Archive at ${url} reports ${declaredLength} bytes, exceeding the ${MAX_ARCHIVE_BYTES}-byte cap`, { code: "ERR_ZIGARS_DOWNLOAD_TOO_LARGE" });
        }
        const buffer = Buffer.from(await response.arrayBuffer());
        if (buffer.length > MAX_ARCHIVE_BYTES) {
            throw new InstallError(`Archive at ${url} is ${buffer.length} bytes, exceeding the ${MAX_ARCHIVE_BYTES}-byte cap`, { code: "ERR_ZIGARS_DOWNLOAD_TOO_LARGE" });
        }
        return buffer;
    });
}
async function findExecutable(root, executableName, fsp = node_fs_1.default.promises) {
    const entries = await fsp.readdir(root, { withFileTypes: true });
    for (const entry of entries) {
        const entryPath = node_path_1.default.join(root, entry.name);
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
function isContainedWithin(child, parent) {
    const resolvedParent = node_path_1.default.resolve(parent);
    const resolvedChild = node_path_1.default.resolve(child);
    if (resolvedChild === resolvedParent) {
        return false;
    }
    const relative = node_path_1.default.relative(resolvedParent, resolvedChild);
    return relative.length > 0 && !relative.startsWith("..") && !node_path_1.default.isAbsolute(relative);
}
async function assertContainedRegularFile(candidate, containerDir, fsp = node_fs_1.default.promises) {
    if (!isContainedWithin(candidate, containerDir)) {
        throw new InstallError(`Archive contents escaped the extraction directory`, {
            code: "ERR_ZIGARS_ARCHIVE_CONTENTS",
        });
    }
    const stat = await fsp.lstat(candidate);
    if (stat.isSymbolicLink() || !stat.isFile()) {
        throw new InstallError(`Archive executable ${node_path_1.default.basename(candidate)} is not a regular file`, {
            code: "ERR_ZIGARS_ARCHIVE_CONTENTS",
        });
    }
}
function scrubArchivePath(stderrText, sensitivePath) {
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
function tarCommand(platform, env = process.env) {
    if (platform !== "win32") {
        return "tar";
    }
    const configuredRoot = env.SystemRoot ?? env.SYSTEMROOT ?? env.windir ?? env.WINDIR;
    const systemRoot = configuredRoot && node_path_1.default.win32.isAbsolute(configuredRoot) && /^[A-Za-z]:[\\/]/.test(configuredRoot)
        ? configuredRoot
        : "C:\\Windows";
    return node_path_1.default.win32.join(systemRoot, "System32", "tar.exe");
}
function extractArchive(archivePath, destination, workDir, tar, spawnSyncImpl = childProcess.spawnSync) {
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
async function replaceDir(src, dest, fsp) {
    try {
        await fsp.rename(src, dest);
        return;
    }
    catch {
        // dest exists and is non-empty, or is held open on Windows. Retire it.
    }
    const retired = `${dest}.old-${Date.now()}-${process.pid}`;
    await fsp.rename(dest, retired);
    try {
        await fsp.rename(src, dest);
    }
    catch (error) {
        await fsp.rename(retired, dest).catch(() => { });
        throw error;
    }
    await fsp.rm(retired, { recursive: true, force: true }).catch(() => { });
}
async function installZigars(target, options = {}) {
    const version = options.version;
    if (typeof version !== "string" || version.length === 0) {
        throw new TypeError("version must be a non-empty string");
    }
    const fsp = options.fsPromises ?? node_fs_1.default.promises;
    if (!options.fetch && typeof globalThis.fetch !== "function") {
        throw new InstallError("This Node.js runtime does not provide fetch", {
            code: "ERR_ZIGARS_FETCH_UNAVAILABLE",
        });
    }
    const fetchImpl = options.fetch ?? ((url, init) => globalThis.fetch(url, init));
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
    const checksumsText = await fetchText((0, releases_1.checksumUrl)(version), fetchImpl, timeouts.checksumMs);
    const expectedChecksum = (0, checksums_1.checksumForArchive)((0, checksums_1.parseChecksums)(checksumsText), target.archiveName);
    const archiveBuffer = await fetchBuffer((0, releases_1.releaseAssetUrl)(version, target.archiveName), fetchImpl, timeouts.archiveMs);
    (0, checksums_1.verifySha256)(archiveBuffer, expectedChecksum, target.archiveName);
    const tempRoot = await fsp.mkdtemp(node_path_1.default.join(cacheRoot, ".install-"));
    const extractedDir = node_path_1.default.join(tempRoot, "extracted");
    const stagedDir = node_path_1.default.join(tempRoot, "staged");
    const archivePath = node_path_1.default.join(tempRoot, target.archiveName);
    try {
        await fsp.mkdir(extractedDir);
        await fsp.mkdir(stagedDir);
        await fsp.writeFile(archivePath, archiveBuffer);
        extractArchive(archivePath, extractedDir, tempRoot, tarCommand(target.platform, env), options.spawnSync ?? childProcess.spawnSync);
        const extractedExecutable = await findExecutable(extractedDir, target.executableName, fsp);
        if (!extractedExecutable) {
            throw new InstallError(`Archive did not contain ${target.executableName}`, {
                code: "ERR_ZIGARS_ARCHIVE_CONTENTS",
            });
        }
        await assertContainedRegularFile(extractedExecutable, extractedDir, fsp);
        const stagedExecutable = node_path_1.default.join(stagedDir, target.executableName);
        await fsp.copyFile(extractedExecutable, stagedExecutable);
        if (target.platform !== "win32") {
            await fsp.chmod(stagedExecutable, 0o755);
        }
        const executableSha = (0, checksums_1.sha256)(await fsp.readFile(stagedExecutable));
        await fsp.writeFile(markerPath(stagedDir), `${JSON.stringify({
            version,
            archiveName: target.archiveName,
            executableName: target.executableName,
            sha256: executableSha,
        }, null, 2)}\n`);
        await fsp.mkdir(node_path_1.default.dirname(installDir), { recursive: true });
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
        }
        catch (error) {
            const raced = await verifiedCachedExecutable(installDir, version, target, fsp);
            if (raced) {
                return raced;
            }
            throw error;
        }
        return node_path_1.default.join(installDir, target.executableName);
    }
    finally {
        await fsp.rm(tempRoot, { recursive: true, force: true });
    }
}
