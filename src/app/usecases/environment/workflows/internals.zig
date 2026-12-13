//! Internals of the environment workflows: generated-profile and validation
//! values, toolchain/backend state and compatibility probes, backend install
//! plans and conformance scenarios, workspace JSON loading and artifact
//! writes, version hints, and the JSON comparison helpers the pin checks use.
//! Extracted from workflows.zig so the use-case module stays focused on the
//! tool entrypoints. Leaf layer: it never calls the entrypoints.
const std = @import("std");
const app_context = @import("../../../context.zig");
const support = @import("../../usecase_support.zig");
const backend_catalog = @import("../backend_catalog.zig");

/// Aliases the app context wrapper used by this workflow module.
const App = support.UsecaseApp(app_context.EnvironmentContext);
/// Aliases the structured result type returned by workflow entrypoints.
const Result = support.Result;
const artifacts = support.artifacts;
/// Aliases command execution helpers shared by workflow entrypoints.
const command = support.command;

const argBool = support.argBool;
const argString = support.argString;
/// Aliases the shared command-result serializer for structured payloads.
const commandResultValue = support.commandResultValue;
const invalidArgumentResult = support.invalidArgumentResult;
const ownedString = support.ownedString;
const structured = support.structured;
const toolErrorFromError = support.toolErrorFromError;
const toolTimeout = support.toolTimeout;
const workspacePathErrorResult = support.workspacePathErrorResult;

/// Default workspace path for profile data.
pub const profile_path = ".zigars/profile.json";
/// Default workspace path for toolchain pin data.
pub const toolchain_pin_path = ".zigars/toolchain.json";
/// Tool id of the merged project-profile tool; both modes report it as `kind`.
pub const project_profile_tool = "zigars_project_profile";

/// Serializes generated profile 2 fields into an allocator-owned JSON value; allocation failures propagate.
pub fn generatedProfileV2Value(allocator: std.mem.Allocator, a: *App) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "schema_version", .{ .integer = 2 });
    try obj.put(allocator, "workspace", .{ .string = a.workspace.root });
    try obj.put(allocator, "generated_by", .{ .string = "zigars_project_profile" });
    try obj.put(allocator, "project_type", try projectTypeValue(allocator, a));
    try obj.put(allocator, "toolchain", try profileToolchainValue(allocator, a));
    try obj.put(allocator, "source_sets", try sourceSetsValue(allocator, a));
    try obj.put(allocator, "generated_dirs", try generatedDirsValue(allocator));
    try obj.put(allocator, "targets", try targetsValue(allocator));
    try obj.put(allocator, "tests", try testsValue(allocator, a));
    try obj.put(allocator, "benchmarks", try benchmarksValue(allocator));
    try obj.put(allocator, "public_api", try publicApiPolicyValue(allocator));
    try obj.put(allocator, "ci", try ciPolicyValue(allocator));
    try obj.put(allocator, "lint", try lintPolicyValue(allocator));
    try obj.put(allocator, "perf_budgets", try perfBudgetsValue(allocator));
    try obj.put(allocator, "backends", try profileBackendsValue(allocator, a));
    try obj.put(allocator, "unknowns", try profileUnknownsValue(allocator, a));
    try obj.put(allocator, "verification", try stringArrayValue(allocator, &.{ "zigars_profile_validate", "zig_zls_match_check", "zigars_backend_verify", "zigars_env_pack" }));
    return .{ .object = obj };
}

/// Serializes profile toolchain fields into an allocator-owned JSON value; allocation failures propagate.
fn profileToolchainValue(allocator: std.mem.Allocator, a: *App) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "zig", .{ .string = a.config.zig_path });
    try obj.put(allocator, "zls", .{ .string = a.config.zls_path });
    try obj.put(allocator, "expected_zig_version", firstVersionHint(allocator, a) catch .null);
    try obj.put(allocator, "pin_file", .{ .string = toolchain_pin_path });
    try obj.put(allocator, "manager", .{ .string = "unknown" });
    try obj.put(allocator, "evidence", .{ .string = "runtime configuration plus workspace version hint scan" });
    return .{ .object = obj };
}

/// Serializes project type fields into an allocator-owned JSON value; allocation failures propagate.
fn projectTypeValue(allocator: std.mem.Allocator, a: *App) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    const has_build = workspacePathExists(a, "build.zig");
    const has_src = workspacePathExists(a, "src");
    try obj.put(allocator, "kind", .{ .string = if (has_build)
        "build_script_project"
    else if (has_src)
        "source_tree"
    else
        "unknown" });
    try obj.put(allocator, "artifact_count", .{ .integer = 0 });
    try obj.put(allocator, "module_count", .{ .integer = if (has_src) 1 else 0 });
    try obj.put(allocator, "build_test_count", .{ .integer = 0 });
    try obj.put(allocator, "confidence", .{ .string = if (has_build or has_src) "medium" else "low" });
    return .{ .object = obj };
}

/// Serializes generated dirs fields into an allocator-owned JSON value; allocation failures propagate.
fn generatedDirsValue(allocator: std.mem.Allocator) !std.json.Value {
    var dirs = std.json.Array.init(allocator);
    for ([_][]const u8{ ".zig-cache", ".zigars-cache", "zig-out", "zig-pkg", "coverage" }) |dir| {
        try dirs.append(try ownedString(allocator, dir));
    }
    return .{ .array = dirs };
}

/// Serializes source sets fields into an allocator-owned JSON value; allocation failures propagate.
fn sourceSetsValue(allocator: std.mem.Allocator, a: *App) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var sets = std.json.Array.init(allocator);
    const roots = [_][]const u8{ "src", "lib", "test", "tests" };
    for (roots) |root| {
        if (!workspacePathExists(a, root)) continue;
        var obj = std.json.ObjectMap.empty;
        try obj.put(allocator, "name", .{ .string = if (std.mem.eql(u8, root, "src")) "primary" else root });
        try obj.put(allocator, "path", .{ .string = root });
        try obj.put(allocator, "evidence", .{ .string = "workspace_directory_exists" });
        try obj.put(allocator, "confidence", .{ .string = if (std.mem.eql(u8, root, "src")) "high" else "medium" });
        try sets.append(.{ .object = obj });
    }
    if (sets.items.len == 0 and workspacePathExists(a, "build.zig")) {
        var obj = std.json.ObjectMap.empty;
        try obj.put(allocator, "name", .{ .string = "build_script" });
        try obj.put(allocator, "path", .{ .string = "build.zig" });
        try obj.put(allocator, "evidence", .{ .string = "workspace_file_exists" });
        try obj.put(allocator, "confidence", .{ .string = "medium" });
        try sets.append(.{ .object = obj });
    }
    return .{ .array = sets };
}

/// Serializes tests fields into an allocator-owned JSON value; allocation failures propagate.
fn testsValue(allocator: std.mem.Allocator, a: *App) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var commands = std.json.Array.init(allocator);
    if (workspacePathExists(a, "build.zig")) {
        try commands.append(try commandPolicyValue(allocator, "build_test", "zig build test", "build.zig exists", "high"));
    }
    try commands.append(try commandPolicyValue(allocator, "format_check", "zig fmt --check build.zig build.zig.zon src", "default zigars validation policy", "medium"));
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "commands", .{ .array = commands });
    try obj.put(allocator, "default_gate", .{ .string = "zigars_validate_patch" });
    return .{ .object = obj };
}

/// Serializes command policy fields into an allocator-owned JSON value; allocation failures propagate.
fn commandPolicyValue(allocator: std.mem.Allocator, name: []const u8, command_text: []const u8, evidence: []const u8, confidence: []const u8) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "name", .{ .string = name });
    try obj.put(allocator, "command", .{ .string = command_text });
    try obj.put(allocator, "evidence", .{ .string = evidence });
    try obj.put(allocator, "confidence", .{ .string = confidence });
    return .{ .object = obj };
}

/// Serializes targets fields into an allocator-owned JSON value; allocation failures propagate.
fn targetsValue(allocator: std.mem.Allocator) !std.json.Value {
    return stringArrayValue(allocator, &.{"native"});
}

/// Serializes benchmarks fields into an allocator-owned JSON value; allocation failures propagate.
fn benchmarksValue(allocator: std.mem.Allocator) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "commands", try stringArrayValue(allocator, &.{}));
    try obj.put(allocator, "policy", .{ .string = "unconfigured" });
    return .{ .object = obj };
}

/// Serializes public api policy fields into an allocator-owned JSON value; allocation failures propagate.
fn publicApiPolicyValue(allocator: std.mem.Allocator) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "change_check", .{ .string = "zig_api_check" });
    try obj.put(allocator, "confidence", .{ .string = "advisory" });
    return .{ .object = obj };
}

/// Serializes ci policy fields into an allocator-owned JSON value; allocation failures propagate.
fn ciPolicyValue(allocator: std.mem.Allocator) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "matrix", try stringArrayValue(allocator, &.{"native"}));
    try obj.put(allocator, "artifact_tools", try stringArrayValue(allocator, &.{ "zig_ci_annotations", "zig_junit", "zig_matrix_check" }));
    return .{ .object = obj };
}

/// Serializes lint policy fields into an allocator-owned JSON value; allocation failures propagate.
fn lintPolicyValue(allocator: std.mem.Allocator) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "formatter", .{ .string = "zig_format_check" });
    try obj.put(allocator, "optional_backend", .{ .string = "zlint or zwanzig" });
    try obj.put(allocator, "lint_tools", try stringArrayValue(allocator, &.{ "zig_zlint", "zig_zlint_fix", "zig_zwanzig", "zig_lint_compare", "zig_lint_gate" }));
    try obj.put(allocator, "required", .{ .bool = false });
    return .{ .object = obj };
}

/// Serializes perf budgets fields into an allocator-owned JSON value; allocation failures propagate.
fn perfBudgetsValue(allocator: std.mem.Allocator) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "configured", .{ .bool = false });
    try obj.put(allocator, "evidence_tool", .{ .string = "zig_profile_plan" });
    return .{ .object = obj };
}

/// Serializes profile backends fields into an allocator-owned JSON value; allocation failures propagate.
fn profileBackendsValue(allocator: std.mem.Allocator, a: *App) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "zig", try profileBackendValue(allocator, "zig", false, a.config.zig_path));
    try obj.put(allocator, "zls", try profileBackendValue(allocator, "zls", true, a.config.zls_path));
    try obj.put(allocator, "zlint", try profileBackendValue(allocator, "zlint", true, a.config.zlint_path));
    try obj.put(allocator, "zwanzig", try profileBackendValue(allocator, "zwanzig", true, a.config.zwanzig_path));
    try obj.put(allocator, "zflame", try profileBackendValue(allocator, "zflame", true, a.config.zflame_path));
    try obj.put(allocator, "diff_folded", try profileBackendValue(allocator, "diff-folded", true, a.config.diff_folded_path));
    return .{ .object = obj };
}

/// Serializes profile backend fields into an allocator-owned JSON value; allocation failures propagate.
fn profileBackendValue(allocator: std.mem.Allocator, name: []const u8, optional: bool, path: []const u8) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "name", .{ .string = name });
    try obj.put(allocator, "optional", .{ .bool = optional });
    try obj.put(allocator, "path", .{ .string = path });
    try obj.put(allocator, "required_for_release_claims", .{ .bool = !optional });
    return .{ .object = obj };
}

/// Serializes profile unknowns fields into an allocator-owned JSON value; allocation failures propagate.
pub fn profileUnknownsValue(allocator: std.mem.Allocator, a: *App) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var unknowns = std.json.Array.init(allocator);
    if (!workspacePathExists(a, ".zigversion") and !workspacePathExists(a, ".tool-versions") and !workspacePathExists(a, "mise.toml")) {
        try unknowns.append(try unknownValue(allocator, "toolchain_pin", "no explicit Zig/ZLS pin file was detected", "zig_toolchain_pin"));
    }
    try unknowns.append(try unknownValue(allocator, "release_backend_claims", "optional backend support claims require project policy", "zigars_backend_conformance"));
    try unknowns.append(try unknownValue(allocator, "performance_budgets", "performance budgets are not inferred from source layout", "zig_profile_plan"));
    return .{ .array = unknowns };
}

/// Serializes unknown fields into an allocator-owned JSON value; allocation failures propagate.
fn unknownValue(allocator: std.mem.Allocator, key: []const u8, reason: []const u8, verification: []const u8) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "key", .{ .string = key });
    try obj.put(allocator, "reason", .{ .string = reason });
    try obj.put(allocator, "verification", .{ .string = verification });
    return .{ .object = obj };
}

/// Serializes detected facts fields into an allocator-owned JSON value; allocation failures propagate.
pub fn detectedFactsValue(allocator: std.mem.Allocator, a: *App) !std.json.Value {
    var facts = std.json.Array.init(allocator);
    if (workspacePathExists(a, "build.zig")) try facts.append(try factValue(allocator, "build_file", "build.zig", "workspace_file", "high"));
    if (workspacePathExists(a, "build.zig.zon")) try facts.append(try factValue(allocator, "package_file", "build.zig.zon", "workspace_file", "high"));
    if (workspacePathExists(a, "src")) try facts.append(try factValue(allocator, "source_root", "src", "workspace_directory", "high"));
    return .{ .array = facts };
}

/// Serializes inferred policy fields into an allocator-owned JSON value; allocation failures propagate.
pub fn inferredPolicyValue(allocator: std.mem.Allocator) !std.json.Value {
    var policies = std.json.Array.init(allocator);
    try policies.append(try factValue(allocator, "default_validation", "zigars_validate_patch", "zigars_policy", "medium"));
    try policies.append(try factValue(allocator, "generated_dirs", ".zig-cache,.zigars-cache,zig-out,coverage", "zigars_policy", "high"));
    return .{ .array = policies };
}

/// Serializes validate profile fields into an allocator-owned JSON value; allocation failures propagate.
pub fn validateProfileValue(allocator: std.mem.Allocator, profile: std.json.Value) !std.json.Value {
    // Reject incompatible inputs early so callers get a precise failure reason.
    var findings = std.json.Array.init(allocator);
    var valid = true;
    if (profile != .object) {
        valid = false;
        try findings.append(try findingValue(allocator, "schema.root", "error", "profile must be a JSON object", "provide an object with schema_version=2"));
    } else {
        const obj = profile.object;
        const version = obj.get("schema_version") orelse .null;
        if (version != .integer or version.integer != 2) {
            valid = false;
            try findings.append(try findingValue(allocator, "schema.schema_version", "error", "profile schema_version must be integer 2", "regenerate with zigars_project_profile"));
        }
        const required = [_][]const u8{ "toolchain", "source_sets", "generated_dirs", "targets", "tests", "backends", "verification" };
        for (required) |field| {
            if (obj.get(field) == null) {
                valid = false;
                // The finding borrows rule and message, and it is serialized
                // after this returns, so they must not be freed here.
                const rule = try std.fmt.allocPrint(allocator, "schema.{s}", .{field});
                const message = try std.fmt.allocPrint(allocator, "missing required profile field `{s}`", .{field});
                try findings.append(try findingValue(allocator, rule, "error", message, "regenerate or import a complete v2 profile"));
            }
        }
        if (obj.get("unknowns") == null) {
            try findings.append(try findingValue(allocator, "schema.unknowns", "warning", "profile does not expose unresolved ambiguity", "add an unknowns array, even when empty"));
        }
    }
    var out = std.json.ObjectMap.empty;
    errdefer out.deinit(allocator);
    try out.put(allocator, "valid", .{ .bool = valid });
    try out.put(allocator, "schema_version", .{ .integer = 2 });
    try out.put(allocator, "findings", .{ .array = findings });
    try out.put(allocator, "finding_count", .{ .integer = @intCast(findings.items.len) });
    try out.put(allocator, "evidence_source", .{ .string = "profile_json_shape" });
    try out.put(allocator, "confidence", .{ .string = "high" });
    return .{ .object = out };
}

/// Serializes finding fields into an allocator-owned JSON value; allocation failures propagate.
fn findingValue(allocator: std.mem.Allocator, rule: []const u8, severity: []const u8, message: []const u8, recommendation: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "source", .{ .string = "zigars_profile_validate" });
    try obj.put(allocator, "rule", .{ .string = rule });
    try obj.put(allocator, "severity", .{ .string = severity });
    try obj.put(allocator, "message", .{ .string = message });
    try obj.put(allocator, "confidence", .{ .string = "high" });
    try obj.put(allocator, "recommended_cross_check", .{ .string = recommendation });
    return .{ .object = obj };
}

/// Serializes toolchain state fields into an allocator-owned JSON value; allocation failures propagate.
pub fn toolchainStateValue(allocator: std.mem.Allocator, a: *App, probe: bool, include_hashes: bool, timeout_ms: i64) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "zig", try executableStateValue(allocator, a, "zig", a.config.zig_path, &.{ a.config.zig_path, "version" }, probe, include_hashes, timeout_ms));
    try obj.put(allocator, "zls", try executableStateValue(allocator, a, "zls", a.config.zls_path, &.{ a.config.zls_path, "--version" }, probe, include_hashes, timeout_ms));
    return .{ .object = obj };
}

/// Serializes backend states fields into an allocator-owned JSON value; allocation failures propagate.
pub fn backendStatesValue(allocator: std.mem.Allocator, a: *App, selected: []const u8, probe: bool, include_hashes: bool, timeout_ms: i64) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var array = std.json.Array.init(allocator);
    for (backend_catalog.backends) |entry| {
        if (!backendSelected(selected, entry.name)) continue;
        const path = configuredBackendPath(a, entry.name);
        const argv = if (std.mem.eql(u8, entry.name, "zig"))
            [2][]const u8{ path, "version" }
        else if (std.mem.eql(u8, entry.name, "zls"))
            [2][]const u8{ path, "--version" }
        else
            [2][]const u8{ path, "--help" };
        try array.append(try executableStateValue(allocator, a, entry.name, path, &argv, probe, include_hashes, timeout_ms));
    }
    return .{ .array = array };
}

/// Serializes executable state fields into an allocator-owned JSON value; allocation failures propagate.
fn executableStateValue(allocator: std.mem.Allocator, a: *App, name: []const u8, path: []const u8, argv: []const []const u8, probe: bool, include_hashes: bool, timeout_ms: i64) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "name", .{ .string = name });
    try obj.put(allocator, "path", .{ .string = path });
    try obj.put(allocator, "probe_argv", try support.argvValue(allocator, argv));
    if (include_hashes) {
        try obj.put(allocator, "sha256", try executableHashValue(allocator, a, path));
    } else {
        try obj.put(allocator, "sha256", .null);
    }
    if (probe) {
        const result = support.runCommand(allocator, a, argv, timeout_ms) catch |err| {
            // A cancelled call ends here; the adapter renders it.
            if (err == error.Cancelled) return error.Cancelled;
            try obj.put(allocator, "available", .{ .bool = false });
            try obj.put(allocator, "status", .{ .string = command.errorKind(err) });
            try obj.put(allocator, "version", .null);
            try obj.put(allocator, "probe_error", .{ .string = @errorName(err) });
            return .{ .object = obj };
        };
        defer result.deinit(allocator);
        try obj.put(allocator, "available", .{ .bool = result.succeeded() });
        try obj.put(allocator, "status", .{ .string = if (result.succeeded()) "available" else "probe_failed" });
        try obj.put(allocator, "version", try trimmedOutputValue(allocator, result));
        try obj.put(allocator, "probe", try commandResultValue(allocator, name, argv, a.workspace.root, timeout_ms, result));
    } else {
        try obj.put(allocator, "available", .null);
        try obj.put(allocator, "status", .{ .string = "not_probed" });
        try obj.put(allocator, "version", .null);
    }
    return .{ .object = obj };
}

/// Serializes the Zig/ZLS version match report data into an allocator-owned JSON value; allocation failures propagate.
pub fn compatibilityValue(allocator: std.mem.Allocator, a: *App, probe: bool, timeout_ms: i64) !std.json.Value {
    return compatibilityValueWithProbe(allocator, a, probe, timeout_ms, "zig_zls_compatibility");
}

/// Serializes a named Zig/ZLS version match report data into an allocator-owned JSON value; allocation failures propagate.
pub fn compatibilityValueWithKind(allocator: std.mem.Allocator, a: *App, args: ?std.json.Value, kind: []const u8) !std.json.Value {
    return compatibilityValueWithProbe(allocator, a, argBool(args, "probe_backends", true), toolTimeout(a, args), kind);
}

/// Serializes a probed Zig/ZLS version match report data into an allocator-owned JSON value; allocation failures propagate.
fn compatibilityValueWithProbe(allocator: std.mem.Allocator, a: *App, probe: bool, timeout_ms: i64, kind: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const zig_version = if (probe) probeVersion(allocator, a, &.{ a.config.zig_path, "version" }, timeout_ms) catch null else null;
    defer if (zig_version) |value| allocator.free(value);
    const zls_version = if (probe) probeVersion(allocator, a, &.{ a.config.zls_path, "--version" }, timeout_ms) catch null else null;
    defer if (zls_version) |value| allocator.free(value);
    const status = compatibilityStatus(zig_version, zls_version);
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = kind });
    try obj.put(allocator, "zig_path", .{ .string = a.config.zig_path });
    try obj.put(allocator, "zls_path", .{ .string = a.config.zls_path });
    // The probed versions are freed when this function returns, so the result
    // carries its own copies.
    try obj.put(allocator, "zig_version", if (zig_version) |value| .{ .string = try allocator.dupe(u8, value) } else .null);
    try obj.put(allocator, "zls_version", if (zls_version) |value| .{ .string = try allocator.dupe(u8, value) } else .null);
    try obj.put(allocator, "match", .{ .bool = std.mem.eql(u8, status, "match") });
    try obj.put(allocator, "status", .{ .string = status });
    try obj.put(allocator, "pairing", try zlsPairingValue(allocator, zig_version));
    try obj.put(allocator, "project_version_hints", try projectVersionHintsValue(allocator, a));
    try obj.put(allocator, "confidence", .{ .string = if (probe and zig_version != null and zls_version != null) "medium" else "low" });
    try obj.put(allocator, "limitations", .{ .string = "ZLS version strings are not standardized; this check compares parsed major.minor release prefixes and project hints only. " ++ backend_catalog.zls_pairing_rule });
    try obj.put(allocator, "resolution", .{ .string = try compatibilityResolution(allocator, status, zig_version, zls_version) });
    return .{ .object = obj };
}

/// Serializes the validated ZLS pairing for the probed Zig release: the shared
/// release line, the ZLS release zigars CI validates on it, and whether the
/// Zig release is inside the supported window. Fields are null when the Zig
/// version is unknown; allocation failures propagate.
pub fn zlsPairingValue(allocator: std.mem.Allocator, zig_version: ?[]const u8) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    const pairing = if (zig_version) |value| backend_catalog.zlsPairingFor(value) else null;
    const zig_known = if (zig_version) |value| parseVersionPrefix(value) != null else false;
    try obj.put(allocator, "rule", .{ .string = backend_catalog.zls_pairing_rule });
    try obj.put(allocator, "supported_zig_window", try stringArrayValue(allocator, &backend_catalog.supported_zig_window));
    try obj.put(allocator, "zig_in_supported_window", if (zig_known) .{ .bool = pairing != null } else .null);
    if (pairing) |value| {
        try obj.put(allocator, "expected_zls_line", .{ .string = try std.fmt.allocPrint(allocator, "{s}.x", .{value.line}) });
        try obj.put(allocator, "validated_zls_version", .{ .string = value.zls_version });
        try obj.put(allocator, "validated_zig_version", .{ .string = value.zig_version });
    } else {
        try obj.put(allocator, "expected_zls_line", .null);
        try obj.put(allocator, "validated_zls_version", .null);
        try obj.put(allocator, "validated_zig_version", .null);
    }
    return .{ .object = obj };
}

/// Builds the caller-owned resolution for a Zig/ZLS compatibility status,
/// naming the ZLS release that pairs with the probed Zig when it is known.
pub fn compatibilityResolution(allocator: std.mem.Allocator, status: []const u8, zig_version: ?[]const u8, zls_version: ?[]const u8) ![]const u8 {
    const generic = "Install matching Zig/ZLS release lines (ZLS " ++ backend_catalog.zls_pairings[0].zls_version ++ " for Zig 0.17.x, ZLS " ++ backend_catalog.zls_pairings[1].zls_version ++ " for Zig 0.16.x) or pin both in .zigars/toolchain.json and your dev environment.";
    const zig = zig_version orelse return allocator.dupe(u8, generic);
    if (parseVersionPrefix(zig) == null) return allocator.dupe(u8, generic);
    const pairing = backend_catalog.zlsPairingFor(zig) orelse return std.fmt.allocPrint(
        allocator,
        "Zig {s} is outside the supported window (" ++ backend_catalog.supported_zig_window_text ++ "); select Zig {s} with ZLS {s}, or a Zig 0.16.x release with ZLS {s}, and pass both paths to zigars.",
        .{ zig, backend_catalog.supported_zig_version, backend_catalog.zls_pairings[0].zls_version, backend_catalog.zls_pairings[1].zls_version },
    );
    if (std.mem.eql(u8, status, "match")) return std.fmt.allocPrint(
        allocator,
        "Zig {s} and ZLS {s} share the {s}.x release line; no change needed. Pin both in .zigars/toolchain.json to keep them together.",
        .{ zig, zls_version orelse "unknown", pairing.line },
    );
    return std.fmt.allocPrint(
        allocator,
        "Zig {s} pairs with ZLS {s}.x (zigars CI validates ZLS {s}); install that ZLS release and restart zigars with --zls-path pointing at it, or pin both in .zigars/toolchain.json.",
        .{ zig, pairing.line, pairing.zls_version },
    );
}

/// Serializes explicit pin fields into an allocator-owned JSON value; allocation failures propagate.
pub fn explicitPinValue(allocator: std.mem.Allocator, a: *App, args: ?std.json.Value) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "schema_version", .{ .integer = 1 });
    try obj.put(allocator, "workspace", .{ .string = a.workspace.root });
    try obj.put(allocator, "zig", try pinEntryValue(allocator, "zig", a.config.zig_path, argString(args, "zig_version")));
    try obj.put(allocator, "zls", try pinEntryValue(allocator, "zls", a.config.zls_path, argString(args, "zls_version")));
    try obj.put(allocator, "zlint", try pinEntryValue(allocator, "zlint", a.config.zlint_path, argString(args, "zlint_version")));
    try obj.put(allocator, "zwanzig", try pinEntryValue(allocator, "zwanzig", a.config.zwanzig_path, argString(args, "zwanzig_version")));
    try obj.put(allocator, "zflame", try pinEntryValue(allocator, "zflame", a.config.zflame_path, argString(args, "zflame_version")));
    try obj.put(allocator, "diff_folded", try pinEntryValue(allocator, "diff-folded", a.config.diff_folded_path, argString(args, "diff_folded_version")));
    try obj.put(allocator, "verification", try stringArrayValue(allocator, &.{ "zig_toolchain_pin_check", "zig_zls_match_check", "zigars_backend_verify" }));
    return .{ .object = obj };
}

/// Serializes pin entry fields into an allocator-owned JSON value; allocation failures propagate.
fn pinEntryValue(allocator: std.mem.Allocator, name: []const u8, path: []const u8, version: ?[]const u8) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "name", .{ .string = name });
    try obj.put(allocator, "path", .{ .string = path });
    if (version) |value| try obj.put(allocator, "version", .{ .string = value }) else try obj.put(allocator, "version", .null);
    try obj.put(allocator, "source", .{ .string = if (version != null) "explicit_argument" else "runtime_path_only" });
    return .{ .object = obj };
}

/// Serializes backend install plan fields into an allocator-owned JSON value; allocation failures propagate.
pub fn backendInstallPlanValue(allocator: std.mem.Allocator, entry: backend_catalog.Backend, manager: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "backend", .{ .string = entry.name });
    try obj.put(allocator, "optional", .{ .bool = entry.optional });
    try obj.put(allocator, "path_flag", .{ .string = entry.path_flag });
    try obj.put(allocator, "compatibility", .{ .string = entry.compatibility });
    try obj.put(allocator, "install_strategy", .{ .string = entry.install_strategy });
    try obj.put(allocator, "commands", try setupCommandsValue(allocator, entry.name, manager));
    try obj.put(allocator, "verify", try stringArrayValue(allocator, entry.verify));
    return .{ .object = obj };
}

/// Serializes setup commands fields into an allocator-owned JSON value; allocation failures propagate.
fn setupCommandsValue(allocator: std.mem.Allocator, backend: []const u8, manager: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var commands = std.json.Array.init(allocator);
    const zig_version = backend_catalog.supported_zig_version;
    const zls_version = backend_catalog.zls_pairings[0].zls_version;
    if (std.mem.eql(u8, backend, "zig")) {
        if (std.mem.eql(u8, manager, "zvm")) {
            try commands.append(try ownedString(allocator, "zvm install " ++ zig_version));
            try commands.append(try ownedString(allocator, "zvm use " ++ zig_version));
        } else if (std.mem.eql(u8, manager, "mise")) {
            try commands.append(try ownedString(allocator, "mise use zig@" ++ zig_version));
        } else if (std.mem.eql(u8, manager, "asdf")) {
            try commands.append(try ownedString(allocator, "asdf install zig " ++ zig_version));
            try commands.append(try ownedString(allocator, "asdf set zig " ++ zig_version));
        } else {
            try commands.append(try ownedString(allocator, "install Zig " ++ zig_version ++ " (or the project's Zig 0.16.x release) with your project-approved version manager"));
        }
    } else if (std.mem.eql(u8, backend, "zls")) {
        if (std.mem.eql(u8, manager, "mise")) {
            try commands.append(try ownedString(allocator, "mise use zls@" ++ zls_version));
        } else if (std.mem.eql(u8, manager, "asdf")) {
            try commands.append(try ownedString(allocator, "asdf install zls " ++ zls_version));
            try commands.append(try ownedString(allocator, "asdf set zls " ++ zls_version));
        } else {
            try commands.append(try ownedString(allocator, "install ZLS " ++ zls_version ++ " for Zig 0.17.x (ZLS " ++ backend_catalog.zls_pairings[1].zls_version ++ " for a Zig 0.16.x project) from https://github.com/zigtools/zls/releases, then pass its absolute path to zigars with --zls-path"));
        }
    } else {
        const command_text = try std.fmt.allocPrint(allocator, "pin {s} in the project dev shell or CI image, then pass its absolute path to zigars", .{backend});
        try commands.append(.{ .string = command_text });
    }
    return .{ .array = commands };
}

/// Serializes conformance scenarios fields into an allocator-owned JSON value; allocation failures propagate.
pub fn conformanceScenariosValue(allocator: std.mem.Allocator, selected: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var scenarios = std.json.Array.init(allocator);
    const rows = [_]struct { backend: []const u8, scenario: []const u8, evidence: []const u8 }{
        .{ .backend = "zls", .scenario = "zls_document_symbols", .evidence = "MCP document symbol response and backend version/hash" },
        .{ .backend = "zlint", .scenario = "zlint_diagnostics_json", .evidence = "normalized ZLint diagnostics" },
        .{ .backend = "zlint", .scenario = "zlint_sarif_export", .evidence = "SARIF converted from normalized ZLint diagnostics" },
        .{ .backend = "zlint", .scenario = "zlint_rule_catalog", .evidence = "ZLint rule metadata" },
        .{ .backend = "zlint", .scenario = "zlint_fix_preview", .evidence = "apply-gated ZLint fix plan" },
        .{ .backend = "zwanzig", .scenario = "zwanzig_lint_json", .evidence = "JSON lint output" },
        .{ .backend = "zwanzig", .scenario = "zwanzig_lint_sarif", .evidence = "SARIF lint output" },
        .{ .backend = "zwanzig", .scenario = "zwanzig_analysis_graphs_cfg", .evidence = "DOT graph artifact" },
        .{ .backend = "zflame", .scenario = "zflame_recursive_folded_svg", .evidence = "SVG artifact with sha256" },
        .{ .backend = "diff_folded", .scenario = "diff_folded_recursive_svg_intermediate", .evidence = "folded diff and SVG artifacts" },
    };
    for (rows) |row| {
        if (!backendSelected(selected, row.backend)) continue;
        var obj = std.json.ObjectMap.empty;
        try obj.put(allocator, "backend", .{ .string = row.backend });
        try obj.put(allocator, "name", .{ .string = row.scenario });
        try obj.put(allocator, "evidence", .{ .string = row.evidence });
        try obj.put(allocator, "status", .{ .string = "planned" });
        try scenarios.append(.{ .object = obj });
    }
    return .{ .array = scenarios };
}

/// Serializes backend evidence pack fields into an allocator-owned JSON value; allocation failures propagate.
pub fn backendEvidencePackValue(a: *App, allocator: std.mem.Allocator, input: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const loaded = loadWorkspaceJson(a, allocator, input) catch |err| switch (err) {
        error.FileNotFound => return unavailableEvidencePackValue(allocator, input),
        else => return unavailableEvidencePackValue(allocator, input),
    };
    defer loaded.deinit(allocator);
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zigars_backend_evidence_pack" });
    try obj.put(allocator, "schema_version", .{ .integer = 1 });
    try obj.put(allocator, "input", .{ .string = input });
    try obj.put(allocator, "available", .{ .bool = true });
    try obj.put(allocator, "report_kind", jsonObjectString(loaded.value, "kind"));
    try obj.put(allocator, "result", jsonObjectString(loaded.value, "result"));
    try obj.put(allocator, "source_commit", jsonObjectString(loaded.value, "source_commit"));
    try obj.put(allocator, "report", support.cloneValue(allocator, loaded.value) catch return error.OutOfMemory);
    try obj.put(allocator, "limitations", .{ .string = "Evidence pack preserves the report; consumers must inspect scenario statuses before treating backend support as release evidence." });
    return .{ .object = obj };
}

/// Serializes unavailable evidence pack fields into an allocator-owned JSON value; allocation failures propagate.
fn unavailableEvidencePackValue(allocator: std.mem.Allocator, input: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zigars_backend_evidence_pack" });
    try obj.put(allocator, "schema_version", .{ .integer = 1 });
    try obj.put(allocator, "input", .{ .string = input });
    try obj.put(allocator, "available", .{ .bool = false });
    try obj.put(allocator, "status", .{ .string = "missing_report" });
    try obj.put(allocator, "resolution", .{ .string = "Run .github/scripts/backend-conformance.sh or pass input to an existing conformance report, then rerun with apply=true to export evidence." });
    return .{ .object = obj };
}

/// Carries loaded json data across use case and port boundaries.
pub const LoadedJson = struct {
    value: std.json.Value,
    parsed: ?std.json.Parsed(std.json.Value) = null,
    owned: bool = false,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: LoadedJson, allocator: std.mem.Allocator) void {
        if (self.parsed) |parsed| {
            var mutable = parsed;
            mutable.deinit();
        } else if (self.owned) {
            support.deinitOwnedValue(allocator, self.value);
        }
    }
};

/// Serializes load content fields into an allocator-owned JSON value; allocation failures propagate.
pub fn loadContentValue(allocator: std.mem.Allocator, tool_name: []const u8, content: []const u8) !LoadedJson {
    _ = tool_name;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, content, .{});
    errdefer parsed.deinit();
    return .{ .value = parsed.value, .parsed = parsed };
}

/// Parses json content input using caller-provided storage; malformed input and allocation failures propagate.
pub fn parseJsonContent(allocator: std.mem.Allocator, tool_name: []const u8, field: []const u8, content: []const u8) !std.json.Value {
    _ = field;
    const loaded = try loadContentValue(allocator, tool_name, content);
    defer loaded.deinit(allocator);
    return support.cloneValue(allocator, loaded.value);
}

/// Reads workspace json data from the provided context without taking ownership of inputs.
pub fn loadWorkspaceJson(a: *App, allocator: std.mem.Allocator, path: []const u8) !LoadedJson {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const bytes = a.workspace.readFileAlloc(a.io, path, 2 * 1024 * 1024) catch |err| switch (err) {
        error.FileNotFound => return error.FileNotFound,
        else => return err,
    };
    defer allocator.free(bytes);
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch return error.InvalidJson;
    errdefer parsed.deinit();
    return .{ .value = parsed.value, .parsed = parsed };
}

/// Extracts json load error result data from JSON input without taking ownership of borrowed values.
pub fn jsonLoadErrorResult(a: *App, allocator: std.mem.Allocator, tool_name: []const u8, path: []const u8, err: anyerror) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return switch (err) {
        error.PathOutsideWorkspace, error.PathTooLong, error.EmptyPath, error.UnsafeWindowsPath => workspacePathErrorResult(a, allocator, tool_name, path, err),
        error.InvalidJson => invalidArgumentResult(allocator, tool_name, "path", "valid JSON file", "invalid_json", "Pass a valid JSON file path inside the workspace."),
        else => toolErrorFromError(allocator, .{
            .tool = tool_name,
            .operation = "read_json",
            .phase = "workspace_read",
            .code = "read_failed",
            .category = "filesystem",
            .resolution = "Confirm the JSON file exists inside the workspace and is below zigars' bounded read limit.",
            .details = &.{.{ .key = "path", .value = .{ .string = path } }},
        }, err),
    };
}

/// Implements artifact write error result workflow logic using caller-owned inputs.
pub fn artifactWriteErrorResult(allocator: std.mem.Allocator, tool_name: []const u8, path: []const u8, err: anyerror) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return toolErrorFromError(allocator, .{
        .tool = tool_name,
        .operation = "write_artifact",
        .phase = "apply_artifact",
        .code = "artifact_write_failed",
        .category = "filesystem",
        .resolution = "Confirm the output path is inside the workspace and writable, then retry with apply=true.",
        .details = &.{.{ .key = "path", .value = .{ .string = path } }},
    }, err);
}

/// Parses content error input using caller-provided storage; malformed input and allocation failures propagate.
pub fn parseContentError(allocator: std.mem.Allocator, tool_name: []const u8, content: []const u8, err: anyerror) !Result {
    _ = content;
    return invalidArgumentResult(allocator, tool_name, "content", "valid JSON object", if (err == error.InvalidJson) "invalid_json" else @errorName(err), "Pass a JSON object produced by zigars_profile_bootstrap or zigars_project_profile.");
}

/// Implements missing profile validation workflow logic using caller-owned inputs.
pub fn missingProfileValidation(allocator: std.mem.Allocator, tool_name: []const u8, path: []const u8) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var validation = std.json.ObjectMap.empty;
    try validation.put(allocator, "valid", .{ .bool = false });
    try validation.put(allocator, "findings", try singleFindingArray(allocator, "schema.profile_file", "error", "profile file is missing", "run zigars_profile_bootstrap then zigars_profile_import"));
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = tool_name });
    try obj.put(allocator, "path", .{ .string = path });
    try obj.put(allocator, "validation", .{ .object = validation });
    return structured(allocator, .{ .object = obj });
}

/// Implements missing profile read workflow logic using caller-owned inputs.
pub fn missingProfileRead(allocator: std.mem.Allocator, path: []const u8) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = project_profile_tool });
    try obj.put(allocator, "mode", .{ .string = "read" });
    try obj.put(allocator, "exists", .{ .bool = false });
    try obj.put(allocator, "path", .{ .string = path });
    try obj.put(allocator, "profile", .null);
    try obj.put(allocator, "resolution", .{ .string = "Run zigars_profile_bootstrap, review unknowns, then zigars_profile_import with apply=true." });
    return structured(allocator, .{ .object = obj });
}

/// Implements single finding array workflow logic using caller-owned inputs.
fn singleFindingArray(allocator: std.mem.Allocator, rule: []const u8, severity: []const u8, message: []const u8, recommendation: []const u8) !std.json.Value {
    var array = std.json.Array.init(allocator);
    try array.append(try findingValue(allocator, rule, severity, message, recommendation));
    return .{ .array = array };
}

/// Implements missing pin check workflow logic using caller-owned inputs.
pub fn missingPinCheck(allocator: std.mem.Allocator, input: []const u8) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_toolchain_pin_check" });
    try obj.put(allocator, "input", .{ .string = input });
    try obj.put(allocator, "ok", .{ .bool = false });
    try obj.put(allocator, "status", .{ .string = "pin_missing" });
    try obj.put(allocator, "resolution", .{ .string = "Run zig_toolchain_pin with apply=true after choosing explicit expected versions." });
    return structured(allocator, .{ .object = obj });
}

/// Builds preimage identity metadata for the requested workspace path.
pub fn preimageIdentityForPath(a: *App, allocator: std.mem.Allocator, path: []const u8) !std.json.Value {
    // Normalize and constrain path handling here before any downstream filesystem action.
    const bytes = a.workspace.readFileAlloc(a.io, path, 16 * 1024 * 1024) catch |err| switch (err) {
        error.FileNotFound => return preimageValue(allocator, false, 0, ""),
        else => return preimageValue(allocator, false, 0, ""),
    };
    defer allocator.free(bytes);
    // The hash is owned by the returned value, which is serialized after this
    // returns, so it must not be freed here.
    const hash = artifacts.sha256Hex(allocator, bytes) catch return error.OutOfMemory;
    return preimageValue(allocator, true, bytes.len, hash);
}

/// Serializes preimage fields into an allocator-owned JSON value; allocation failures propagate.
fn preimageValue(allocator: std.mem.Allocator, exists: bool, bytes: usize, sha256: []const u8) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "exists", .{ .bool = exists });
    try obj.put(allocator, "bytes", .{ .integer = @intCast(bytes) });
    if (exists) try obj.put(allocator, "sha256", .{ .string = sha256 }) else try obj.put(allocator, "sha256", .null);
    return .{ .object = obj };
}

/// Serializes artifact preview identity fields into an allocator-owned JSON value; allocation failures propagate.
pub fn artifactPreviewIdentityValue(allocator: std.mem.Allocator, a: *App, path: []const u8, bytes: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const resolved = a.workspace.resolveOutput(path) catch path;
    defer if (resolved.ptr != path.ptr) a.workspace.allocator.free(resolved);
    // `identity.sha256` moves into the returned value; it is not freed here.
    const identity = try artifacts.identityFromBytes(allocator, path, resolved, bytes);
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "path", .{ .string = path });
    try obj.put(allocator, "bytes", .{ .integer = @intCast(bytes.len) });
    try obj.put(allocator, "sha256", .{ .string = identity.sha256 });
    return .{ .object = obj };
}

/// Writes and register artifact fields to the provided JSON stream and propagates writer failures.
pub fn writeAndRegisterArtifact(a: *App, allocator: std.mem.Allocator, path: []const u8, bytes: []const u8, producer: []const u8, artifact_kind: []const u8, backend_name: []const u8, notes: []const u8) !?[]const u8 {
    a.workspace.putFile(path, bytes) catch return error.WriteFailed;
    const artifact_abs = try a.workspace.resolveOutput(path);
    defer a.workspace.allocator.free(artifact_abs);
    const identity = try artifacts.identityFromBytes(allocator, path, artifact_abs, bytes);
    defer allocator.free(identity.sha256);
    // Registry indexing is best-effort provenance; the file is already written,
    // so a record failure is returned for the result to report, not raised.
    return support.recordWrittenArtifactBestEffort(a, allocator, .{
        .identity = identity,
        .provenance = .{
            .producer = producer,
            .artifact_kind = artifact_kind,
            .backend_name = backend_name,
            .notes = notes,
            .toolchain = .{
                .zig_path = a.config.zig_path,
                .zls_path = a.config.zls_path,
                .zflame_path = a.config.zflame_path,
                .diff_folded_path = a.config.diff_folded_path,
            },
        },
        .indexed_at_unix_ms = support.unixMs(a),
    }, bytes);
}

/// Serializes command result probe fields into an allocator-owned JSON value; allocation failures propagate.
pub fn commandResultProbeValue(allocator: std.mem.Allocator, name: []const u8, a: *App, argv: []const []const u8, timeout_ms: i64, result: command.RunResult) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "name", .{ .string = name });
    try obj.put(allocator, "ok", .{ .bool = result.succeeded() });
    try obj.put(allocator, "command", try commandResultValue(allocator, name, argv, a.workspace.root, timeout_ms, result));
    return .{ .object = obj };
}

/// Serializes command error probe fields into an allocator-owned JSON value; allocation failures propagate.
pub fn commandErrorProbeValue(allocator: std.mem.Allocator, name: []const u8, argv: []const []const u8, err: anyerror) !std.json.Value {
    // A cancelled call is not a failed probe: the adapter renders it.
    if (err == error.Cancelled) return error.Cancelled;
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "name", .{ .string = name });
    try obj.put(allocator, "ok", .{ .bool = false });
    try obj.put(allocator, "argv", try support.argvValue(allocator, argv));
    try obj.put(allocator, "error_kind", .{ .string = command.errorKind(err) });
    try obj.put(allocator, "error", .{ .string = @errorName(err) });
    return .{ .object = obj };
}

/// Serializes zvm plan fields into an allocator-owned JSON value; allocation failures propagate.
pub fn zvmPlanValue(allocator: std.mem.Allocator, kind: []const u8, zvm_path: []const u8, version: []const u8, argv: []const []const u8, description: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = kind });
    try obj.put(allocator, "zvm_path", .{ .string = zvm_path });
    try obj.put(allocator, "version", .{ .string = version });
    try obj.put(allocator, "argv", try support.argvValue(allocator, argv));
    try obj.put(allocator, "description", .{ .string = description });
    try obj.put(allocator, "plan_only", .{ .bool = true });
    try obj.put(allocator, "mutates_environment", .{ .bool = false });
    try obj.put(allocator, "requires_user_execution", .{ .bool = true });
    try obj.put(allocator, "verification", try stringArrayValue(allocator, &.{ "zigars_zvm_probe", "zig_zls_match_check", "zig_toolchain_pin_check" }));
    return .{ .object = obj };
}

/// Implements default dev env output workflow logic using caller-owned inputs.
pub fn defaultDevEnvOutput(kind: []const u8) []const u8 {
    if (std.mem.eql(u8, kind, "asdf")) return ".zigars-cache/dev-env/.tool-versions";
    if (std.mem.eql(u8, kind, "nix")) return ".zigars-cache/dev-env/flake.nix";
    if (std.mem.eql(u8, kind, "devcontainer")) return ".zigars-cache/dev-env/devcontainer.json";
    if (std.mem.eql(u8, kind, "github-actions")) return ".zigars-cache/dev-env/github-actions.yml";
    return ".zigars-cache/dev-env/mise.toml";
}

/// Implements dev env content workflow logic using caller-owned inputs.
pub fn devEnvContent(allocator: std.mem.Allocator, a: *App, kind: []const u8) ![]u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const version = versionFromHints(a) orelse backend_catalog.supported_zig_version;
    if (std.mem.eql(u8, kind, "asdf")) return std.fmt.allocPrint(allocator, "zig {s}\n", .{version});
    if (std.mem.eql(u8, kind, "nix")) return std.fmt.allocPrint(allocator,
        \\{{
        \\  description = "zigars pinned Zig environment";
        \\  outputs = {{ self, nixpkgs }}: {{}};
        \\}}
        \\
    , .{});
    if (std.mem.eql(u8, kind, "devcontainer")) return std.fmt.allocPrint(allocator,
        \\{{"name":"zigars","features":{{}},"customizations":{{"zigars":{{"zig_version":"{s}"}}}}}}
        \\
    , .{version});
    if (std.mem.eql(u8, kind, "github-actions")) return std.fmt.allocPrint(allocator,
        \\name: zigars
        \\on: [push, pull_request]
        \\jobs:
        \\  test:
        \\    runs-on: ubuntu-latest
        \\    steps:
        \\      - uses: actions/checkout@v4
        \\      - run: zig build test
        \\        env:
        \\          ZIG_VERSION: "{s}"
        \\
    , .{version});
    return std.fmt.allocPrint(allocator, "[tools]\nzig = \"{s}\"\n", .{version});
}

/// Implements version from hints workflow logic using caller-owned inputs.
fn versionFromHints(a: *App) ?[]const u8 {
    _ = a;
    return null;
}

/// Implements first version hint workflow logic using caller-owned inputs.
fn firstVersionHint(allocator: std.mem.Allocator, a: *App) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var hints = std.json.Array.init(allocator);
    tryAppendVersionHint(allocator, &hints, a, ".zigversion", "zig", ".zigversion");
    tryAppendToolVersionsHint(allocator, &hints, a);
    tryAppendMiseHint(allocator, &hints, a);
    tryAppendBuildZonMinimumHint(allocator, &hints, a);
    if (hints.items.len == 0) return .null;
    const first = hints.items[0].object.get("version") orelse return .null;
    return support.cloneValue(allocator, first);
}

/// Serializes project version hints fields into an allocator-owned JSON value; allocation failures propagate.
fn projectVersionHintsValue(allocator: std.mem.Allocator, a: *App) !std.json.Value {
    var hints = std.json.Array.init(allocator);
    tryAppendVersionHint(allocator, &hints, a, ".zigversion", "zig", ".zigversion");
    tryAppendToolVersionsHint(allocator, &hints, a);
    tryAppendMiseHint(allocator, &hints, a);
    tryAppendBuildZonMinimumHint(allocator, &hints, a);
    return .{ .array = hints };
}

/// Appends a single-value version hint read from `path` (e.g. .zigversion).
/// Best-effort: a missing/unreadable file or any allocation failure is silently
/// skipped so version-hint collection never fails the calling workflow. The
/// reads stay inside the workspace sandbox and are size-bounded.
fn tryAppendVersionHint(allocator: std.mem.Allocator, hints: *std.json.Array, a: *App, path: []const u8, tool: []const u8, source: []const u8) void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const bytes = a.workspace.readFileAlloc(a.io, path, 128 * 1024) catch return;
    defer allocator.free(bytes);
    const trimmed = std.mem.trim(u8, bytes, " \t\r\n\"");
    if (trimmed.len == 0) return;
    var obj = std.json.ObjectMap.empty;
    obj.put(allocator, "tool", .{ .string = tool }) catch return;
    obj.put(allocator, "version", .{ .string = allocator.dupe(u8, trimmed) catch return }) catch return;
    obj.put(allocator, "source", .{ .string = source }) catch return;
    obj.put(allocator, "path", .{ .string = path }) catch return;
    hints.append(.{ .object = obj }) catch return;
}

/// Implements try append tool versions hint workflow logic using caller-owned inputs.
fn tryAppendToolVersionsHint(allocator: std.mem.Allocator, hints: *std.json.Array, a: *App) void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const bytes = a.workspace.readFileAlloc(a.io, ".tool-versions", 256 * 1024) catch return;
    defer allocator.free(bytes);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var parts = std.mem.tokenizeAny(u8, line, " \t");
        const tool = parts.next() orelse continue;
        const version = parts.next() orelse continue;
        if (!std.mem.eql(u8, tool, "zig") and !std.mem.eql(u8, tool, "zls")) continue;
        var obj = std.json.ObjectMap.empty;
        obj.put(allocator, "tool", .{ .string = tool }) catch return;
        obj.put(allocator, "version", .{ .string = allocator.dupe(u8, version) catch return }) catch return;
        obj.put(allocator, "source", .{ .string = ".tool-versions" }) catch return;
        obj.put(allocator, "path", .{ .string = ".tool-versions" }) catch return;
        hints.append(.{ .object = obj }) catch return;
    }
}

/// Implements try append mise hint workflow logic using caller-owned inputs.
fn tryAppendMiseHint(allocator: std.mem.Allocator, hints: *std.json.Array, a: *App) void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const bytes = a.workspace.readFileAlloc(a.io, "mise.toml", 256 * 1024) catch return;
    defer allocator.free(bytes);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (!std.mem.startsWith(u8, line, "zig")) continue;
        const equals = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const value = std.mem.trim(u8, line[equals + 1 ..], " \t\r\n\"");
        if (value.len == 0) continue;
        var obj = std.json.ObjectMap.empty;
        obj.put(allocator, "tool", .{ .string = "zig" }) catch return;
        obj.put(allocator, "version", .{ .string = allocator.dupe(u8, value) catch return }) catch return;
        obj.put(allocator, "source", .{ .string = "mise.toml" }) catch return;
        obj.put(allocator, "path", .{ .string = "mise.toml" }) catch return;
        hints.append(.{ .object = obj }) catch return;
        return;
    }
}

/// Implements try append build zon minimum hint workflow logic using caller-owned inputs.
fn tryAppendBuildZonMinimumHint(allocator: std.mem.Allocator, hints: *std.json.Array, a: *App) void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const bytes = a.workspace.readFileAlloc(a.io, "build.zig.zon", 256 * 1024) catch return;
    defer allocator.free(bytes);
    if (std.mem.indexOf(u8, bytes, ".minimum_zig_version")) |index| {
        const tail = bytes[index..@min(bytes.len, index + 256)];
        const quote = std.mem.indexOfScalar(u8, tail, '"') orelse return;
        const rest = tail[quote + 1 ..];
        const end = std.mem.indexOfScalar(u8, rest, '"') orelse return;
        const version = rest[0..end];
        if (version.len == 0) return;
        var obj = std.json.ObjectMap.empty;
        obj.put(allocator, "tool", .{ .string = "zig" }) catch return;
        obj.put(allocator, "version", .{ .string = allocator.dupe(u8, version) catch return }) catch return;
        obj.put(allocator, "source", .{ .string = "build.zig.zon minimum_zig_version" }) catch return;
        obj.put(allocator, "path", .{ .string = "build.zig.zon" }) catch return;
        hints.append(.{ .object = obj }) catch return;
    }
}

/// Parses the leading major.minor from a version string, returning null on any
/// malformed input. Uses checked arithmetic so an oversized numeric component
/// yields null instead of an integer-overflow panic in ReleaseSafe.
pub fn parseVersionPrefix(value: []const u8) ?[2]u32 {
    // Normalize input here so downstream paths can rely on validated shape.
    var major: u32 = 0;
    var minor: u32 = 0;
    var seen_digit = false;
    var index: usize = 0;
    while (index < value.len and std.ascii.isDigit(value[index])) : (index += 1) {
        seen_digit = true;
        const digit: u32 = value[index] - '0';
        major = std.math.add(u32, std.math.mul(u32, major, 10) catch return null, digit) catch return null;
    }
    if (!seen_digit or index >= value.len or value[index] != '.') return null;
    index += 1;
    seen_digit = false;
    while (index < value.len and std.ascii.isDigit(value[index])) : (index += 1) {
        seen_digit = true;
        const digit: u32 = value[index] - '0';
        minor = std.math.add(u32, std.math.mul(u32, minor, 10) catch return null, digit) catch return null;
    }
    if (!seen_digit) return null;
    return .{ major, minor };
}

/// Serializes toolchain pins fields into an allocator-owned JSON value; allocation failures propagate.
pub fn toolchainPinsValue(allocator: std.mem.Allocator, a: *App) !std.json.Value {
    const loaded = loadWorkspaceJson(a, allocator, toolchain_pin_path) catch |err| switch (err) {
        error.FileNotFound => return .null,
        else => return .null,
    };
    defer loaded.deinit(allocator);
    return support.cloneValue(allocator, loaded.value);
}

/// Implements probe version workflow logic using caller-owned inputs.
fn probeVersion(allocator: std.mem.Allocator, a: *App, argv: []const []const u8, timeout_ms: i64) ![]u8 {
    const result = try support.runCommand(allocator, a, argv, timeout_ms);
    defer result.deinit(allocator);
    if (!result.succeeded()) return error.ProbeFailed;
    const raw = if (result.stdout.len > 0) result.stdout else result.stderr;
    return allocator.dupe(u8, std.mem.trim(u8, raw, " \t\r\n"));
}

/// Classifies the Zig and ZLS versions as a match, warning, or unknown status.
pub fn compatibilityStatus(zig_version: ?[]const u8, zls_version: ?[]const u8) []const u8 {
    const zig = zig_version orelse return "unknown";
    const zls = zls_version orelse return "unknown";
    const zig_prefix = parseVersionPrefix(zig) orelse return "unknown";
    const zls_prefix = parseVersionPrefix(zls) orelse return "unknown";
    if (zig_prefix[0] == zls_prefix[0] and zig_prefix[1] == zls_prefix[1]) return "match";
    return "mismatch";
}

/// Serializes executable hash fields into an allocator-owned JSON value; allocation failures propagate.
/// The returned string is owned by the caller's allocator.
pub fn executableHashValue(allocator: std.mem.Allocator, a: *App, path: []const u8) !std.json.Value {
    if (!std.fs.path.isAbsolute(path)) return .null;
    const bytes = a.workspace.readFileAlloc(a.io, path, 64 * 1024 * 1024) catch return .null;
    defer allocator.free(bytes);
    return .{ .string = try artifacts.sha256Hex(allocator, bytes) };
}

/// Serializes trimmed output fields into an allocator-owned JSON value; allocation failures propagate.
fn trimmedOutputValue(allocator: std.mem.Allocator, result: command.RunResult) !std.json.Value {
    const raw = if (result.stdout.len > 0) result.stdout else result.stderr;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return .null;
    return .{ .string = try allocator.dupe(u8, trimmed) };
}

/// Implements configured backend path workflow logic using caller-owned inputs.
fn configuredBackendPath(a: *App, name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "zig")) return a.config.zig_path;
    if (std.mem.eql(u8, name, "zls")) return a.config.zls_path;
    if (std.mem.eql(u8, name, "zlint")) return a.config.zlint_path;
    if (std.mem.eql(u8, name, "zwanzig")) return a.config.zwanzig_path;
    if (std.mem.eql(u8, name, "zflame")) return a.config.zflame_path;
    return a.config.diff_folded_path;
}

/// Normalizes backend name data into the representation consumed by this workflow.
pub fn normalizeBackendName(raw: []const u8) []const u8 {
    if (std.mem.eql(u8, raw, "diff-folded")) return "diff_folded";
    return raw;
}

/// Implements backend selected workflow logic using caller-owned inputs.
pub fn backendSelected(selected: []const u8, name: []const u8) bool {
    if (std.mem.eql(u8, selected, "all")) return true;
    if (std.mem.eql(u8, selected, name)) return true;
    if (std.mem.eql(u8, selected, "diff_folded") and std.mem.eql(u8, name, "diff-folded")) return true;
    if (std.mem.eql(u8, selected, "diff_folded") and std.mem.eql(u8, name, "diff_folded")) return true;
    return false;
}

/// Implements compare pin field workflow logic using caller-owned inputs.
pub fn comparePinField(allocator: std.mem.Allocator, mismatches: *std.json.Array, pin: std.json.Value, env: std.json.Value, pin_field: []const u8, env_path: []const u8) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const expected = nestedString(pin, pin_field, "version") orelse return;
    const actual = dottedString(env, env_path) orelse return;
    if (std.mem.eql(u8, expected, actual)) return;
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "tool", .{ .string = pin_field });
    try obj.put(allocator, "expected", .{ .string = expected });
    try obj.put(allocator, "actual", .{ .string = actual });
    try mismatches.append(.{ .object = obj });
}

/// Implements nested string workflow logic using caller-owned inputs.
pub fn nestedString(value: std.json.Value, object_name: []const u8, field: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const child = value.object.get(object_name) orelse return null;
    if (child != .object) return null;
    const field_value = child.object.get(field) orelse return null;
    if (field_value != .string) return null;
    return field_value.string;
}

/// Implements dotted string workflow logic using caller-owned inputs.
pub fn dottedString(value: std.json.Value, path: []const u8) ?[]const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var current = value;
    var parts = std.mem.splitScalar(u8, path, '.');
    while (parts.next()) |part| {
        if (current != .object) return null;
        current = current.object.get(part) orelse return null;
    }
    if (current != .string) return null;
    return current.string;
}

/// Implements object field workflow logic using caller-owned inputs.
pub fn objectField(value: std.json.Value, field: []const u8) ?std.json.Value {
    if (value != .object) return null;
    return value.object.get(field);
}

/// Serializes json values equal data into an allocator-owned JSON value; allocation failures propagate.
pub fn jsonValuesEqual(left: ?std.json.Value, right: ?std.json.Value) bool {
    if (left == null and right == null) return true;
    if (left == null or right == null) return false;
    return std.meta.eql(left.?, right.?);
}

/// Extracts json object string data from JSON input without taking ownership of borrowed values.
pub fn jsonObjectString(value: std.json.Value, key: []const u8) std.json.Value {
    if (value != .object) return .null;
    const field = value.object.get(key) orelse return .null;
    if (field != .string) return .null;
    return .{ .string = field.string };
}

/// Implements profile exists workflow logic using caller-owned inputs.
pub fn profileExists(a: *App) bool {
    return workspacePathExists(a, profile_path);
}

/// Reports whether the requested workspace path exists.
pub fn workspacePathExists(a: *App, path: []const u8) bool {
    return a.workspace.exists(a.allocator, path, false);
}

/// Serializes fact fields into an allocator-owned JSON value; allocation failures propagate.
pub fn factValue(allocator: std.mem.Allocator, key: []const u8, value: []const u8, source: []const u8, confidence: []const u8) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "key", .{ .string = key });
    try obj.put(allocator, "value", .{ .string = value });
    try obj.put(allocator, "source", .{ .string = source });
    try obj.put(allocator, "confidence", .{ .string = confidence });
    return .{ .object = obj };
}

/// Serializes question fields into an allocator-owned JSON value; allocation failures propagate.
pub fn questionValue(allocator: std.mem.Allocator, id: []const u8, prompt: []const u8, next_tool: []const u8) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "id", .{ .string = id });
    try obj.put(allocator, "prompt", .{ .string = prompt });
    try obj.put(allocator, "required_for_determinism", .{ .bool = false });
    try obj.put(allocator, "next_tool", .{ .string = next_tool });
    return .{ .object = obj };
}

/// Serializes string array fields into an allocator-owned JSON value; allocation failures propagate.
pub fn stringArrayValue(allocator: std.mem.Allocator, values: []const []const u8) !std.json.Value {
    var array = std.json.Array.init(allocator);
    errdefer array.deinit();
    for (values) |value| try array.append(.{ .string = value });
    return .{ .array = array };
}
