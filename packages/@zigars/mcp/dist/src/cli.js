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
exports.FORWARDED_SIGNALS = void 0;
exports.formatUsage = formatUsage;
exports.run = run;
exports.main = main;
const childProcess = __importStar(require("node:child_process"));
const node_os_1 = __importDefault(require("node:os"));
const args_1 = require("./args");
const install_1 = require("./install");
const targets_1 = require("./targets");
const package_json_1 = __importDefault(require("../package.json"));
function formatUsage() {
    return [
        "Usage: zigars-mcp [zigars arguments...]",
        "",
        "Example:",
        "  zigars-mcp --workspace /absolute/path/to/zig/project",
        "",
        "@zigars/mcp writes diagnostics to stderr only. stdout is reserved for MCP JSON-RPC.",
    ].join("\n");
}
function signalExitCode(signal) {
    if (!signal) {
        return 1;
    }
    const signalNumber = node_os_1.default.constants.signals[signal];
    return typeof signalNumber === "number" ? 128 + signalNumber : 1;
}
/** Termination signals the launcher relays to the zigars child. */
exports.FORWARDED_SIGNALS = Object.freeze(["SIGINT", "SIGTERM", "SIGHUP"]);
// MCP clients usually stop a server by signalling the process they started,
// which is this launcher. Installing a handler also stops Node from exiting on
// the signal, so the launcher stays up until zigars has exited and reports its
// status instead of leaving an orphaned server behind.
function forwardSignals(child, source, platform) {
    const handlers = exports.FORWARDED_SIGNALS.map((signal) => {
        const handler = () => {
            if (child.exitCode === null && child.signalCode === null) {
                try {
                    // Windows has no POSIX signals: Node rejects SIGHUP there and
                    // terminates the process for SIGTERM, so always send SIGTERM.
                    child.kill(platform === "win32" ? "SIGTERM" : signal);
                }
                catch {
                    // The child exited between the check and the kill.
                }
            }
        };
        source.on(signal, handler);
        return [signal, handler];
    });
    return () => {
        for (const [signal, handler] of handlers) {
            source.removeListener(signal, handler);
        }
    };
}
function waitForChild(child, signalSource, platform) {
    const stopForwarding = forwardSignals(child, signalSource, platform);
    return new Promise((resolve, reject) => {
        child.once("error", reject);
        child.once("exit", (code, signal) => {
            resolve(code ?? signalExitCode(signal));
        });
    }).finally(stopForwarding);
}
async function run(argv, options = {}) {
    const stderr = options.stderr ?? process.stderr;
    const args = Array.isArray(argv) ? argv : [];
    const first = args[0];
    if (first === "--help" || first === "-h") {
        stderr.write(`${formatUsage()}\n`);
        return 0;
    }
    if (first === "--version") {
        stderr.write(`${package_json_1.default.version}\n`);
        return 0;
    }
    try {
        const target = (0, targets_1.resolveHostTarget)({
            platform: options.platform,
            arch: options.arch,
        });
        const zigarsArgs = (0, args_1.normalizeZigarsArgs)(args);
        const executablePath = await (options.installZigars ?? install_1.installZigars)(target, {
            version: package_json_1.default.version,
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
    }
    catch (error) {
        if (error instanceof targets_1.UnsupportedTargetError) {
            stderr.write(`${error.message}\n`);
            return 1;
        }
        stderr.write(`${error instanceof Error ? error.message : String(error)}\n`);
        return 1;
    }
}
function main(argv, options) {
    run(argv, options).then((code) => {
        process.exitCode = code;
    }, (error) => {
        const stderr = options?.stderr ?? process.stderr;
        stderr.write(`${error.message}\n`);
        process.exitCode = 1;
    });
}
