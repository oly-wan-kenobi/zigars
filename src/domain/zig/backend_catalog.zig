//! Static backend catalog: per-backend metadata used by setup advisories and
//! the zigars_doctor probe. All data is comptime-constant; no allocation.
const backend_contracts = @import("backend_contracts.zig");
const parser_toolchain = @import("parser_toolchain.zig");

/// Zig release zigars is built with and recommends for projects. Projects on
/// any `supported_zig_window` release remain supported.
pub const supported_zig_version = "0.17.1";

/// Project Zig releases zigars supports, oldest first.
pub const supported_zig_window = parser_toolchain.supported_window;

/// One-line description of the supported window for prose and resolutions.
pub const supported_zig_window_text = parser_toolchain.supported_window_text;

/// A Zig release line and the ZLS release that zigars CI validates with it.
pub const ZlsPairing = struct {
    /// Shared major.minor release line, e.g. `0.17`.
    line: []const u8,
    /// Zig release validated on this line.
    zig_version: []const u8,
    /// ZLS release validated on this line.
    zls_version: []const u8,
};

/// Validated Zig/ZLS pairings, newest first: one per supported release line.
/// The ZLS versions match the pins in tools/release/real_backend_pins.json.
pub const zls_pairings = [_]ZlsPairing{
    .{ .line = "0.17", .zig_version = supported_zig_version, .zls_version = "0.17.0" },
    .{ .line = "0.16", .zig_version = "0.16.0", .zls_version = "0.16.1" },
};

/// ZLS releases track Zig by major.minor; one sentence for prose and resolutions.
pub const zls_pairing_rule = "ZLS tracks Zig by major.minor release: ZLS 0.17.x pairs with Zig 0.17.x and ZLS 0.16.x with Zig 0.16.x.";

/// Returns the validated pairing whose release line matches the major.minor of
/// a Zig or ZLS version, or null when the version is unparsable or outside the
/// supported window.
pub fn zlsPairingFor(version: []const u8) ?ZlsPairing {
    const minor = parser_toolchain.parseMajorMinor(version) orelse return null;
    for (zls_pairings) |pairing| {
        const line = parser_toolchain.parseMajorMinor(pairing.line) orelse continue;
        if (line[0] == minor[0] and line[1] == minor[1]) return pairing;
    }
    return null;
}

const zig_compatibility = supported_zig_window_text ++ " are supported; Zig " ++ supported_zig_version ++ " is recommended (zigars itself is built with it), and zigars CI also validates Zig " ++ zls_pairings[1].zig_version;
const zls_compatibility = zls_pairing_rule ++ " zigars CI validates ZLS " ++ zls_pairings[0].zls_version ++ " with Zig " ++ zls_pairings[0].zig_version ++ " and ZLS " ++ zls_pairings[1].zls_version ++ " with Zig " ++ zls_pairings[1].zig_version ++ ".";
const zls_install_strategy = "Install the ZLS release that pairs with the project Zig (ZLS " ++ zls_pairings[0].zls_version ++ " for Zig 0.17.x, ZLS " ++ zls_pairings[1].zls_version ++ " for Zig 0.16.x); pin it in the project dev shell or CI image and pass --zls-path. For zigars release validation, .github/scripts/setup-real-backends.sh downloads both pinned ZLS releases listed in tools/release/real_backend_pins.json.";

/// Installation and probe metadata for one backend exposed in setup catalogs.
///
/// All slice fields are string literals; no ownership transfer occurs.
/// `tools` is the set of MCP tool names enabled by this backend.
/// `probe_argv` is the argv used by zigars_doctor to check availability.
/// `verify` lists manual smoke commands for human operators.
pub const Backend = struct {
    name: []const u8,
    optional: bool,
    path_flag: []const u8,
    default_path: []const u8,
    purpose: []const u8,
    compatibility: []const u8,
    install_strategy: []const u8,
    tools: []const []const u8,
    probe_argv: []const []const u8,
    verify: []const []const u8,
};

/// Resolved executable paths forwarded from server config into catalog rendering.
///
/// Defaults match the PATH-relative names used in probe_argv; callers override
/// per-backend when an explicit flag or config key is provided.
pub const Paths = struct {
    zig_path: []const u8 = "zig",
    zls_path: []const u8 = "zls",
    zlint_path: []const u8 = "zlint",
    zwanzig_path: []const u8 = "zwanzig",
    zflame_path: []const u8 = "zflame",
    diff_folded_path: []const u8 = "diff-folded",
};

/// Ordered list of all backends known to zigars.
///
/// Index 0 is always the required zig backend; subsequent entries are optional.
/// The order is stable and referenced by the zigars_doctor tool.
pub const backends = [_]Backend{
    .{
        .name = "zig",
        .optional = false,
        .path_flag = backend_contracts.BackendId.zig.pathFlag(),
        .default_path = backend_contracts.BackendId.zig.defaultPath(),
        .purpose = "required Zig compiler and formatter backend",
        .compatibility = zig_compatibility,
        .install_strategy = "Install with a version manager or package manager that can pin Zig " ++ supported_zig_version ++ " (or the project's Zig 0.16.x release); pass an absolute path in CI and MCP client config.",
        .tools = &.{ "zig_build", "zig_test", "zig_check", "zig_format", "zig_env", "zig_targets" },
        .probe_argv = backend_contracts.zig_probe_argv[0..],
        .verify = &.{ "zig version", "zig env", "zigars_doctor {\"probe_backends\":true}" },
    },
    .{
        .name = "zls",
        .optional = true,
        .path_flag = backend_contracts.BackendId.zls.pathFlag(),
        .default_path = backend_contracts.BackendId.zls.defaultPath(),
        .purpose = "language-server-backed diagnostics, symbols, hover, references, completion, rename, and code actions",
        .compatibility = zls_compatibility,
        .install_strategy = zls_install_strategy,
        .tools = &.{ "zig_diagnostics", "zig_hover", "zig_definition", "zig_references", "zig_completion", "zig_rename", "zig_code_actions" },
        .probe_argv = backend_contracts.zls_probe_argv[0..],
        .verify = &.{ "zls --version", "zigars_doctor {\"probe_backends\":true}" },
    },
    .{
        .name = backend_contracts.BackendId.zlint.name(),
        .optional = true,
        .path_flag = backend_contracts.BackendId.zlint.pathFlag(),
        .default_path = backend_contracts.BackendId.zlint.defaultPath(),
        .purpose = "optional ZLint diagnostics, AST reference evidence, apply-gated fixes, rule catalog, and SARIF conversion backend",
        .compatibility = "ZLint CLI that accepts --format json for diagnostics; --print-ast and --fix enable richer references and source fixes, while --rules is treated as optional when absent",
        .install_strategy = "Pin a zlint executable in the project toolchain, dev shell, or CI image and pass --zlint-path; zigars does not install it automatically.",
        .tools = &.{ "zig_zlint", "zig_zlint_sarif", "zig_zlint_rules", "zig_zlint_fix" },
        .probe_argv = backend_contracts.zlint_probe_argv[0..],
        .verify = backend_contracts.zlint_verify[0..],
    },
    .{
        .name = backend_contracts.BackendId.zwanzig.name(),
        .optional = true,
        .path_flag = backend_contracts.BackendId.zwanzig.pathFlag(),
        .default_path = backend_contracts.BackendId.zwanzig.defaultPath(),
        .purpose = "optional lint, SARIF, rule listing, and analysis graph backend",
        .compatibility = "build with the same Zig release used by the workspace when source builds are required",
        .install_strategy = "Pin a zwanzig executable in the project toolchain, dev shell, or CI image; for zigars release validation, use tools/release/real_backend_pins.json and .github/scripts/setup-real-backends.sh.",
        .tools = &.{ "zig_lint", "zig_lint_sarif", "zig_lint_rules", "zig_analysis_graphs" },
        .probe_argv = backend_contracts.zwanzig_probe_argv[0..],
        .verify = backend_contracts.zwanzig_verify[0..],
    },
    .{
        .name = backend_contracts.BackendId.zflame.name(),
        .optional = true,
        .path_flag = backend_contracts.BackendId.zflame.pathFlag(),
        .default_path = backend_contracts.BackendId.zflame.defaultPath(),
        .purpose = "optional canonical flamegraph SVG renderer for externally captured profiler data",
        .compatibility = backend_contracts.zflame_compatibility_baseline,
        .install_strategy = "Pin a zflame executable in the project toolchain, dev shell, or CI image; for zigars release validation, build the repo-pinned source with .github/scripts/setup-real-backends.sh.",
        .tools = &.{ "zig_flamegraph", "zig_flamegraph_diff" },
        .probe_argv = backend_contracts.zflame_probe_argv[0..],
        .verify = backend_contracts.zflame_verify[0..],
    },
    .{
        .name = backend_contracts.BackendId.diff_folded.name(),
        .optional = true,
        .path_flag = backend_contracts.BackendId.diff_folded.pathFlag(),
        .default_path = backend_contracts.BackendId.diff_folded.defaultPath(),
        .purpose = "optional folded-stack differ used before zflame renders differential flamegraphs",
        .compatibility = backend_contracts.diff_folded_compatibility_baseline,
        .install_strategy = "Pin a diff-folded executable beside zflame when differential flamegraphs are part of the project workflow; the zigars release-validation pin is documented in tools/release/real_backend_pins.json.",
        .tools = &.{"zig_flamegraph_diff"},
        .probe_argv = backend_contracts.diff_folded_probe_argv[0..],
        .verify = backend_contracts.diff_folded_verify[0..],
    },
};
