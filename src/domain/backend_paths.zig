//! Executable policy for optional backends that tools run per call (ZVM,
//! profilers, debuggers, fuzzers, binary tools, QEMU, flash tools).
//!
//! zigars runs only executables chosen when the server starts: the dedicated
//! path flags (`--zig-path`, `--zls-path`, ...), `--backend-path <name>=<path>`
//! for the backends listed in `known_names`, and `--extra-zig-path` for extra
//! Zig toolchains. A backend without a `--backend-path` entry runs under its
//! default name, which the OS resolves through the server's startup PATH.
//!
//! Tools keep their per-call path arguments (for example `lldb_path`) for
//! compatibility, but a value is accepted only when it equals the configured
//! path for that backend. Any other value is refused, so a caller can never
//! make zigars run a program the operator did not configure. This module is
//! pure: callers turn a refusal into their own error shape.
const std = @import("std");

/// Startup flag that configures one backend executable (`name=path`).
pub const flag = "--backend-path";
/// Startup flag that adds one Zig toolchain for zig_matrix_check.
pub const extra_zig_flag = "--extra-zig-path";

/// One operator-configured backend executable. Slices are borrowed from the
/// caller (bootstrap owns them for the server lifetime).
pub const Entry = struct {
    name: []const u8,
    path: []const u8,
};

/// Backend names `--backend-path` accepts. Each name is also the default
/// executable name used when no path is configured.
pub const known_names = [_][]const u8{
    "zvm",
    "samply",
    "tracy-capture",
    "lldb",
    "heaptrack",
    "valgrind",
    "afl-fuzz",
    "llvm-objdump",
    "llvm-dwarfdump",
    "llvm-symbolizer",
    "qemu-aarch64",
    "qemu-arm",
    "qemu-riscv64",
    "qemu-riscv32",
    "qemu-x86_64",
    "qemu-system",
    "probe-rs",
    "openocd",
    "pyocd",
    "picotool",
};

/// Flash backends `zig_flash_plan` may name in `flash_tool`.
pub const flash_tools = [_][]const u8{ "probe-rs", "openocd", "pyocd", "picotool" };

/// Default flash backend for `zig_flash_plan`.
pub const default_flash_tool = "probe-rs";

/// Errors for a malformed or unknown `--backend-path` value.
pub const SpecError = error{
    /// Not `<name>=<path>`, or the name or path is empty.
    InvalidBackendPath,
    /// The name is not in `known_names`.
    UnknownBackend,
};

/// Parses one `--backend-path` value. The returned entry borrows `spec`.
pub fn parseSpec(spec: []const u8) SpecError!Entry {
    const eq = std.mem.indexOfScalar(u8, spec, '=') orelse return error.InvalidBackendPath;
    const name = spec[0..eq];
    const path = spec[eq + 1 ..];
    if (name.len == 0 or path.len == 0) return error.InvalidBackendPath;
    if (!isKnown(name)) return error.UnknownBackend;
    return .{ .name = name, .path = path };
}

/// True when `name` is a backend `--backend-path` can configure.
pub fn isKnown(name: []const u8) bool {
    return containsName(&known_names, name);
}

/// Returns the configured executable for `name`: the last `--backend-path`
/// entry for it, or the name itself (resolved through PATH by the OS).
pub fn configuredPath(entries: []const Entry, name: []const u8) []const u8 {
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, entries[i].name, name)) return entries[i].path;
    }
    return name;
}

/// Returns the executable to run for backend `name`. With no per-call value
/// this is the configured path. A per-call value is accepted only when it
/// equals the configured path; otherwise null (the caller reports a refusal).
pub fn resolve(entries: []const Entry, name: []const u8, requested: ?[]const u8) ?[]const u8 {
    const configured = configuredPath(entries, name);
    const value = requested orelse return configured;
    return if (std.mem.eql(u8, value, configured)) configured else null;
}

/// The flash backend a `flash_tool` value selects and the executable to run.
pub const FlashChoice = struct {
    name: []const u8,
    path: []const u8,
};

/// Resolves `zig_flash_plan`'s `flash_tool`: either a name from
/// `flash_tools` or the configured path of one of them. The executable is
/// always the configured one. Returns null for anything else.
pub fn resolveFlashTool(entries: []const Entry, requested: ?[]const u8) ?FlashChoice {
    const value = requested orelse default_flash_tool;
    for (flash_tools) |name| {
        const configured = configuredPath(entries, name);
        if (std.mem.eql(u8, value, name) or std.mem.eql(u8, value, configured)) {
            return .{ .name = name, .path = configured };
        }
    }
    return null;
}

/// True when `candidate` is one of the Zig toolchains configured at startup:
/// `--zig-path` or an `--extra-zig-path` entry.
pub fn isConfiguredToolchain(zig_path: []const u8, extra_zig_paths: []const []const u8, candidate: []const u8) bool {
    if (std.mem.eql(u8, candidate, zig_path)) return true;
    return containsName(extra_zig_paths, candidate);
}

/// Exact-match membership test over a string list.
fn containsName(names: []const []const u8, name: []const u8) bool {
    for (names) |candidate| {
        if (std.mem.eql(u8, candidate, name)) return true;
    }
    return false;
}
