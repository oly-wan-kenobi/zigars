//! Environment, backend, profile, and trust-report workflows.
//!
//! These workflows inspect configuration and optional backend state while
//! keeping generated artifacts and profile mutations behind explicit policies.
const std = @import("std");
const app_context = @import("../../context.zig");
const ports = @import("../../ports.zig");
const support = @import("../usecase_support.zig");
const backend_catalog = @import("backend_catalog.zig");
const project_intelligence = @import("../validation/project_intelligence.zig");

/// Aliases the app context wrapper used by this workflow module.
pub const App = support.UsecaseApp(app_context.EnvironmentContext);
/// Aliases the structured result type returned by workflow entrypoints.
pub const Result = support.Result;
const artifacts = support.artifacts;

const argBool = support.argBool;
const argString = support.argString;
const invalidArgumentResult = support.invalidArgumentResult;
const missingArgumentResult = support.missingArgumentResult;
const ownedString = support.ownedString;
const structured = support.structured;
const toolErrorFromError = support.toolErrorFromError;
const toolTimeout = support.toolTimeout;
const workspacePathErrorResult = support.workspacePathErrorResult;

/// Default workspace path for profile data.
const profile_path = internals.profile_path;
/// Default workspace path for toolchain pin data.
const toolchain_pin_path = internals.toolchain_pin_path;
/// Default workspace path for env pack data.
const env_pack_path = ".zigars-cache/env/pack.json";
/// Default workspace path for backend evidence data.
const backend_evidence_path = ".zigars-cache/backend-conformance/evidence-pack.json";
/// Default workspace path for backend report data.
const backend_report_path = ".zigars-cache/backend-conformance/report.json";

const guidance_elicitation_reason = "Advisory guidance tools do not issue MCP elicitation/create; questions are returned directly for deterministic clients.";

// Declarations extracted to workflows/internals.zig, aliased so call sites stay unchanged.
const internals = @import("workflows/internals.zig");
const generatedProfileV2Value = internals.generatedProfileV2Value;
const profileUnknownsValue = internals.profileUnknownsValue;
const detectedFactsValue = internals.detectedFactsValue;
const inferredPolicyValue = internals.inferredPolicyValue;
const validateProfileValue = internals.validateProfileValue;
const toolchainStateValue = internals.toolchainStateValue;
const backendStatesValue = internals.backendStatesValue;
const compatibilityValue = internals.compatibilityValue;
const compatibilityValueWithKind = internals.compatibilityValueWithKind;
const zlsPairingValue = internals.zlsPairingValue;
const compatibilityResolution = internals.compatibilityResolution;
const explicitPinValue = internals.explicitPinValue;
const backendInstallPlanValue = internals.backendInstallPlanValue;
const conformanceScenariosValue = internals.conformanceScenariosValue;
const backendEvidencePackValue = internals.backendEvidencePackValue;
const LoadedJson = internals.LoadedJson;
const loadContentValue = internals.loadContentValue;
const parseJsonContent = internals.parseJsonContent;
const loadWorkspaceJson = internals.loadWorkspaceJson;
const jsonLoadErrorResult = internals.jsonLoadErrorResult;
const artifactWriteErrorResult = internals.artifactWriteErrorResult;
const parseContentError = internals.parseContentError;
const missingProfileValidation = internals.missingProfileValidation;
const missingProfileRead = internals.missingProfileRead;
const missingPinCheck = internals.missingPinCheck;
const preimageIdentityForPath = internals.preimageIdentityForPath;
const artifactPreviewIdentityValue = internals.artifactPreviewIdentityValue;
const writeAndRegisterArtifact = internals.writeAndRegisterArtifact;
const commandResultProbeValue = internals.commandResultProbeValue;
const commandErrorProbeValue = internals.commandErrorProbeValue;
const zvmPlanValue = internals.zvmPlanValue;
const defaultDevEnvOutput = internals.defaultDevEnvOutput;
const devEnvContent = internals.devEnvContent;
const parseVersionPrefix = internals.parseVersionPrefix;
const toolchainPinsValue = internals.toolchainPinsValue;
const compatibilityStatus = internals.compatibilityStatus;
const normalizeBackendName = internals.normalizeBackendName;
const backendSelected = internals.backendSelected;
const comparePinField = internals.comparePinField;
const nestedString = internals.nestedString;
const dottedString = internals.dottedString;
const objectField = internals.objectField;
const jsonValuesEqual = internals.jsonValuesEqual;
const jsonObjectString = internals.jsonObjectString;
const profileExists = internals.profileExists;
const workspacePathExists = internals.workspacePathExists;
const factValue = internals.factValue;
const questionValue = internals.questionValue;
const stringArrayValue = internals.stringArrayValue;

/// Executes `zigars_setup_guidance`: advisory setup questions for
/// topic=setup (default: profile, backend, and toolchain questions),
/// topic=profile (profile and toolchain-pin questions), or topic=backend
/// (optional-backend questions). The profile question is added whenever no
/// project profile exists. Unknown topics are structured argument errors.
pub fn zigarsSetupGuidance(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    const topic = argString(args, "topic") orelse "setup";
    const known = std.mem.eql(u8, topic, "setup") or std.mem.eql(u8, topic, "profile") or std.mem.eql(u8, topic, "backend");
    if (!known) return invalidArgumentResult(allocator, "zigars_setup_guidance", "topic", "one of setup, profile, backend", topic, "Set topic to setup (all setup questions), profile (profile and toolchain pin), or backend (optional backends), or omit it.");
    return guidanceResult(a, allocator, topic);
}

/// Builds the advisory guidance payload for one validated topic.
fn guidanceResult(a: *App, allocator: std.mem.Allocator, topic: []const u8) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const tool_name = "zigars_setup_guidance";
    const all_topics = std.mem.eql(u8, topic, "setup");
    var questions = std.json.Array.init(allocator);
    var unknowns = std.json.Array.init(allocator);
    var detected = std.json.Array.init(allocator);

    try detected.append(try factValue(allocator, "workspace", a.workspace.root, "runtime_config", "high"));
    if (profileExists(a)) {
        try detected.append(try factValue(allocator, "profile", profile_path, "workspace_file", "high"));
    } else {
        try unknowns.append(try ownedString(allocator, "project profile has not been written"));
        try questions.append(try questionValue(allocator, "profile_policy", "Which source roots, test commands, target matrix, CI policy, and lint policy should be persisted in .zigars/profile.json?", "zigars_profile_bootstrap then zigars_profile_import apply=true"));
    }

    if (all_topics or std.mem.eql(u8, topic, "backend")) {
        try questions.append(try questionValue(allocator, "optional_backends", "Which optional backends should be claimed as supported for this project: zls, zlint, zwanzig, zflame, diff-folded, or none?", "zigars_backend_verify and zigars_backend_conformance"));
        try questions.append(try questionValue(allocator, "backend_paths", "Are backend paths expected to come from PATH, a dev shell, CI image, or checked-in setup artifacts?", "zigars_backend_install_plan"));
    }
    if (all_topics or std.mem.eql(u8, topic, "profile")) {
        try questions.append(try questionValue(allocator, "toolchain_pin", "Should Zig/ZLS versions be pinned from the currently active tools, explicit versions, or existing project files such as .zigversion and .tool-versions?", "zig_zls_match_check then zig_toolchain_pin"));
    }

    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = tool_name });
    try obj.put(allocator, "topic", .{ .string = topic });
    try obj.put(allocator, "detected_facts", .{ .array = detected });
    try obj.put(allocator, "questions", .{ .array = questions });
    try obj.put(allocator, "unknowns", .{ .array = unknowns });
    try obj.put(allocator, "blocks_noninteractive_flow", .{ .bool = false });
    try support.putElicitationUnavailable(allocator, &obj, guidance_elicitation_reason);
    try obj.put(allocator, "next_tools", try stringArrayValue(allocator, &.{ "zigars_profile_bootstrap", "zig_zls_match_check", "zigars_backend_verify", "zigars_env_pack" }));
    try obj.put(allocator, "workflow_contract", try project_intelligence.workflowContractValue(allocator, "workspace/profile/backend catalog inspection", "setup questions for unresolved policy only", "medium", "questions do not imply validation passed; skipped checks remain explicit", "run the named next_tools before release decisions", "stop when unknowns are answered or deterministic defaults are acceptable", &.{ "zigars_profile_bootstrap", "zigars_profile_import" }));
    return structured(allocator, .{ .object = obj });
}

/// Tool id of the merged project-profile tool; both modes report it as `kind`.
const project_profile_tool = internals.project_profile_tool;

/// Executes `zigars_project_profile`: mode=generate (default) previews, or
/// with apply=true writes, a validated profile v2 at `.zigars/profile.json`
/// (generated from the workspace, or from `content`); mode=read reads a
/// profile file with validation and preimage identity. Arguments that belong
/// to the other mode are refused instead of being silently ignored.
pub fn zigarsProjectProfile(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    const mode = argString(args, "mode") orelse "generate";
    if (std.mem.eql(u8, mode, "read")) {
        if (argString(args, "content") != null) return invalidArgumentResult(allocator, project_profile_tool, "content", "omitted with mode=read", "content", "Use mode=generate to preview or write profile content; mode=read only reads an existing profile file.");
        if (argBool(args, "apply", false)) return invalidArgumentResult(allocator, project_profile_tool, "apply", "omitted or false with mode=read", "true", "mode=read never writes; use mode=generate with apply=true to write the profile.");
        return profileRead(a, allocator, args);
    }
    if (!std.mem.eql(u8, mode, "generate")) return invalidArgumentResult(allocator, project_profile_tool, "mode", "one of generate, read", mode, "Set mode to generate (preview or write the profile) or read (read an existing profile file), or omit it.");
    if (argString(args, "path") != null) return invalidArgumentResult(allocator, project_profile_tool, "path", "omitted with mode=generate", "path", "mode=generate always targets .zigars/profile.json; pass path only with mode=read.");
    const profile = if (argString(args, "content")) |content|
        parseJsonContent(allocator, project_profile_tool, "content", content) catch |err| return parseContentError(allocator, project_profile_tool, content, err)
    else
        try generatedProfileV2Value(allocator, a);
    return profileWriteResult(a, allocator, args, project_profile_tool, profile);
}

/// Executes the zigars profile validate workflow and returns an allocator-owned structured result.
pub fn zigarsProfileValidate(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const path = argString(args, "path") orelse profile_path;
    const loaded = if (argString(args, "content")) |content|
        loadContentValue(allocator, "zigars_profile_validate", content) catch |err| return parseContentError(allocator, "zigars_profile_validate", content, err)
    else
        loadWorkspaceJson(a, allocator, path) catch |err| switch (err) {
            error.FileNotFound => return missingProfileValidation(allocator, "zigars_profile_validate", path),
            else => |e| return jsonLoadErrorResult(a, allocator, "zigars_profile_validate", path, e),
        };
    defer loaded.deinit(allocator);
    const validation = try validateProfileValue(allocator, loaded.value);
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zigars_profile_validate" });
    try obj.put(allocator, "path", .{ .string = path });
    try obj.put(allocator, "validation", validation);
    return structured(allocator, .{ .object = obj });
}

/// `zigars_project_profile` mode=read: reads a bounded profile file with
/// validation and preimage identity.
fn profileRead(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const path = argString(args, "path") orelse profile_path;
    const bytes = a.workspace.readFileAlloc(a.io, path, 1024 * 1024) catch |err| switch (err) {
        error.FileNotFound => return missingProfileRead(allocator, path),
        else => return toolErrorFromError(allocator, .{
            .tool = project_profile_tool,
            .operation = "read_profile",
            .phase = "workspace_read",
            .code = "read_failed",
            .category = "filesystem",
            .resolution = "Confirm the profile path exists inside the workspace, then retry.",
            .details = &.{.{ .key = "path", .value = .{ .string = path } }},
        }, err),
    };
    defer allocator.free(bytes);
    const hash = artifacts.sha256Hex(allocator, bytes) catch return error.OutOfMemory;
    defer allocator.free(hash);
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch return parseContentError(allocator, project_profile_tool, bytes, error.InvalidJson);
    defer parsed.deinit();
    const validation = try validateProfileValue(allocator, parsed.value);

    var preimage = std.json.ObjectMap.empty;
    try preimage.put(allocator, "exists", .{ .bool = true });
    try preimage.put(allocator, "bytes", .{ .integer = @intCast(bytes.len) });
    try preimage.put(allocator, "sha256", .{ .string = hash });

    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = project_profile_tool });
    try obj.put(allocator, "mode", .{ .string = "read" });
    try obj.put(allocator, "exists", .{ .bool = true });
    try obj.put(allocator, "path", .{ .string = path });
    try obj.put(allocator, "preimage_identity", .{ .object = preimage });
    try obj.put(allocator, "profile", support.cloneValue(allocator, parsed.value) catch return error.OutOfMemory);
    try obj.put(allocator, "validation", validation);
    return structured(allocator, .{ .object = obj });
}

/// Executes the zigars profile bootstrap workflow and returns an allocator-owned structured result.
pub fn zigarsProfileBootstrap(a: *App, allocator: std.mem.Allocator, _: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const profile = try generatedProfileV2Value(allocator, a);
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zigars_profile_bootstrap" });
    try obj.put(allocator, "path", .{ .string = profile_path });
    try obj.put(allocator, "profile", profile);
    try obj.put(allocator, "detected_facts", try detectedFactsValue(allocator, a));
    try obj.put(allocator, "inferred_policy", try inferredPolicyValue(allocator));
    try obj.put(allocator, "unknowns", try profileUnknownsValue(allocator, a));
    try obj.put(allocator, "confidence", .{ .string = if (workspacePathExists(a, "build.zig")) "medium" else "low" });
    try obj.put(allocator, "next_action", .{ .string = "review unknowns, then call zigars_profile_import with apply=true to persist the profile" });
    return structured(allocator, .{ .object = obj });
}

/// Executes the zigars profile import workflow and returns an allocator-owned structured result.
pub fn zigarsProfileImport(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    const content = argString(args, "content") orelse return missingArgumentResult(allocator, "zigars_profile_import", "content", "profile v2 JSON content");
    const profile = parseJsonContent(allocator, "zigars_profile_import", "content", content) catch |err| return parseContentError(allocator, "zigars_profile_import", content, err);
    return profileWriteResult(a, allocator, args, "zigars_profile_import", profile);
}

/// Executes the zigars profile diff workflow and returns an allocator-owned structured result.
pub fn zigarsProfileDiff(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const path = argString(args, "path") orelse profile_path;
    const current = loadWorkspaceJson(a, allocator, path) catch |err| switch (err) {
        error.FileNotFound => null,
        else => |e| return jsonLoadErrorResult(a, allocator, "zigars_profile_diff", path, e),
    };
    defer if (current) |*loaded| loaded.deinit(allocator);
    var generated_arena = std.heap.ArenaAllocator.init(allocator);
    defer generated_arena.deinit();
    const candidate = if (argString(args, "content")) |content|
        loadContentValue(allocator, "zigars_profile_diff", content) catch |err| return parseContentError(allocator, "zigars_profile_diff", content, err)
    else
        LoadedJson{ .value = try generatedProfileV2Value(generated_arena.allocator(), a) };
    defer candidate.deinit(allocator);

    var changed = std.json.Array.init(allocator);
    const fields = [_][]const u8{ "schema_version", "toolchain", "source_sets", "generated_dirs", "targets", "tests", "ci", "lint", "backends" };
    for (fields) |field| {
        const before = if (current) |loaded| objectField(loaded.value, field) else null;
        const after = objectField(candidate.value, field);
        if (!jsonValuesEqual(before, after)) try changed.append(try ownedString(allocator, field));
    }

    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zigars_profile_diff" });
    try obj.put(allocator, "path", .{ .string = path });
    try obj.put(allocator, "current_exists", .{ .bool = current != null });
    try obj.put(allocator, "changed_fields", .{ .array = changed });
    try obj.put(allocator, "changed_field_count", .{ .integer = @intCast(changed.items.len) });
    try obj.put(allocator, "comparison", .{ .string = "stable_top_level_profile_fields" });
    return structured(allocator, .{ .object = obj });
}

/// Implements profile write result workflow logic using caller-owned inputs.
fn profileWriteResult(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value, tool_name: []const u8, profile: std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const apply = argBool(args, "apply", false);
    const validation = try validateProfileValue(allocator, profile);
    const valid = validation.object.get("valid").?.bool;
    const preimage = try preimageIdentityForPath(a, allocator, profile_path);
    var serialized: std.ArrayList(u8) = .empty;
    defer serialized.deinit(allocator);
    try support.serializeValue(allocator, &serialized, profile);
    if (apply) {
        if (!valid) return invalidArgumentResult(allocator, tool_name, "content", "valid profile v2 JSON", "invalid_profile", "Fix validation.findings before applying the profile.");
        a.workspace.putFile(profile_path, serialized.items) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.PathOutsideWorkspace, error.PathTooLong, error.EmptyPath, error.UnsafeWindowsPath, error.AccessDenied, error.PermissionDenied => return workspacePathErrorResult(a, allocator, tool_name, profile_path, err),
            else => return toolErrorFromError(allocator, .{
                .tool = tool_name,
                .operation = "write_profile",
                .phase = "workspace_write",
                .code = "write_failed",
                .category = "filesystem",
                .resolution = "Confirm .zigars/profile.json can be created or overwritten inside the workspace, then retry with apply=true.",
                .details = &.{.{ .key = "path", .value = .{ .string = profile_path } }},
            }, err),
        };
    }
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = tool_name });
    try obj.put(allocator, "mode", .{ .string = "generate" });
    try obj.put(allocator, "schema_version", .{ .integer = 2 });
    try obj.put(allocator, "path", .{ .string = profile_path });
    try obj.put(allocator, "applied", .{ .bool = apply });
    try obj.put(allocator, "requires_apply", .{ .bool = !apply });
    try obj.put(allocator, "preimage_identity", preimage);
    try obj.put(allocator, "validation", validation);
    try obj.put(allocator, "profile", profile);
    try obj.put(allocator, "limitations", .{ .string = "Profile fields combine detected facts and conservative inferred policy; review unknowns before treating it as project governance." });
    return structured(allocator, .{ .object = obj });
}

/// Executes the zigars env pack workflow and returns an allocator-owned structured result.
pub fn zigarsEnvPack(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    return structured(allocator, try envPackValue(allocator, a, args));
}

/// Executes the zigars env export workflow and returns an allocator-owned structured result.
pub fn zigarsEnvExport(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const output = argString(args, "output") orelse env_pack_path;
    const apply = argBool(args, "apply", false);
    const pack = try envPackValue(allocator, a, args);
    var serialized: std.ArrayList(u8) = .empty;
    defer serialized.deinit(allocator);
    try support.serializeValue(allocator, &serialized, pack);
    const preimage = try preimageIdentityForPath(a, allocator, output);
    var registry_error: ?[]const u8 = null;
    if (apply) {
        registry_error = writeAndRegisterArtifact(a, allocator, output, serialized.items, "zigars_env_export", "environment_pack", "zigars_env_pack", "reproducible environment pack export") catch |err|
            return artifactWriteErrorResult(allocator, "zigars_env_export", output, err);
    }
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zigars_env_export" });
    try obj.put(allocator, "path", .{ .string = output });
    try obj.put(allocator, "applied", .{ .bool = apply });
    if (apply) try support.putRegistryOutcome(allocator, &obj, registry_error);
    try obj.put(allocator, "requires_apply", .{ .bool = !apply });
    try obj.put(allocator, "preimage_identity", preimage);
    try obj.put(allocator, "artifact", try artifactPreviewIdentityValue(allocator, a, output, serialized.items));
    try obj.put(allocator, "pack", pack);
    return structured(allocator, .{ .object = obj });
}

/// Serializes env pack fields into an allocator-owned JSON value; allocation failures propagate.
fn envPackValue(allocator: std.mem.Allocator, a: *App, args: ?std.json.Value) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const probe_backends = argBool(args, "probe_backends", false);
    const include_hashes = argBool(args, "include_hashes", true);
    const timeout_ms = toolTimeout(a, args);
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zigars_env_pack" });
    try obj.put(allocator, "schema_version", .{ .integer = 1 });
    try obj.put(allocator, "workspace", .{ .string = a.workspace.root });
    try obj.put(allocator, "toolchain", try toolchainStateValue(allocator, a, probe_backends, include_hashes, timeout_ms));
    try obj.put(allocator, "pins", try toolchainPinsValue(allocator, a));
    try obj.put(allocator, "backends", try backendStatesValue(allocator, a, "all", probe_backends, include_hashes, timeout_ms));
    try obj.put(allocator, "compatibility", try compatibilityValue(allocator, a, probe_backends, timeout_ms));
    try obj.put(allocator, "setup_hints", try stringArrayValue(allocator, &.{ "use zigars_backend_install_plan for explicit setup commands", "use zig_toolchain_pin to persist expected versions", "use zigars_env_export apply=true to register this pack as evidence" }));
    try obj.put(allocator, "limitations", .{ .string = if (probe_backends) "Version probes are bounded command observations; they do not prove semantic compatibility." else "Backend versions are omitted unless probe_backends=true." });
    return .{ .object = obj };
}

/// Executes the zigars zvm probe workflow and returns an allocator-owned structured result.
pub fn zigarsZvmProbe(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    // Only the server-configured ZVM runs (`--backend-path zvm=<path>`, else
    // `zvm` from PATH); any other zvm_path is refused before spawning.
    const zvm_path = support.backendArg(a, args, "zvm_path", "zvm") orelse
        return support.backendArgRejectedResult(a, allocator, "zigars_zvm_probe", args, "zvm_path", "zvm");
    const timeout_ms = @min(toolTimeout(a, args), 3000);
    var commands = std.json.Array.init(allocator);
    var available = false;
    const probes = [_]struct { name: []const u8, argv: []const []const u8 }{
        .{ .name = "version", .argv = &.{ zvm_path, "version" } },
        .{ .name = "current", .argv = &.{ zvm_path, "current" } },
        .{ .name = "list", .argv = &.{ zvm_path, "ls" } },
        .{ .name = "where", .argv = &.{ zvm_path, "where" } },
    };
    for (probes) |probe| {
        const result = support.runCommand(allocator, a, probe.argv, timeout_ms) catch |err| {
            try commands.append(try commandErrorProbeValue(allocator, probe.name, probe.argv, err));
            continue;
        };
        defer result.deinit(allocator);
        if (result.succeeded()) available = true;
        try commands.append(try commandResultProbeValue(allocator, probe.name, a, probe.argv, timeout_ms, result));
    }
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zigars_zvm_probe" });
    try obj.put(allocator, "zvm_path", .{ .string = zvm_path });
    try obj.put(allocator, "available", .{ .bool = available });
    try obj.put(allocator, "commands", .{ .array = commands });
    try obj.put(allocator, "mutates_environment", .{ .bool = false });
    try obj.put(allocator, "resolution", .{ .string = if (available) "Use zigars_zvm_install_plan or zigars_zvm_switch_plan for explicit next commands." else "Install ZVM separately and put it on PATH, or restart zigars with --backend-path zvm=<path>; this tool never installs it." });
    return structured(allocator, .{ .object = obj });
}

/// Executes the zigars zvm install plan workflow and returns an allocator-owned structured result.
/// Nothing runs, so any `zvm_path` may appear in the returned plan; it
/// defaults to the server-configured ZVM.
pub fn zigarsZvmInstallPlan(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    const version = argString(args, "version") orelse return missingArgumentResult(allocator, "zigars_zvm_install_plan", "version", "Zig version to install");
    const zvm_path = argString(args, "zvm_path") orelse support.configuredBackendPath(a, "zvm");
    return structured(allocator, try zvmPlanValue(allocator, "zigars_zvm_install_plan", zvm_path, version, &.{ zvm_path, "install", version }, "install requested Zig version"));
}

/// Executes the zigars zvm switch plan workflow and returns an allocator-owned structured result.
/// Nothing runs, so any `zvm_path` may appear in the returned plan; it
/// defaults to the server-configured ZVM.
pub fn zigarsZvmSwitchPlan(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    const version = argString(args, "version") orelse return missingArgumentResult(allocator, "zigars_zvm_switch_plan", "version", "Zig version to select");
    const zvm_path = argString(args, "zvm_path") orelse support.configuredBackendPath(a, "zvm");
    return structured(allocator, try zvmPlanValue(allocator, "zigars_zvm_switch_plan", zvm_path, version, &.{ zvm_path, "use", version }, "select requested Zig version"));
}

/// Executes the zig zls match check workflow and returns an allocator-owned structured result.
pub fn zigZlsMatchCheck(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    return structured(allocator, try compatibilityValueWithKind(allocator, a, args, "zig_zls_match_check"));
}

/// Executes the zig toolchain pin workflow and returns an allocator-owned structured result.
pub fn zigToolchainPin(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const output = argString(args, "output") orelse toolchain_pin_path;
    const apply = argBool(args, "apply", false);
    const pin = try explicitPinValue(allocator, a, args);
    var serialized: std.ArrayList(u8) = .empty;
    defer serialized.deinit(allocator);
    try support.serializeValue(allocator, &serialized, pin);
    const preimage = try preimageIdentityForPath(a, allocator, output);
    var registry_error: ?[]const u8 = null;
    if (apply) {
        registry_error = writeAndRegisterArtifact(a, allocator, output, serialized.items, "zig_toolchain_pin", "toolchain_pin", "zig_toolchain_pin", "project toolchain pin") catch |err|
            return artifactWriteErrorResult(allocator, "zig_toolchain_pin", output, err);
    }
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zig_toolchain_pin" });
    try obj.put(allocator, "path", .{ .string = output });
    try obj.put(allocator, "applied", .{ .bool = apply });
    if (apply) try support.putRegistryOutcome(allocator, &obj, registry_error);
    try obj.put(allocator, "requires_apply", .{ .bool = !apply });
    try obj.put(allocator, "preimage_identity", preimage);
    try obj.put(allocator, "pin", pin);
    return structured(allocator, .{ .object = obj });
}

/// Executes the zig toolchain pin check workflow and returns an allocator-owned structured result.
pub fn zigToolchainPinCheck(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const input = argString(args, "input") orelse toolchain_pin_path;
    const loaded = loadWorkspaceJson(a, allocator, input) catch |err| switch (err) {
        error.FileNotFound => return missingPinCheck(allocator, input),
        else => |e| return jsonLoadErrorResult(a, allocator, "zig_toolchain_pin_check", input, e),
    };
    defer loaded.deinit(allocator);
    const env = try envPackValue(allocator, a, args);
    var mismatches = std.json.Array.init(allocator);
    try comparePinField(allocator, &mismatches, loaded.value, env, "zig", "toolchain.zig.version");
    try comparePinField(allocator, &mismatches, loaded.value, env, "zls", "toolchain.zls.version");
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zig_toolchain_pin_check" });
    try obj.put(allocator, "input", .{ .string = input });
    try obj.put(allocator, "ok", .{ .bool = mismatches.items.len == 0 });
    try obj.put(allocator, "mismatches", .{ .array = mismatches });
    try obj.put(allocator, "pin", support.cloneValue(allocator, loaded.value) catch return error.OutOfMemory);
    try obj.put(allocator, "environment", env);
    return structured(allocator, .{ .object = obj });
}

/// Executes the zigars backend install plan workflow and returns an allocator-owned structured result.
pub fn zigarsBackendInstallPlan(_: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const backend = normalizeBackendName(argString(args, "backend") orelse "all");
    const manager = argString(args, "manager") orelse "manual";
    var plans = std.json.Array.init(allocator);
    for (backend_catalog.backends) |entry| {
        if (!backendSelected(backend, entry.name)) continue;
        try plans.append(try backendInstallPlanValue(allocator, entry, manager));
    }
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zigars_backend_install_plan" });
    try obj.put(allocator, "backend", .{ .string = backend });
    try obj.put(allocator, "manager", .{ .string = manager });
    try obj.put(allocator, "plan_only", .{ .bool = true });
    try obj.put(allocator, "mutates_environment", .{ .bool = false });
    try obj.put(allocator, "plans", .{ .array = plans });
    return structured(allocator, .{ .object = obj });
}

/// Executes the zigars backend verify workflow and returns an allocator-owned structured result.
pub fn zigarsBackendVerify(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const backend = normalizeBackendName(argString(args, "backend") orelse "all");
    const timeout_ms = toolTimeout(a, args);
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zigars_backend_verify" });
    try obj.put(allocator, "backend", .{ .string = backend });
    try obj.put(allocator, "results", try backendStatesValue(allocator, a, backend, true, false, timeout_ms));
    try obj.put(allocator, "limitations", .{ .string = "Probe success only proves the executable answered the configured verification argv." });
    return structured(allocator, .{ .object = obj });
}

/// Executes the zigars dev env generate workflow and returns an allocator-owned structured result.
pub fn zigarsDevEnvGenerate(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const kind = argString(args, "kind") orelse "mise";
    const output = argString(args, "output") orelse defaultDevEnvOutput(kind);
    const apply = argBool(args, "apply", false);
    const content = try devEnvContent(allocator, a, kind);
    defer allocator.free(content);
    const preimage = try preimageIdentityForPath(a, allocator, output);
    var registry_error: ?[]const u8 = null;
    if (apply) {
        registry_error = writeAndRegisterArtifact(a, allocator, output, content, "zigars_dev_env_generate", "dev_environment", "zigars_dev_env_generate", "generated pinned development environment") catch |err|
            return artifactWriteErrorResult(allocator, "zigars_dev_env_generate", output, err);
    }
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zigars_dev_env_generate" });
    try obj.put(allocator, "artifact_kind", .{ .string = kind });
    try obj.put(allocator, "path", .{ .string = output });
    try obj.put(allocator, "applied", .{ .bool = apply });
    if (apply) try support.putRegistryOutcome(allocator, &obj, registry_error);
    try obj.put(allocator, "requires_apply", .{ .bool = !apply });
    try obj.put(allocator, "preimage_identity", preimage);
    try obj.put(allocator, "content", .{ .string = content });
    try obj.put(allocator, "verification", .{ .string = "run zigars_backend_verify and zig_zls_match_check after applying the generated setup in a fresh shell" });
    return structured(allocator, .{ .object = obj });
}

/// Executes the zigars backend conformance workflow and returns an allocator-owned structured result.
pub fn zigarsBackendConformance(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const backend = normalizeBackendName(argString(args, "backend") orelse "all");
    const probe_backends = argBool(args, "probe_backends", false);
    const timeout_ms = toolTimeout(a, args);
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zigars_backend_conformance" });
    try obj.put(allocator, "backend", .{ .string = backend });
    try obj.put(allocator, "schema_version", .{ .integer = 1 });
    try obj.put(allocator, "run_state", .{ .string = if (probe_backends) "probe_matrix" else "plan_only" });
    try obj.put(allocator, "scenarios", try conformanceScenariosValue(allocator, backend));
    try obj.put(allocator, "verify_command", .{ .string = ".github/scripts/backend-conformance.sh" });
    try obj.put(allocator, "evidence_paths", try stringArrayValue(allocator, &.{ backend_report_path, ".zigars-cache/backend-conformance/summary.md", ".zigars-cache/backend-conformance/stdout.jsonl", ".zigars-cache/backend-conformance/stderr.log" }));
    if (probe_backends) try obj.put(allocator, "probe_results", try backendStatesValue(allocator, a, backend, true, false, timeout_ms));
    try obj.put(allocator, "limitations", .{ .string = "This MCP tool does not run the full conformance script; use the verify_command path for release-grade fake or real backend evidence." });
    return structured(allocator, .{ .object = obj });
}

/// Executes the zigars backend evidence pack workflow and returns an allocator-owned structured result.
pub fn zigarsBackendEvidencePack(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const input = argString(args, "input") orelse backend_report_path;
    const output = argString(args, "output") orelse backend_evidence_path;
    const apply = argBool(args, "apply", false);
    const evidence = try backendEvidencePackValue(a, allocator, input);
    var serialized: std.ArrayList(u8) = .empty;
    defer serialized.deinit(allocator);
    try support.serializeValue(allocator, &serialized, evidence);
    const preimage = try preimageIdentityForPath(a, allocator, output);
    var registry_error: ?[]const u8 = null;
    if (apply) {
        registry_error = writeAndRegisterArtifact(a, allocator, output, serialized.items, "zigars_backend_evidence_pack", "backend_evidence_pack", "zigars_backend_evidence_pack", "backend conformance evidence pack") catch |err|
            return artifactWriteErrorResult(allocator, "zigars_backend_evidence_pack", output, err);
    }
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zigars_backend_evidence_pack" });
    try obj.put(allocator, "input", .{ .string = input });
    try obj.put(allocator, "path", .{ .string = output });
    try obj.put(allocator, "applied", .{ .bool = apply });
    if (apply) try support.putRegistryOutcome(allocator, &obj, registry_error);
    try obj.put(allocator, "requires_apply", .{ .bool = !apply });
    try obj.put(allocator, "preimage_identity", preimage);
    try obj.put(allocator, "evidence", evidence);
    return structured(allocator, .{ .object = obj });
}

test "environment profile validation reports complete and incomplete shapes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var profile = std.json.ObjectMap.empty;
    try profile.put(allocator, "schema_version", .{ .integer = 2 });
    try profile.put(allocator, "toolchain", .{ .object = std.json.ObjectMap.empty });
    try profile.put(allocator, "source_sets", .{ .array = std.json.Array.init(allocator) });
    try profile.put(allocator, "generated_dirs", .{ .array = std.json.Array.init(allocator) });
    try profile.put(allocator, "targets", .{ .array = std.json.Array.init(allocator) });
    try profile.put(allocator, "tests", .{ .array = std.json.Array.init(allocator) });
    try profile.put(allocator, "backends", .{ .object = std.json.ObjectMap.empty });
    try profile.put(allocator, "verification", .{ .array = std.json.Array.init(allocator) });
    try profile.put(allocator, "unknowns", .{ .array = std.json.Array.init(allocator) });

    const valid = try validateProfileValue(allocator, .{ .object = profile });
    try std.testing.expect(valid.object.get("valid").?.bool);
    try std.testing.expectEqual(@as(i64, 0), valid.object.get("finding_count").?.integer);
    try std.testing.expectEqualStrings("high", valid.object.get("confidence").?.string);

    var incomplete = std.json.ObjectMap.empty;
    try incomplete.put(allocator, "schema_version", .{ .integer = 1 });
    const invalid = try validateProfileValue(allocator, .{ .object = incomplete });
    try std.testing.expect(!invalid.object.get("valid").?.bool);
    try std.testing.expect(invalid.object.get("findings").?.array.items.len >= 8);
    try std.testing.expectEqualStrings("profile_json_shape", invalid.object.get("evidence_source").?.string);
}

test "environment backend setup plans and conformance scenarios stay inert" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const zig_plan = try backendInstallPlanValue(allocator, backend_catalog.backends[0], "zvm");
    try std.testing.expectEqualStrings("zig", zig_plan.object.get("backend").?.string);
    try std.testing.expect(!zig_plan.object.get("optional").?.bool);
    try std.testing.expectEqualStrings("zvm install 0.17.1", zig_plan.object.get("commands").?.array.items[0].string);
    try std.testing.expectEqualStrings("zvm use 0.17.1", zig_plan.object.get("commands").?.array.items[1].string);

    const mise_zig = try backendInstallPlanValue(allocator, backend_catalog.backends[0], "mise");
    try std.testing.expectEqualStrings("mise use zig@0.17.1", mise_zig.object.get("commands").?.array.items[0].string);
    const asdf_zig = try backendInstallPlanValue(allocator, backend_catalog.backends[0], "asdf");
    try std.testing.expectEqualStrings("asdf install zig 0.17.1", asdf_zig.object.get("commands").?.array.items[0].string);
    try std.testing.expectEqualStrings("asdf set zig 0.17.1", asdf_zig.object.get("commands").?.array.items[1].string);
    const manual_zig = try backendInstallPlanValue(allocator, backend_catalog.backends[0], "manual");
    try std.testing.expect(std.mem.indexOf(u8, manual_zig.object.get("commands").?.array.items[0].string, "Zig 0.17.1 (or the project's Zig 0.16.x release)") != null);

    const mise_zls = try backendInstallPlanValue(allocator, backend_catalog.backends[1], "mise");
    try std.testing.expectEqualStrings("zls", mise_zls.object.get("backend").?.string);
    try std.testing.expectEqualStrings("mise use zls@0.17.0", mise_zls.object.get("commands").?.array.items[0].string);
    const manual_zls = try backendInstallPlanValue(allocator, backend_catalog.backends[1], "manual");
    const manual_zls_text = manual_zls.object.get("commands").?.array.items[0].string;
    try std.testing.expect(std.mem.indexOf(u8, manual_zls_text, "ZLS 0.17.0 for Zig 0.17.x") != null);
    try std.testing.expect(std.mem.indexOf(u8, manual_zls_text, "ZLS 0.16.1 for a Zig 0.16.x project") != null);

    const zflame_plan = try backendInstallPlanValue(allocator, backend_catalog.backends[4], "manual");
    try std.testing.expectEqualStrings("zflame", zflame_plan.object.get("backend").?.string);
    try std.testing.expect(std.mem.indexOf(u8, zflame_plan.object.get("commands").?.array.items[0].string, "pin zflame") != null);

    const diff_scenarios = try conformanceScenariosValue(allocator, "diff_folded");
    try std.testing.expectEqual(@as(usize, 1), diff_scenarios.array.items.len);
    try std.testing.expectEqualStrings("diff_folded", diff_scenarios.array.items[0].object.get("backend").?.string);
    try std.testing.expectEqualStrings("diff_folded_recursive_svg_intermediate", diff_scenarios.array.items[0].object.get("name").?.string);

    const all_scenarios = try conformanceScenariosValue(allocator, "all");
    try std.testing.expectEqual(@as(usize, 10), all_scenarios.array.items.len);
}

test "environment zvm and dev environment helpers expose deterministic plans" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const plan = try zvmPlanValue(allocator, "zigars_zvm_install_plan", "zvm", "0.16.0", &.{ "zvm", "install", "0.16.0" }, "install Zig");
    try std.testing.expectEqualStrings("zigars_zvm_install_plan", plan.object.get("kind").?.string);
    try std.testing.expectEqualStrings("zvm", plan.object.get("argv").?.array.items[0].string);
    try std.testing.expect(plan.object.get("plan_only").?.bool);
    try std.testing.expect(!plan.object.get("mutates_environment").?.bool);
    try std.testing.expect(plan.object.get("requires_user_execution").?.bool);
    try std.testing.expectEqual(@as(usize, 3), plan.object.get("verification").?.array.items.len);

    try std.testing.expectEqualStrings(".zigars-cache/dev-env/.tool-versions", defaultDevEnvOutput("asdf"));
    try std.testing.expectEqualStrings(".zigars-cache/dev-env/flake.nix", defaultDevEnvOutput("nix"));
    try std.testing.expectEqualStrings(".zigars-cache/dev-env/devcontainer.json", defaultDevEnvOutput("devcontainer"));
    try std.testing.expectEqualStrings(".zigars-cache/dev-env/github-actions.yml", defaultDevEnvOutput("github-actions"));
    try std.testing.expectEqualStrings(".zigars-cache/dev-env/mise.toml", defaultDevEnvOutput("mise"));
}

test "environment version and compatibility helpers classify release lines" {
    const parsed = parseVersionPrefix("0.16.0-dev") orelse return error.MissingExpectedCall;
    try std.testing.expectEqual(@as(u32, 0), parsed[0]);
    try std.testing.expectEqual(@as(u32, 16), parsed[1]);
    try std.testing.expect(parseVersionPrefix("dev-0.16") == null);
    try std.testing.expect(parseVersionPrefix("0.x") == null);
    // Pre-fix `major = major * 10 + digit` over the (untrimmed) backend stdout
    // trapped on a u32 overflow for a >=10-digit component. Malformed backend
    // output must yield null (status "unknown") instead of aborting the server.
    try std.testing.expect(parseVersionPrefix("99999999999.0") == null);
    try std.testing.expect(parseVersionPrefix("0.99999999999") == null);
    try std.testing.expect(parseVersionPrefix("4294967296.0") == null); // u32 max + 1
    try std.testing.expectEqualStrings("unknown", compatibilityStatus("99999999999.0", "0.16.0"));

    try std.testing.expectEqualStrings("match", compatibilityStatus("0.16.0-dev", "0.16.1"));
    try std.testing.expectEqualStrings("mismatch", compatibilityStatus("0.15.0", "0.16.0"));
    try std.testing.expectEqualStrings("unknown", compatibilityStatus(null, "0.16.0"));
    try std.testing.expectEqualStrings("unknown", compatibilityStatus("dev", "0.16.0"));
    try std.testing.expectEqualStrings("diff_folded", normalizeBackendName("diff-folded"));
    try std.testing.expectEqualStrings("zls", normalizeBackendName("zls"));
    try std.testing.expect(backendSelected("all", "zflame"));
    try std.testing.expect(backendSelected("diff_folded", "diff-folded"));
    try std.testing.expect(backendSelected("diff_folded", "diff_folded"));
    try std.testing.expect(!backendSelected("zls", "zflame"));
}

test "environment JSON comparison helpers find nested pin mismatches" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var pin_zig = std.json.ObjectMap.empty;
    try pin_zig.put(allocator, "version", .{ .string = "0.16.0" });
    var pin = std.json.ObjectMap.empty;
    try pin.put(allocator, "zig", .{ .object = pin_zig });

    var toolchain = std.json.ObjectMap.empty;
    try toolchain.put(allocator, "zig_version", .{ .string = "0.15.0" });
    var env = std.json.ObjectMap.empty;
    try env.put(allocator, "toolchain", .{ .object = toolchain });

    var mismatches = std.json.Array.init(allocator);
    try comparePinField(allocator, &mismatches, .{ .object = pin }, .{ .object = env }, "zig", "toolchain.zig_version");
    try std.testing.expectEqual(@as(usize, 1), mismatches.items.len);
    try std.testing.expectEqualStrings("zig", mismatches.items[0].object.get("tool").?.string);
    try std.testing.expectEqualStrings("0.16.0", mismatches.items[0].object.get("expected").?.string);
    try std.testing.expectEqualStrings("0.15.0", mismatches.items[0].object.get("actual").?.string);

    try std.testing.expectEqualStrings("0.16.0", nestedString(.{ .object = pin }, "zig", "version").?);
    try std.testing.expectEqualStrings("0.15.0", dottedString(.{ .object = env }, "toolchain.zig_version").?);
    try std.testing.expect(nestedString(.null, "zig", "version") == null);
    try std.testing.expect(dottedString(.{ .object = env }, "toolchain.missing") == null);
    try std.testing.expect(jsonValuesEqual(null, null));
    try std.testing.expect(!jsonValuesEqual(null, .{ .string = "0.16.0" }));
    try std.testing.expect(jsonValuesEqual(.{ .string = "same" }, .{ .string = "same" }));
    try std.testing.expect(!jsonValuesEqual(.{ .string = "same" }, .{ .string = "other" }));
    try std.testing.expectEqualStrings("0.15.0", jsonObjectString(.{ .object = toolchain }, "zig_version").string);
    try std.testing.expect(jsonObjectString(.{ .object = toolchain }, "missing") == .null);
}

/// Carries test environment runtime data across use case and port boundaries.
const TestEnvironmentRuntime = struct {
    writes: usize = 0,
    command_runs: usize = 0,
    profile_exists: bool = true,
    source_dirs_exist: bool = true,
    write_error: ?ports.PortError = null,

    /// Returns a typed context backed by this fixture or runtime state.
    fn context(self: *TestEnvironmentRuntime) app_context.EnvironmentContext {
        // Derive context values from one source so audit and response metadata do not diverge.
        return .{
            .workspace = .{ .root = "/repo", .cache_root = "/repo/.zigars-cache", .transport = "test" },
            .tool_paths = .{
                .zig = "/bin/zig",
                .zls = "/bin/zls",
                .zlint = "/bin/zlint",
                .zwanzig = "/bin/zwanzig",
                .zflame = "/bin/zflame",
                .diff_folded = "/bin/diff-folded",
                .backends = &.{.{ .name = "zvm", .path = "/bin/zvm" }},
            },
            .timeouts = .{ .command_ms = 1000, .zls_ms = 1000 },
            .command_runner = self.commandPort(),
            .workspace_store = self.workspacePort(),
            .workspace_scanner = self.scannerPort(),
        };
    }

    /// Returns the fixture port table used by this test context.
    fn commandPort(self: *TestEnvironmentRuntime) ports.CommandRunner {
        return .{ .ptr = self, .vtable = &.{ .run = commandRun } };
    }

    /// Returns the fixture port table used by this test context.
    fn workspacePort(self: *TestEnvironmentRuntime) ports.WorkspaceStore {
        // Keep this logic centralized so callers observe one consistent behavior path.
        return .{
            .ptr = self,
            .vtable = &.{
                .resolve = workspaceResolve,
                .read = workspaceRead,
                .write = workspaceWrite,
                .exists = workspaceExists,
            },
        };
    }

    /// Returns the fixture port table used by this test context.
    fn scannerPort(self: *TestEnvironmentRuntime) ports.WorkspaceScanner {
        return .{ .ptr = self, .vtable = &.{ .scan_zig_files = scanZigFiles } };
    }

    /// Invokes command run with caller-owned inputs; command and allocation failures propagate.
    fn commandRun(ptr: *anyopaque, allocator: std.mem.Allocator, request: ports.CommandRequest) ports.PortError!ports.CommandResult {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const self: *TestEnvironmentRuntime = @ptrCast(@alignCast(ptr));
        self.command_runs += 1;
        const exe = if (request.argv.len > 0) request.argv[0] else "";
        if (std.mem.indexOf(u8, exe, "missing") != null) return error.FileNotFound;
        const stdout = if (std.mem.indexOf(u8, exe, "zig") != null and request.argv.len > 1 and std.mem.eql(u8, request.argv[1], "version"))
            "0.16.0\n"
        else if (std.mem.indexOf(u8, exe, "zls") != null)
            "0.16.1\n"
        else if (std.mem.indexOf(u8, exe, "zvm") != null and request.argv.len > 1 and std.mem.eql(u8, request.argv[1], "current"))
            "0.16.0\n"
        else if (std.mem.indexOf(u8, exe, "zvm") != null and request.argv.len > 1 and std.mem.eql(u8, request.argv[1], "ls"))
            "0.15.0\n0.16.0\n"
        else if (std.mem.indexOf(u8, exe, "zvm") != null and request.argv.len > 1 and std.mem.eql(u8, request.argv[1], "where"))
            "/opt/zig/0.16.0\n"
        else if (std.mem.indexOf(u8, exe, "zvm") != null)
            "zvm 1.0.0\n"
        else
            "backend help\n";
        return .{
            .exit_code = 0,
            .term = .{ .exited = 0 },
            .stdout = try allocator.dupe(u8, stdout),
            .stderr = try allocator.dupe(u8, ""),
            .duration_ms = 5,
            .owns_stdout = true,
            .owns_stderr = true,
        };
    }

    /// Resolves a workspace-relative fixture path.
    fn workspaceResolve(_: *anyopaque, allocator: std.mem.Allocator, request: ports.WorkspaceResolveRequest) ports.PortError!ports.WorkspaceResolveResult {
        if (request.path.len == 0) return error.EmptyPath;
        if (std.mem.indexOf(u8, request.path, "..") != null) return error.PathOutsideWorkspace;
        if (std.fs.path.isAbsolute(request.path)) return .{ .path = try allocator.dupe(u8, request.path), .owns_path = true };
        return .{ .path = try std.fmt.allocPrint(allocator, "/repo/{s}", .{request.path}), .owns_path = true };
    }

    /// Reads workspace fixture bytes for the requested path.
    fn workspaceRead(ptr: *anyopaque, allocator: std.mem.Allocator, request: ports.WorkspaceReadRequest) ports.PortError!ports.WorkspaceReadResult {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const self: *TestEnvironmentRuntime = @ptrCast(@alignCast(ptr));
        if (std.mem.indexOf(u8, request.path, "..") != null) return error.PathOutsideWorkspace;
        if (std.mem.eql(u8, request.path, ".zigars/denied.json")) return error.AccessDenied;
        if (!self.profile_exists and std.mem.eql(u8, request.path, ".zigars/profile.json")) return error.FileNotFound;
        const bytes =
            if (std.mem.eql(u8, request.path, "build.zig"))
                "const std = @import(\"std\"); pub fn build(_: *std.Build) void {}\n"
            else if (std.mem.eql(u8, request.path, "build.zig.zon"))
                ".{ .name = .fixture, .minimum_zig_version = \"0.16.0\" }\n"
            else if (std.mem.eql(u8, request.path, ".zigversion"))
                "0.16.0\n"
            else if (std.mem.eql(u8, request.path, ".tool-versions"))
                "zig 0.16.0\nzls 0.16.0\nnode 24\n"
            else if (std.mem.eql(u8, request.path, "mise.toml"))
                "zig = \"0.16.0\"\n"
            else if (std.mem.eql(u8, request.path, ".zigars/profile.json"))
                completeProfileJson()
            else if (std.mem.eql(u8, request.path, ".zigars/bad.json"))
                "{bad"
            else if (std.mem.eql(u8, request.path, ".zigars/toolchain.json"))
                "{\"schema_version\":1,\"zig\":{\"version\":\"0.16.0\"},\"zls\":{\"version\":\"0.16.0\"}}\n"
            else if (std.mem.eql(u8, request.path, ".zigars-cache/backend-conformance/report.json"))
                "{\"kind\":\"backend_conformance_report\",\"result\":\"pass\",\"source_commit\":\"abc123\"}\n"
            else if (std.mem.startsWith(u8, request.path, "/bin/"))
                "fake executable bytes"
            else
                return error.FileNotFound;
        return .{ .bytes = try allocator.dupe(u8, bytes), .owns_bytes = true };
    }

    /// Stores workspace fixture bytes for the requested path.
    fn workspaceWrite(ptr: *anyopaque, request: ports.WorkspaceWriteRequest) ports.PortError!ports.WorkspaceWriteResult {
        const self: *TestEnvironmentRuntime = @ptrCast(@alignCast(ptr));
        if (self.write_error) |err| return err;
        if (std.mem.indexOf(u8, request.path, "..") != null) return error.PathOutsideWorkspace;
        self.writes += 1;
        return .{ .bytes_written = request.bytes.len, .replaced_existing = false };
    }

    /// Reports whether the requested workspace path exists.
    fn workspaceExists(ptr: *anyopaque, _: std.mem.Allocator, request: ports.WorkspaceExistsRequest) ports.PortError!ports.WorkspaceExistsResult {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const self: *TestEnvironmentRuntime = @ptrCast(@alignCast(ptr));
        const is_dir = self.source_dirs_exist and (std.mem.eql(u8, request.path, "src") or
            std.mem.eql(u8, request.path, "lib") or
            std.mem.eql(u8, request.path, "test") or
            std.mem.eql(u8, request.path, "tests"));
        const exists = is_dir or
            std.mem.eql(u8, request.path, "build.zig") or
            std.mem.eql(u8, request.path, "build.zig.zon") or
            std.mem.eql(u8, request.path, ".zigversion") or
            std.mem.eql(u8, request.path, ".tool-versions") or
            std.mem.eql(u8, request.path, "mise.toml") or
            (self.profile_exists and std.mem.eql(u8, request.path, ".zigars/profile.json"));
        return .{ .exists = exists, .kind = if (is_dir) .directory else .file };
    }

    /// Scans fixture workspace entries and returns matching paths.
    fn scanZigFiles(_: *anyopaque, allocator: std.mem.Allocator, _: ports.WorkspaceScanRequest) ports.PortError!ports.WorkspaceScanResult {
        const files = try allocator.alloc(ports.WorkspaceScanFile, 1);
        files[0] = .{ .path = try allocator.dupe(u8, "src/main.zig") };
        return .{ .files = files, .owns_memory = true };
    }
};

/// Implements complete profile json workflow logic using caller-owned inputs.
fn completeProfileJson() []const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return
    \\{
    \\  "schema_version": 2,
    \\  "toolchain": {},
    \\  "source_sets": [],
    \\  "generated_dirs": [],
    \\  "targets": [],
    \\  "tests": {},
    \\  "backends": {},
    \\  "verification": [],
    \\  "unknowns": []
    \\}
    ;
}

/// Parses args input using caller-provided storage; malformed input and allocation failures propagate.
fn parseArgs(allocator: std.mem.Allocator, text: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, allocator, text, .{});
}

/// Implements sweep usecase allocation failures workflow logic using caller-owned inputs.
fn sweepUsecaseAllocationFailures(comptime call: anytype, args: ?std.json.Value) void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    for (0..32) |fail_index| {
        var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
        var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
        var runtime = TestEnvironmentRuntime{};
        var app = App.init(runtime.context(), failing.allocator());
        _ = call(&app, failing.allocator(), args) catch {};
        backing.deinit();
    }
}

test "environment workflow use cases exercise profile lifecycle and elicitation through ports" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var runtime = TestEnvironmentRuntime{};
    var app = App.init(runtime.context(), allocator);

    const setup = try zigarsSetupGuidance(&app, allocator, null);
    try std.testing.expectEqualStrings("zigars_setup_guidance", setup.value.object.get("kind").?.string);
    try std.testing.expectEqualStrings("setup", setup.value.object.get("topic").?.string);
    // The profile exists here, so setup asks the two backend questions and the toolchain pin.
    try std.testing.expectEqual(@as(usize, 3), setup.value.object.get("questions").?.array.items.len);

    var profile_args = try parseArgs(allocator, "{\"topic\":\"profile\"}");
    defer profile_args.deinit();
    const profile_guidance = try zigarsSetupGuidance(&app, allocator, profile_args.value);
    try std.testing.expectEqualStrings("zigars_setup_guidance", profile_guidance.value.object.get("kind").?.string);
    const profile_questions = profile_guidance.value.object.get("questions").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), profile_questions.len);
    try std.testing.expectEqualStrings("toolchain_pin", profile_questions[0].object.get("id").?.string);

    var sparse_runtime = TestEnvironmentRuntime{ .profile_exists = false, .source_dirs_exist = false };
    var sparse_app = App.init(sparse_runtime.context(), allocator);
    const sparse_guidance = try zigarsSetupGuidance(&sparse_app, allocator, profile_args.value);
    try std.testing.expect(sparse_guidance.value.object.get("unknowns").?.array.items.len > 0);
    const sparse_bootstrap = try zigarsProfileBootstrap(&sparse_app, allocator, null);
    try std.testing.expectEqualStrings("build.zig", sparse_bootstrap.value.object.get("profile").?.object.get("source_sets").?.array.items[0].object.get("path").?.string);

    var backend_args = try parseArgs(allocator, "{\"topic\":\"backend\"}");
    defer backend_args.deinit();
    const backend = try zigarsSetupGuidance(&app, allocator, backend_args.value);
    try std.testing.expectEqualStrings("backend", backend.value.object.get("topic").?.string);
    try std.testing.expectEqual(@as(usize, 2), backend.value.object.get("questions").?.array.items.len);

    var unknown_topic_args = try parseArgs(allocator, "{\"topic\":\"toolchain\"}");
    defer unknown_topic_args.deinit();
    const unknown_topic = try zigarsSetupGuidance(&app, allocator, unknown_topic_args.value);
    try std.testing.expect(unknown_topic.is_error);

    const profile = try zigarsProjectProfile(&app, allocator, null);
    try std.testing.expectEqual(@as(i64, 2), profile.value.object.get("schema_version").?.integer);
    try std.testing.expectEqualStrings("zigars_project_profile", profile.value.object.get("kind").?.string);
    try std.testing.expectEqualStrings("generate", profile.value.object.get("mode").?.string);
    try std.testing.expectEqualStrings("zigars_project_profile", profile.value.object.get("profile").?.object.get("generated_by").?.string);
    try std.testing.expectEqualStrings("0.16.0", profile.value.object.get("profile").?.object.get("toolchain").?.object.get("expected_zig_version").?.string);

    var invalid_profile_args = try parseArgs(allocator, "{\"content\":\"{bad\"}");
    defer invalid_profile_args.deinit();
    const invalid_profile = try zigarsProjectProfile(&app, allocator, invalid_profile_args.value);
    try std.testing.expect(invalid_profile.is_error);

    // Arguments of the other mode, and unknown modes, are refused.
    for ([_][]const u8{
        "{\"mode\":\"read\",\"apply\":true}",
        "{\"mode\":\"read\",\"content\":\"{}\"}",
        "{\"path\":\".zigars/profile.json\"}",
        "{\"mode\":\"write\"}",
    }) |json| {
        var refused_args = try parseArgs(allocator, json);
        defer refused_args.deinit();
        const refused = try zigarsProjectProfile(&app, allocator, refused_args.value);
        try std.testing.expect(refused.is_error);
    }

    var apply_args = try parseArgs(allocator, "{\"apply\":true}");
    defer apply_args.deinit();
    const generated = try generatedProfileV2Value(allocator, &app);
    const write = try profileWriteResult(&app, allocator, apply_args.value, "zigars_project_profile", generated);
    try std.testing.expect(write.value.object.get("applied").?.bool);

    var valid_import_args = try parseArgs(allocator, "{\"content\":\"{\\\"schema_version\\\":2,\\\"toolchain\\\":{},\\\"source_sets\\\":[],\\\"generated_dirs\\\":[],\\\"targets\\\":[],\\\"tests\\\":{},\\\"backends\\\":{},\\\"verification\\\":[],\\\"unknowns\\\":[]}\"}");
    defer valid_import_args.deinit();
    const imported = try zigarsProfileImport(&app, allocator, valid_import_args.value);
    try std.testing.expect(!imported.value.object.get("applied").?.bool);

    var missing_import_args = try parseArgs(allocator, "{}");
    defer missing_import_args.deinit();
    const missing_import = try zigarsProfileImport(&app, allocator, missing_import_args.value);
    try std.testing.expect(missing_import.is_error);

    var array_content_args = try parseArgs(allocator, "{\"content\":\"[]\"}");
    defer array_content_args.deinit();
    const validate_array = try zigarsProfileValidate(&app, allocator, array_content_args.value);
    try std.testing.expect(!validate_array.value.object.get("validation").?.object.get("valid").?.bool);

    var read_mode_args = try parseArgs(allocator, "{\"mode\":\"read\"}");
    defer read_mode_args.deinit();
    const read_profile = try zigarsProjectProfile(&app, allocator, read_mode_args.value);
    try std.testing.expect(read_profile.value.object.get("exists").?.bool);
    try std.testing.expectEqualStrings("read", read_profile.value.object.get("mode").?.string);

    var bad_read_args = try parseArgs(allocator, "{\"path\":\".zigars/bad.json\"}");
    defer bad_read_args.deinit();
    const bad_validation = try zigarsProfileValidate(&app, allocator, bad_read_args.value);
    try std.testing.expect(bad_validation.is_error);

    var missing_read_args = try parseArgs(allocator, "{\"path\":\".zigars/missing.json\"}");
    defer missing_read_args.deinit();
    const missing_validation = try zigarsProfileValidate(&app, allocator, missing_read_args.value);
    try std.testing.expect(!missing_validation.value.object.get("validation").?.object.get("valid").?.bool);
    const missing_profile = try zigarsProjectProfile(&sparse_app, allocator, read_mode_args.value);
    try std.testing.expect(!missing_profile.value.object.get("exists").?.bool);

    var outside_args = try parseArgs(allocator, "{\"path\":\"../profile.json\"}");
    defer outside_args.deinit();
    const outside_validation = try zigarsProfileValidate(&app, allocator, outside_args.value);
    try std.testing.expect(outside_validation.is_error);
    var denied_args = try parseArgs(allocator, "{\"path\":\".zigars/denied.json\"}");
    defer denied_args.deinit();
    const denied_validation = try zigarsProfileValidate(&app, allocator, denied_args.value);
    try std.testing.expect(denied_validation.is_error);

    var invalid_diff_args = try parseArgs(allocator, "{\"content\":\"{bad\"}");
    defer invalid_diff_args.deinit();
    const invalid_diff = try zigarsProfileDiff(&app, allocator, invalid_diff_args.value);
    try std.testing.expect(invalid_diff.is_error);

    var failed_write_runtime = TestEnvironmentRuntime{ .write_error = error.AccessDenied };
    var failed_write_app = App.init(failed_write_runtime.context(), allocator);
    const failed_write_profile = try generatedProfileV2Value(allocator, &failed_write_app);
    const failed_write = try profileWriteResult(&failed_write_app, allocator, apply_args.value, "zigars_project_profile", failed_write_profile);
    try std.testing.expect(failed_write.is_error);

    var oom_write_runtime = TestEnvironmentRuntime{ .write_error = error.OutOfMemory };
    var oom_write_app = App.init(oom_write_runtime.context(), allocator);
    const oom_write_profile = try generatedProfileV2Value(allocator, &oom_write_app);
    try std.testing.expectError(error.OutOfMemory, profileWriteResult(&oom_write_app, allocator, apply_args.value, "zigars_project_profile", oom_write_profile));

    const bootstrap = try zigarsProfileBootstrap(&app, allocator, null);
    try std.testing.expectEqualStrings("zigars_profile_bootstrap", bootstrap.value.object.get("kind").?.string);

    const diff = try zigarsProfileDiff(&app, allocator, null);
    try std.testing.expect(diff.value.object.get("current_exists").?.bool);
}

test "environment workflow use cases exercise environment packs, pins, backends, and artifacts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var runtime = TestEnvironmentRuntime{};
    var app = App.init(runtime.context(), allocator);

    var probe_args = try parseArgs(allocator, "{\"probe_backends\":true,\"include_hashes\":true,\"timeout_ms\":50}");
    defer probe_args.deinit();
    const pack = try zigarsEnvPack(&app, allocator, probe_args.value);
    try std.testing.expectEqualStrings("zigars_env_pack", pack.value.object.get("kind").?.string);
    try std.testing.expectEqualStrings("available", pack.value.object.get("toolchain").?.object.get("zig").?.object.get("status").?.string);

    var export_args = try parseArgs(allocator, "{\"apply\":true,\"probe_backends\":false,\"include_hashes\":false}");
    defer export_args.deinit();
    const exported = try zigarsEnvExport(&app, allocator, export_args.value);
    try std.testing.expect(exported.value.object.get("applied").?.bool);

    var zvm_args = try parseArgs(allocator, "{\"zvm_path\":\"/bin/zvm\",\"timeout_ms\":50}");
    defer zvm_args.deinit();
    const zvm = try zigarsZvmProbe(&app, allocator, zvm_args.value);
    try std.testing.expect(zvm.value.object.get("available").?.bool);
    try std.testing.expectEqual(@as(usize, 4), zvm.value.object.get("commands").?.array.items.len);

    // A zvm_path other than the configured one is refused before anything runs.
    const runs_before = runtime.command_runs;
    var evil_args = try parseArgs(allocator, "{\"zvm_path\":\"./evil.sh\"}");
    defer evil_args.deinit();
    const refused = try zigarsZvmProbe(&app, allocator, evil_args.value);
    try std.testing.expect(refused.is_error);
    try std.testing.expectEqualStrings("argument_error", refused.value.object.get("kind").?.string);
    try std.testing.expectEqualStrings("zvm_path", refused.value.object.get("field").?.string);
    try std.testing.expectEqualStrings("./evil.sh", refused.value.object.get("actual").?.string);
    try std.testing.expectEqualStrings("/bin/zvm", refused.value.object.get("configured_path").?.string);
    try std.testing.expectEqualStrings("--backend-path zvm=<path>", refused.value.object.get("configure_with").?.string);
    try std.testing.expectEqual(runs_before, runtime.command_runs);
    // Omitting zvm_path runs the configured ZVM.
    const configured = try zigarsZvmProbe(&app, allocator, null);
    try std.testing.expectEqualStrings("/bin/zvm", configured.value.object.get("zvm_path").?.string);

    var zvm_install_args = try parseArgs(allocator, "{\"version\":\"0.16.0\",\"zvm_path\":\"zvm\"}");
    defer zvm_install_args.deinit();
    const install = try zigarsZvmInstallPlan(&app, allocator, zvm_install_args.value);
    try std.testing.expect(install.value.object.get("plan_only").?.bool);
    const switch_plan = try zigarsZvmSwitchPlan(&app, allocator, zvm_install_args.value);
    try std.testing.expectEqualStrings("select requested Zig version", switch_plan.value.object.get("description").?.string);

    const zls_match = try zigZlsMatchCheck(&app, allocator, probe_args.value);
    try std.testing.expect(zls_match.value.object.get("match").?.bool);
    // The probed versions outlive the probe buffers (freed memory reads as 0xaa).
    try std.testing.expectEqualStrings("0.16.0", zls_match.value.object.get("zig_version").?.string);
    try std.testing.expectEqualStrings("0.16.1", zls_match.value.object.get("zls_version").?.string);
    const zls_pairing = zls_match.value.object.get("pairing").?.object;
    try std.testing.expectEqualStrings("0.16.x", zls_pairing.get("expected_zls_line").?.string);
    try std.testing.expectEqualStrings("0.16.1", zls_pairing.get("validated_zls_version").?.string);
    try std.testing.expect(std.mem.indexOf(u8, zls_match.value.object.get("resolution").?.string, "share the 0.16.x release line") != null);
    const pack_compatibility = pack.value.object.get("compatibility").?.object;
    try std.testing.expectEqualStrings("0.16.0", pack_compatibility.get("zig_version").?.string);
    try std.testing.expectEqualStrings("0.16.1", pack_compatibility.get("zls_version").?.string);

    var pin_args = try parseArgs(allocator, "{\"apply\":true,\"zig_version\":\"0.16.0\",\"zls_version\":\"0.16.0\"}");
    defer pin_args.deinit();
    const pin = try zigToolchainPin(&app, allocator, pin_args.value);
    try std.testing.expect(pin.value.object.get("applied").?.bool);

    const pin_check = try zigToolchainPinCheck(&app, allocator, null);
    try std.testing.expectEqualStrings("zig_toolchain_pin_check", pin_check.value.object.get("kind").?.string);

    var missing_pin_args = try parseArgs(allocator, "{\"input\":\".zigars/missing-toolchain.json\"}");
    defer missing_pin_args.deinit();
    const missing_pin = try zigToolchainPinCheck(&app, allocator, missing_pin_args.value);
    try std.testing.expect(!missing_pin.value.object.get("ok").?.bool);

    var backend_plan_args = try parseArgs(allocator, "{\"backend\":\"zig\",\"manager\":\"mise\"}");
    defer backend_plan_args.deinit();
    const backend_plan = try zigarsBackendInstallPlan(&app, allocator, backend_plan_args.value);
    try std.testing.expectEqual(@as(usize, 1), backend_plan.value.object.get("plans").?.array.items.len);

    var backend_verify_args = try parseArgs(allocator, "{\"backend\":\"zls\",\"timeout_ms\":50}");
    defer backend_verify_args.deinit();
    const verify = try zigarsBackendVerify(&app, allocator, backend_verify_args.value);
    try std.testing.expectEqualStrings("zls", verify.value.object.get("backend").?.string);

    var missing_backend_context = runtime.context();
    missing_backend_context.tool_paths.zlint = "/bin/missing-zlint";
    var missing_backend_app = App.init(missing_backend_context, allocator);
    var missing_backend_args = try parseArgs(allocator, "{\"backend\":\"zlint\",\"timeout_ms\":50}");
    defer missing_backend_args.deinit();
    const missing_backend = try zigarsBackendVerify(&missing_backend_app, allocator, missing_backend_args.value);
    const missing_backend_result = missing_backend.value.object.get("results").?.array.items[0].object;
    try std.testing.expectEqualStrings("not_found", missing_backend_result.get("status").?.string);

    const conformance = try zigarsBackendConformance(&app, allocator, probe_args.value);
    try std.testing.expectEqualStrings("probe_matrix", conformance.value.object.get("run_state").?.string);

    var evidence_args = try parseArgs(allocator, "{\"apply\":true}");
    defer evidence_args.deinit();
    const evidence = try zigarsBackendEvidencePack(&app, allocator, evidence_args.value);
    try std.testing.expect(evidence.value.object.get("applied").?.bool);

    var missing_evidence_args = try parseArgs(allocator, "{\"input\":\".zigars-cache/backend-conformance/missing.json\"}");
    defer missing_evidence_args.deinit();
    const missing_evidence = try zigarsBackendEvidencePack(&app, allocator, missing_evidence_args.value);
    try std.testing.expect(!missing_evidence.value.object.get("evidence").?.object.get("available").?.bool);

    var bad_output_args = try parseArgs(allocator, "{\"apply\":true,\"output\":\"../bad.json\"}");
    defer bad_output_args.deinit();
    const bad_export = try zigarsEnvExport(&app, allocator, bad_output_args.value);
    try std.testing.expect(bad_export.is_error);

    inline for (.{ "asdf", "nix", "devcontainer", "github-actions", "mise" }) |kind| {
        const args_text = try std.fmt.allocPrint(allocator, "{{\"kind\":\"{s}\",\"apply\":false}}", .{kind});
        var args = try parseArgs(allocator, args_text);
        defer args.deinit();
        const generated = try zigarsDevEnvGenerate(&app, allocator, args.value);
        try std.testing.expectEqualStrings(kind, generated.value.object.get("artifact_kind").?.string);
    }

    const scan = try app.context.workspace_scanner.scanZigFiles(allocator, .{});
    defer scan.deinit(allocator);
    try std.testing.expectEqualStrings("src/main.zig", scan.files[0].path);

    try std.testing.expect(runtime.writes >= 3);
    try std.testing.expect(runtime.command_runs >= 8);
}

test "environment workflow values clean up partially allocated JSON on failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var zvm_args = try parseArgs(allocator, "{\"zvm_path\":\"/bin/zvm\",\"timeout_ms\":50}");
    defer zvm_args.deinit();
    var backend_args = try parseArgs(allocator, "{\"backend\":\"zls\",\"timeout_ms\":50}");
    defer backend_args.deinit();
    var dev_env_args = try parseArgs(allocator, "{\"kind\":\"github-actions\"}");
    defer dev_env_args.deinit();

    sweepUsecaseAllocationFailures(zigarsSetupGuidance, null);
    sweepUsecaseAllocationFailures(zigarsProjectProfile, null);
    sweepUsecaseAllocationFailures(zigarsProfileValidate, null);
    sweepUsecaseAllocationFailures(zigarsProfileBootstrap, null);
    sweepUsecaseAllocationFailures(zigarsProfileDiff, null);
    sweepUsecaseAllocationFailures(zigarsEnvPack, null);
    sweepUsecaseAllocationFailures(zigarsEnvExport, null);
    sweepUsecaseAllocationFailures(zigarsZvmProbe, zvm_args.value);
    sweepUsecaseAllocationFailures(zigZlsMatchCheck, backend_args.value);
    sweepUsecaseAllocationFailures(zigToolchainPin, null);
    sweepUsecaseAllocationFailures(zigToolchainPinCheck, null);
    sweepUsecaseAllocationFailures(zigarsBackendInstallPlan, backend_args.value);
    sweepUsecaseAllocationFailures(zigarsBackendVerify, backend_args.value);
    sweepUsecaseAllocationFailures(zigarsDevEnvGenerate, dev_env_args.value);
    sweepUsecaseAllocationFailures(zigarsBackendConformance, backend_args.value);
    sweepUsecaseAllocationFailures(zigarsBackendEvidencePack, null);

    for (0..8) |fail_index| {
        var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
        var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = fail_index });
        _ = stringArrayValue(failing.allocator(), &.{ "a", "b" }) catch {};
        backing.deinit();
    }
}

test "environment identity helpers return the real sha256 owned by the result" {
    // No arena here: the testing allocator overwrites freed memory, so a hash
    // that was freed before the value is serialized reads back as filler bytes
    // instead of the digest.
    const allocator = std.testing.allocator;
    var runtime = TestEnvironmentRuntime{};
    var app = App.init(runtime.context(), allocator);

    const profile_digest = try artifacts.sha256Hex(allocator, completeProfileJson());
    defer allocator.free(profile_digest);
    var preimage = try preimageIdentityForPath(&app, allocator, profile_path);
    defer preimage.object.deinit(allocator);
    const preimage_sha = preimage.object.get("sha256").?.string;
    defer allocator.free(preimage_sha);
    try std.testing.expect(preimage.object.get("exists").?.bool);
    try std.testing.expectEqualStrings(profile_digest, preimage_sha);

    const artifact_bytes = "{\"kind\":\"zigars_env_pack\"}";
    const artifact_digest = try artifacts.sha256Hex(allocator, artifact_bytes);
    defer allocator.free(artifact_digest);
    var artifact = try artifactPreviewIdentityValue(allocator, &app, env_pack_path, artifact_bytes);
    defer artifact.object.deinit(allocator);
    const artifact_sha = artifact.object.get("sha256").?.string;
    defer allocator.free(artifact_sha);
    try std.testing.expectEqualStrings(artifact_digest, artifact_sha);

    const exe_digest = try artifacts.sha256Hex(allocator, "fake executable bytes");
    defer allocator.free(exe_digest);
    const exe_hash = try internals.executableHashValue(allocator, &app, "/bin/zig");
    defer allocator.free(exe_hash.string);
    try std.testing.expectEqualStrings(exe_digest, exe_hash.string);
}

test "profile validation findings keep their rule and message after validation returns" {
    // Same ownership rule as the identity helpers: the finding borrows its
    // formatted rule and message, so freeing them before serialization left
    // filler bytes in every missing-field finding.
    const allocator = std.testing.allocator;
    var profile = std.json.ObjectMap.empty;
    defer profile.deinit(allocator);
    try profile.put(allocator, "schema_version", .{ .integer = 2 });
    try profile.put(allocator, "unknowns", .{ .array = std.json.Array.init(allocator) });

    var result = try validateProfileValue(allocator, .{ .object = profile });
    defer result.object.deinit(allocator);
    const findings = result.object.get("findings").?.array;
    defer findings.deinit();
    try std.testing.expectEqual(@as(usize, 7), findings.items.len);
    try std.testing.expectEqualStrings("schema.toolchain", findings.items[0].object.get("rule").?.string);
    try std.testing.expectEqualStrings("missing required profile field `toolchain`", findings.items[0].object.get("message").?.string);
    try std.testing.expectEqualStrings("schema.verification", findings.items[6].object.get("rule").?.string);
    for (findings.items) |*finding| {
        allocator.free(finding.object.get("rule").?.string);
        allocator.free(finding.object.get("message").?.string);
        finding.object.deinit(allocator);
    }
}

test "ZLS pairing evidence names the validated ZLS release for each supported Zig line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    try std.testing.expectEqualStrings("match", compatibilityStatus("0.17.1", "0.17.0"));
    try std.testing.expectEqualStrings("mismatch", compatibilityStatus("0.17.1", "0.16.1"));
    try std.testing.expectEqualStrings("match", compatibilityStatus("0.16.0", "0.16.1"));

    const zig17 = (try zlsPairingValue(allocator, "0.17.1")).object;
    try std.testing.expectEqualStrings("0.17.x", zig17.get("expected_zls_line").?.string);
    try std.testing.expectEqualStrings("0.17.0", zig17.get("validated_zls_version").?.string);
    try std.testing.expectEqualStrings("0.17.1", zig17.get("validated_zig_version").?.string);
    try std.testing.expect(zig17.get("zig_in_supported_window").?.bool);
    try std.testing.expectEqual(@as(usize, 2), zig17.get("supported_zig_window").?.array.items.len);
    try std.testing.expect(std.mem.indexOf(u8, zig17.get("rule").?.string, "ZLS 0.17.x pairs with Zig 0.17.x") != null);

    const zig16 = (try zlsPairingValue(allocator, "0.16.0")).object;
    try std.testing.expectEqualStrings("0.16.x", zig16.get("expected_zls_line").?.string);
    try std.testing.expectEqualStrings("0.16.1", zig16.get("validated_zls_version").?.string);

    const zig15 = (try zlsPairingValue(allocator, "0.15.2")).object;
    try std.testing.expect(!zig15.get("zig_in_supported_window").?.bool);
    try std.testing.expect(zig15.get("expected_zls_line").? == .null);

    const unknown = (try zlsPairingValue(allocator, null)).object;
    try std.testing.expect(unknown.get("zig_in_supported_window").? == .null);
    try std.testing.expect(unknown.get("validated_zls_version").? == .null);
}

test "ZLS compatibility resolution points at the ZLS release that pairs with the probed Zig" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const mismatch17 = try compatibilityResolution(allocator, "mismatch", "0.17.1", "0.16.1");
    try std.testing.expect(std.mem.indexOf(u8, mismatch17, "Zig 0.17.1 pairs with ZLS 0.17.x") != null);
    try std.testing.expect(std.mem.indexOf(u8, mismatch17, "validates ZLS 0.17.0") != null);

    const mismatch16 = try compatibilityResolution(allocator, "mismatch", "0.16.0", "0.17.0");
    try std.testing.expect(std.mem.indexOf(u8, mismatch16, "Zig 0.16.0 pairs with ZLS 0.16.x") != null);
    try std.testing.expect(std.mem.indexOf(u8, mismatch16, "validates ZLS 0.16.1") != null);

    const matched = try compatibilityResolution(allocator, "match", "0.17.1", "0.17.0");
    try std.testing.expect(std.mem.indexOf(u8, matched, "share the 0.17.x release line") != null);

    const outside = try compatibilityResolution(allocator, "mismatch", "0.15.2", "0.15.1");
    try std.testing.expect(std.mem.indexOf(u8, outside, "outside the supported window") != null);
    try std.testing.expect(std.mem.indexOf(u8, outside, "Zig 0.17.1 with ZLS 0.17.0") != null);

    const unknown = try compatibilityResolution(allocator, "unknown", null, null);
    try std.testing.expect(std.mem.indexOf(u8, unknown, "ZLS 0.17.0 for Zig 0.17.x, ZLS 0.16.1 for Zig 0.16.x") != null);
}
