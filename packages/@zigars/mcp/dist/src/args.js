"use strict";
Object.defineProperty(exports, "__esModule", { value: true });
exports.VALUE_TAKING_FLAGS = void 0;
exports.hasTransport = hasTransport;
exports.normalizeZigarsArgs = normalizeZigarsArgs;
// Every zigars server flag that consumes the next argv entry as its value
// (src/bootstrap/config.zig). `--transport` is handled by hasTransport. Keep
// this list in sync with the server's usage text; test/args.test.ts compares
// it against src/bootstrap/config.zig when the repository checkout is present.
exports.VALUE_TAKING_FLAGS = new Set([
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
function hasTransport(args) {
    for (let i = 0; i < args.length; i++) {
        const arg = args[i];
        if (exports.VALUE_TAKING_FLAGS.has(arg)) {
            i++;
            continue;
        }
        if (arg === "--transport" || arg.startsWith("--transport=")) {
            return true;
        }
    }
    return false;
}
function normalizeZigarsArgs(args) {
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
