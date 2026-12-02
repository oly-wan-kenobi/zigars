//! Top-level release workflow handlers composing CI, API, docs, and policy evidence.
const std = @import("std");
const result_limits = @import("../../../domain/result_limits.zig");
const app_context = @import("../../context.zig");
const ports = @import("../../ports.zig");
const support = @import("../usecase_support.zig");
const release_intelligence = @import("release_intelligence.zig");

/// Aliases the app context wrapper used by this workflow module.
pub const App = support.UsecaseApp(app_context.ReleaseWorkflowContext);
/// Aliases the structured result type returned by workflow entrypoints.
pub const Result = support.Result;

/// Default api baseline path used when the caller omits an explicit value.
const default_api_baseline_path = internals.default_api_baseline_path;
/// Default sbom path used when the caller omits an explicit value.
const default_sbom_path = ".zigars-cache/security/sbom.cdx.json";

// Release workflow internals extracted to workflows/internals.zig.
const internals = @import("workflows/internals.zig");
const EvidenceInput = internals.EvidenceInput;
const readEvidenceInput = internals.readEvidenceInput;
const readOptionalTextArg = internals.readOptionalTextArg;
const evidenceInputError = internals.evidenceInputError;
const ciIngestValue = internals.ciIngestValue;
const detectCiFormat = internals.detectCiFormat;
const appendCiReproCommands = internals.appendCiReproCommands;
const appendChangedFileCommands = internals.appendChangedFileCommands;
const groupFailures = internals.groupFailures;
const releaseEvidenceCheckValue = internals.releaseEvidenceCheckValue;
const releaseNoteSectionValue = internals.releaseNoteSectionValue;
const releaseEvidencePointerValue = internals.releaseEvidencePointerValue;
const apiDiffTool = internals.apiDiffTool;
const apiBaselineValue = internals.apiBaselineValue;
const apiBaselineFromArgs = internals.apiBaselineFromArgs;
const publicDeclSnapshotValue = internals.publicDeclSnapshotValue;
const comparePublicDecls = internals.comparePublicDecls;
const declName = internals.declName;
const declSignature = internals.declSignature;
const parseBaselineText = internals.parseBaselineText;
const dependencyInspectionFromArgs = internals.dependencyInspectionFromArgs;
const dependencyUpdatePlanValue = internals.dependencyUpdatePlanValue;
const dependencyFetchCheckValue = internals.dependencyFetchCheckValue;
const dependencyLockAuditValue = internals.dependencyLockAuditValue;
const dependencyImpactValue = internals.dependencyImpactValue;
const sbomValue = internals.sbomValue;
const scannerIngestTool = internals.scannerIngestTool;
const dependencySecurityReportValue = internals.dependencySecurityReportValue;
const dependencyProvenanceValue = internals.dependencyProvenanceValue;
const dependencyLicenseSummaryValue = internals.dependencyLicenseSummaryValue;
const githubDependencySubmitPlanValue = internals.githubDependencySubmitPlanValue;
const readRootLicense = internals.readRootLicense;
const detectLicenseName = internals.detectLicenseName;
const apiToolError = internals.apiToolError;
const dependencyToolError = internals.dependencyToolError;
const writeAndRegisterArtifact = internals.writeAndRegisterArtifact;
const artifactPreviewIdentityValue = internals.artifactPreviewIdentityValue;
const preimageIdentityForPath = internals.preimageIdentityForPath;
const putBase = internals.putBase;
const stepValue = internals.stepValue;
const skippedValue = internals.skippedValue;
const stringArrayValue = internals.stringArrayValue;
const appendUniqueStringJson = internals.appendUniqueStringJson;
const declNameField = internals.declNameField;
const objectValue = internals.objectValue;
const integerField = internals.integerField;
const copyField = internals.copyField;
const shortString = internals.shortString;

/// Executes the zig ci ingest workflow and returns an allocator-owned structured result.
pub fn zigCiIngest(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    var input = readEvidenceInput(a, allocator, args, "zig_ci_ingest", true) catch |err| return evidenceInputError(a, allocator, "zig_ci_ingest", args, err);
    defer input.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const value = ciIngestValue(arena.allocator(), input, support.argString(args, "format") orelse "auto", @intCast(result_limits.clampLimit(support.argInt(args, "limit", 100)))) catch return error.OutOfMemory;
    return support.structured(allocator, value);
}

/// Executes the zig ci repro plan workflow and returns an allocator-owned structured result.
pub fn zigCiReproPlan(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var input = readEvidenceInput(a, allocator, args, "zig_ci_repro_plan", true) catch |err| return evidenceInputError(a, allocator, "zig_ci_repro_plan", args, err);
    defer input.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const ingest = ciIngestValue(scratch, input, support.argString(args, "format") orelse "auto", @intCast(result_limits.clampLimit(support.argInt(args, "limit", 100)))) catch return error.OutOfMemory;
    const ingest_obj = objectValue(ingest) orelse std.json.ObjectMap.empty;
    var commands = std.json.Array.init(scratch);
    var steps = std.json.Array.init(scratch);
    try appendCiReproCommands(scratch, &commands, ingest_obj.get("failures") orelse .null);
    try appendChangedFileCommands(scratch, &commands, support.argString(args, "changed_files"));
    try appendUniqueStringJson(scratch, &commands, "zig build test");
    try steps.append(try stepValue(scratch, "ingest", "Inspect parser confidence and raw_reference before trusting CI-derived failures."));
    try steps.append(try stepValue(scratch, "reproduce", "Run the focused command first, then run the project-level fallback if it passes."));
    try steps.append(try stepValue(scratch, "validate", "Treat unparsed CI lines and skipped checks as unknown until local validation runs."));
    var skipped = std.json.Array.init(scratch);
    try skipped.append(try skippedValue(scratch, "local_execution", "This tool plans commands only; it does not run build, test, fetch, or scanner commands."));

    var obj = std.json.ObjectMap.empty;
    try putBase(scratch, &obj, "zig_ci_repro_plan", "CI evidence parser plus file/test command heuristics", "medium", &.{
        "Commands are local repro candidates, not proof that CI and local environments match.",
        "Matrix environment, secrets, services, and runner images remain outside this local plan.",
    });
    try obj.put(scratch, "ingest", ingest);
    try obj.put(scratch, "commands", .{ .array = commands });
    try obj.put(scratch, "steps", .{ .array = steps });
    try obj.put(scratch, "skipped_validation", .{ .array = skipped });
    try obj.put(scratch, "stop_condition", .{ .string = "Stop only after the focused repro and the project release gate both pass or the CI-only gap is explicitly accepted." });
    return support.structured(allocator, .{ .object = obj });
}

/// Executes the zig ci failure map workflow and returns an allocator-owned structured result.
pub fn zigCiFailureMap(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var input = readEvidenceInput(a, allocator, args, "zig_ci_failure_map", true) catch |err| return evidenceInputError(a, allocator, "zig_ci_failure_map", args, err);
    defer input.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const ingest = ciIngestValue(scratch, input, support.argString(args, "format") orelse "auto", @intCast(result_limits.clampLimit(support.argInt(args, "limit", 100)))) catch return error.OutOfMemory;
    const ingest_obj = objectValue(ingest) orelse std.json.ObjectMap.empty;
    const failures = ingest_obj.get("failures") orelse .null;
    var by_file = std.json.Array.init(scratch);
    var by_kind = std.json.Array.init(scratch);
    try groupFailures(scratch, failures, "path", &by_file);
    try groupFailures(scratch, failures, "failure_kind", &by_kind);
    var obj = std.json.ObjectMap.empty;
    try putBase(scratch, &obj, "zig_ci_failure_map", "Grouped CI evidence from parsed failure records", "medium", &.{
        "Groups reflect parsed evidence only; raw CI artifacts remain the audit source.",
    });
    try obj.put(scratch, "failure_count", .{ .integer = integerField(ingest_obj, "failure_count") orelse 0 });
    try obj.put(scratch, "parser_confidence", copyField(ingest_obj, "parser_confidence", .{ .string = "low" }));
    try obj.put(scratch, "by_file", .{ .array = by_file });
    try obj.put(scratch, "by_kind", .{ .array = by_kind });
    try obj.put(scratch, "ingest", ingest);
    return support.structured(allocator, .{ .object = obj });
}

/// Executes the zig release plan workflow and returns an allocator-owned structured result.
pub fn zigReleasePlan(_: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var plan = release_intelligence.plan(scratch, .{
        .validation = support.argString(args, "validation"),
        .ci = support.argString(args, "ci"),
        .api = support.argString(args, "api"),
        .docs = support.argString(args, "docs"),
        .dependencies = support.argString(args, "dependencies"),
        .security = support.argString(args, "security"),
        .changelog = support.argString(args, "changelog"),
    }) catch return error.OutOfMemory;
    defer plan.deinit(scratch);
    var checks = std.json.Array.init(scratch);
    for (plan.checks.items) |check| try checks.append(try releaseEvidenceCheckValue(scratch, check));
    var commands = std.json.Array.init(scratch);
    for ([_][]const u8{
        "zig build test --summary all",
        "zig build tool-index docs-check json-check --summary all",
        "zig build smoke stdio-fixtures --summary all",
        "zig build release-check --summary all",
    }) |cmd| try commands.append(.{ .string = cmd });
    var obj = std.json.ObjectMap.empty;
    try putBase(scratch, &obj, "zig_release_plan", "Observed evidence plus deterministic local release gates", "medium", &.{
        "Unprovided evidence is reported as missing or unknown, never as passed.",
        "Release readiness still depends on the named verification commands and human review of release notes.",
    });
    try obj.put(scratch, "goal", if (support.argString(args, "goal")) |goal| try support.ownedString(scratch, goal) else .null);
    try obj.put(scratch, "checks", .{ .array = checks });
    try obj.put(scratch, "verification_commands", .{ .array = commands });
    try obj.put(scratch, "release_blocked", .{ .bool = plan.release_blocked });
    try obj.put(scratch, "stop_condition", .{ .string = "Do not release until every required evidence item is present and release-check passes on the target commit." });
    return support.structured(allocator, .{ .object = obj });
}

/// Executes the zig semver suggest workflow and returns an allocator-owned structured result.
pub fn zigSemverSuggest(_: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const suggestion = release_intelligence.suggestSemver(.{
        .api_diff = support.argString(args, "api_diff") orelse "",
        .changelog = support.argString(args, "changelog") orelse "",
        .release_notes = support.argString(args, "release_notes") orelse "",
    });
    var reasons = std.json.Array.init(scratch);
    try reasons.append(.{ .string = suggestion.reason });
    var obj = std.json.ObjectMap.empty;
    try putBase(scratch, &obj, "zig_semver_suggest", "Textual API/release evidence classifier", "medium", &.{
        "Semver suggestion is conservative advice over supplied evidence, not a release decision.",
        "Generated APIs, behavior changes, and ecosystem commitments require maintainer review.",
    });
    try obj.put(scratch, "current_version", if (support.argString(args, "current_version")) |version| try support.ownedString(scratch, version) else .null);
    try obj.put(scratch, "suggested_bump", .{ .string = suggestion.bump.text() });
    try obj.put(scratch, "reasons", .{ .array = reasons });
    try obj.put(scratch, "verify_with", try stringArrayValue(scratch, &.{ "zig_api_check", "release notes review", "project semver policy" }));
    return support.structured(allocator, .{ .object = obj });
}

/// Executes the zig release notes draft workflow and returns an allocator-owned structured result.
pub fn zigReleaseNotesDraft(_: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var draft = release_intelligence.draftNotes(scratch, .{
        .version = support.argString(args, "version"),
        .changes = support.argString(args, "changes"),
        .api_diff = support.argString(args, "api_diff"),
        .validation = support.argString(args, "validation"),
        .ci = support.argString(args, "ci"),
        .dependencies = support.argString(args, "dependencies"),
        .security = support.argString(args, "security"),
    }) catch return error.OutOfMemory;
    defer draft.deinit(scratch);
    var sections = std.json.Array.init(scratch);
    for (draft.sections.items) |section| try sections.append(try releaseNoteSectionValue(scratch, section));
    var obj = std.json.ObjectMap.empty;
    try putBase(scratch, &obj, "zig_release_notes_draft", "Structured release evidence projected into editable notes", "medium", &.{
        "Draft notes preserve supplied evidence but still require maintainer editing.",
        "Absence of a section means no evidence was supplied, not that there were no changes.",
    });
    try obj.put(scratch, "version", if (support.argString(args, "version")) |version| try support.ownedString(scratch, version) else .null);
    try obj.put(scratch, "sections", .{ .array = sections });
    try obj.put(scratch, "markdown", .{ .string = draft.markdown });
    try obj.put(scratch, "requires_review", .{ .bool = draft.requires_review });
    return support.structured(allocator, .{ .object = obj });
}

/// Executes the zig release evidence pack workflow and returns an allocator-owned structured result.
pub fn zigReleaseEvidencePack(_: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var pack = release_intelligence.evidencePack(scratch, .{
        .validation = support.argString(args, "validation"),
        .ci = support.argString(args, "ci"),
        .api = support.argString(args, "api"),
        .docs = support.argString(args, "docs"),
        .dependencies = support.argString(args, "dependencies"),
        .security = support.argString(args, "security"),
        .artifacts = support.argString(args, "artifacts"),
    }) catch return error.OutOfMemory;
    defer pack.deinit(scratch);
    var evidence = std.json.Array.init(scratch);
    for (pack.evidence.items) |pointer| try evidence.append(try releaseEvidencePointerValue(scratch, pointer));
    var obj = std.json.ObjectMap.empty;
    try putBase(scratch, &obj, "zig_release_evidence_pack", "Release evidence packaging from caller-supplied report fragments", "medium", &.{
        "Evidence pack stores pointers and supplied fragments; it does not execute release gates.",
    });
    try obj.put(scratch, "evidence", .{ .array = evidence });
    try obj.put(scratch, "evidence_count", .{ .integer = @intCast(evidence.items.len) });
    try obj.put(scratch, "ready_for_release_review", .{ .bool = pack.ready_for_release_review });
    try obj.put(scratch, "verification_commands", try stringArrayValue(scratch, &.{ "zig build release-check --summary all", "git diff --check" }));
    return support.structured(allocator, .{ .object = obj });
}

/// Executes the zig api baseline init workflow and returns an allocator-owned structured result.
pub fn zigApiBaselineInit(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var scratch_app = support.scratchApp(a, scratch);
    const baseline = apiBaselineValue(scratch, &scratch_app, args, "zig_api_baseline") catch |err| return apiToolError(allocator, "zig_api_baseline_init", "build_baseline", err);
    const output = support.argString(args, "output") orelse default_api_baseline_path;
    const apply = support.argBool(args, "apply", false);
    var bytes: std.ArrayList(u8) = .empty;
    try support.serializeValue(scratch, &bytes, baseline);
    const identity = artifactPreviewIdentityValue(scratch, a, output, bytes.items) catch |err| return apiToolError(allocator, "zig_api_baseline_init", "preview_identity", err);
    const preimage = preimageIdentityForPath(a, scratch, output) catch .null;
    if (apply) {
        writeAndRegisterArtifact(a, scratch, output, bytes.items, "zig_api_baseline_init", "api_baseline", "public API baseline artifact") catch |err| return support.workspacePathErrorResult(a, allocator, "zig_api_baseline_init", output, err);
    }
    var obj = std.json.ObjectMap.empty;
    try putBase(scratch, &obj, "zig_api_baseline_init", "Public declaration snapshot from source text", "medium", &.{
        "Baseline is a heuristic public declaration snapshot; it is not an ABI or behavior contract.",
        "Writes are preview-first and require apply=true.",
    });
    try obj.put(scratch, "baseline", baseline);
    try obj.put(scratch, "output", try support.ownedString(scratch, output));
    try obj.put(scratch, "artifact_identity", identity);
    try obj.put(scratch, "preimage_identity", preimage);
    try obj.put(scratch, "applied", .{ .bool = apply });
    try obj.put(scratch, "requires_apply", .{ .bool = !apply });
    return support.structured(allocator, .{ .object = obj });
}

/// Executes the zig api check workflow and returns an allocator-owned structured result.
pub fn zigApiCheck(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    return apiDiffTool(a, allocator, args, "zig_api_check");
}

/// Executes the zig api docs diff workflow and returns an allocator-owned structured result.
pub fn zigApiDocsDiff(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var scratch_app = support.scratchApp(a, scratch);
    const current = apiBaselineValue(scratch, &scratch_app, args, "zig_api_docs_current") catch |err| return apiToolError(allocator, "zig_api_docs_diff", "build_api_snapshot", err);
    const docs_text = readOptionalTextArg(a, scratch, args, "docs_content", "docs_path", "zig_api_docs_diff") catch |err| return evidenceInputError(a, allocator, "zig_api_docs_diff", args, err);
    const decls = current.object.get("declarations") orelse std.json.Value{ .array = std.json.Array.init(scratch) };
    var undocumented = std.json.Array.init(scratch);
    var documented = std.json.Array.init(scratch);
    if (decls == .array) {
        for (decls.array.items) |decl| {
            const name = declNameField(decl) orelse continue;
            if (docs_text.bytes.len > 0 and std.mem.indexOf(u8, docs_text.bytes, name) != null) {
                try documented.append(decl);
            } else {
                try undocumented.append(decl);
            }
        }
    }
    docs_text.deinit(scratch);
    var obj = std.json.ObjectMap.empty;
    try putBase(scratch, &obj, "zig_api_docs_diff", "Public declaration names compared against project documentation text", "medium", &.{
        "Name matching is textual and does not prove docs are complete, correct, or current.",
    });
    try obj.put(scratch, "api", current);
    try obj.put(scratch, "documented", .{ .array = documented });
    try obj.put(scratch, "undocumented", .{ .array = undocumented });
    try obj.put(scratch, "undocumented_count", .{ .integer = @intCast(undocumented.items.len) });
    try obj.put(scratch, "verify_with", try stringArrayValue(scratch, &.{ "zig_docs_query", "manual API docs review" }));
    return support.structured(allocator, .{ .object = obj });
}

/// Executes the zig dependency update plan workflow and returns an allocator-owned structured result.
pub fn zigDependencyUpdatePlan(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const deps = dependencyInspectionFromArgs(a, arena.allocator(), args) catch |err| return dependencyToolError(allocator, "zig_dependency_update_plan", "read_manifest", err);
    const value = dependencyUpdatePlanValue(arena.allocator(), deps, support.argString(args, "dependency"), support.argString(args, "target_version")) catch return error.OutOfMemory;
    return support.structured(allocator, value);
}

/// Executes the zig dependency fetch check workflow and returns an allocator-owned structured result.
pub fn zigDependencyFetchCheck(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const deps = dependencyInspectionFromArgs(a, arena.allocator(), args) catch |err| return dependencyToolError(allocator, "zig_dependency_fetch_check", "read_manifest", err);
    const value = dependencyFetchCheckValue(arena.allocator(), deps) catch return error.OutOfMemory;
    return support.structured(allocator, value);
}

/// Executes the zig dependency lock audit workflow and returns an allocator-owned structured result.
pub fn zigDependencyLockAudit(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const deps = dependencyInspectionFromArgs(a, scratch, args) catch |err| return dependencyToolError(allocator, "zig_dependency_lock_audit", "read_manifest", err);
    const lock_text = readOptionalTextArg(a, scratch, args, "lockfile", null, "zig_dependency_lock_audit") catch EvidenceInput{ .bytes = "", .source_kind = "missing" };
    defer lock_text.deinit(scratch);
    const value = dependencyLockAuditValue(scratch, deps, lock_text.bytes) catch return error.OutOfMemory;
    return support.structured(allocator, value);
}

/// Executes the zig dependency impact workflow and returns an allocator-owned structured result.
pub fn zigDependencyImpact(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var scratch_app = support.scratchApp(a, arena.allocator());
    const value = dependencyImpactValue(arena.allocator(), &scratch_app, args) catch |err| return dependencyToolError(allocator, "zig_dependency_impact", "impact", err);
    return support.structured(allocator, value);
}

/// Executes the zig sbom workflow and returns an allocator-owned structured result.
pub fn zigSbom(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const deps = dependencyInspectionFromArgs(a, scratch, args) catch |err| return dependencyToolError(allocator, "zig_sbom", "read_manifest", err);
    const sbom = sbomValue(scratch, deps) catch return error.OutOfMemory;
    var bytes: std.ArrayList(u8) = .empty;
    try support.serializeValue(scratch, &bytes, sbom);
    const output = support.argString(args, "output") orelse default_sbom_path;
    const apply = support.argBool(args, "apply", false);
    const identity = artifactPreviewIdentityValue(scratch, a, output, bytes.items) catch |err| return dependencyToolError(allocator, "zig_sbom", "preview_identity", err);
    const preimage = preimageIdentityForPath(a, scratch, output) catch .null;
    if (apply) {
        writeAndRegisterArtifact(a, scratch, output, bytes.items, "zig_sbom", "cyclonedx_sbom", "dependency SBOM generated from build.zig.zon") catch |err| return support.workspacePathErrorResult(a, allocator, "zig_sbom", output, err);
    }
    var obj = std.json.ObjectMap.empty;
    try putBase(scratch, &obj, "zig_sbom", "CycloneDX-style dependency component inventory from build.zig.zon", "medium", &.{
        "SBOM contains manifest-observed dependencies only; transitive packages and resolved package metadata require `zig build --fetch` and external validation.",
    });
    try obj.put(scratch, "sbom", sbom);
    try obj.put(scratch, "output", try support.ownedString(scratch, output));
    try obj.put(scratch, "artifact_identity", identity);
    try obj.put(scratch, "preimage_identity", preimage);
    try obj.put(scratch, "applied", .{ .bool = apply });
    try obj.put(scratch, "requires_apply", .{ .bool = !apply });
    return support.structured(allocator, .{ .object = obj });
}

/// Executes the zig zat scan workflow and returns an allocator-owned structured result.
pub fn zigZatScan(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    return scannerIngestTool(a, allocator, args, "zig_zat_scan", "zat");
}

/// Executes the zig osv scan workflow and returns an allocator-owned structured result.
pub fn zigOsvScan(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    return scannerIngestTool(a, allocator, args, "zig_osv_scan", "osv");
}

/// Executes the zig dependency security report workflow and returns an allocator-owned structured result.
pub fn zigDependencySecurityReport(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const deps = dependencyInspectionFromArgs(a, scratch, args) catch |err| return dependencyToolError(allocator, "zig_dependency_security_report", "read_manifest", err);
    const value = dependencySecurityReportValue(scratch, deps, support.argString(args, "sbom"), support.argString(args, "zat"), support.argString(args, "osv")) catch return error.OutOfMemory;
    return support.structured(allocator, value);
}

/// Executes the zig dependency provenance workflow and returns an allocator-owned structured result.
pub fn zigDependencyProvenance(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const deps = dependencyInspectionFromArgs(a, arena.allocator(), args) catch |err| return dependencyToolError(allocator, "zig_dependency_provenance", "read_manifest", err);
    const value = dependencyProvenanceValue(arena.allocator(), deps) catch return error.OutOfMemory;
    return support.structured(allocator, value);
}

/// Executes the zig dependency license summary workflow and returns an allocator-owned structured result.
pub fn zigDependencyLicenseSummary(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const deps = dependencyInspectionFromArgs(a, scratch, args) catch |err| return dependencyToolError(allocator, "zig_dependency_license_summary", "read_manifest", err);
    const license_text = support.argString(args, "license_text") orelse readRootLicense(a, scratch) catch "";
    const value = dependencyLicenseSummaryValue(scratch, deps, license_text) catch return error.OutOfMemory;
    return support.structured(allocator, value);
}

/// Executes the zig github dependency submit plan workflow and returns an allocator-owned structured result.
pub fn zigGithubDependencySubmitPlan(a: *App, allocator: std.mem.Allocator, args: ?std.json.Value) !Result {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const deps = dependencyInspectionFromArgs(a, arena.allocator(), args) catch |err| return dependencyToolError(allocator, "zig_github_dependency_submit_plan", "read_manifest", err);
    const value = githubDependencySubmitPlanValue(arena.allocator(), deps, support.argString(args, "job"), support.argString(args, "ref"), support.argString(args, "sha")) catch return error.OutOfMemory;
    return support.structured(allocator, value);
}

const PermissiveReleaseWorkspace = struct {
    read_bytes: []const u8,
    read_count: usize = 0,
    write_count: usize = 0,
    resolve_count: usize = 0,

    /// Returns the fixture port table used by this test context.
    fn port(self: *PermissiveReleaseWorkspace) ports.WorkspaceStore {
        // Keep this logic centralized so callers observe one consistent behavior path.
        return .{
            .ptr = self,
            .vtable = &.{
                .resolve = resolve,
                .read = read,
                .write = write,
            },
        };
    }

    /// Fixture resolve: prefixes the request path with /repo and counts the call.
    fn resolve(ptr: *anyopaque, allocator: std.mem.Allocator, request: ports.WorkspaceResolveRequest) ports.PortError!ports.WorkspaceResolveResult {
        const self: *PermissiveReleaseWorkspace = @ptrCast(@alignCast(ptr));
        self.resolve_count += 1;
        return .{ .path = try std.fmt.allocPrint(allocator, "/repo/{s}", .{request.path}), .owns_path = true };
    }

    /// Fixture read: always returns the canned read_bytes regardless of path.
    fn read(ptr: *anyopaque, allocator: std.mem.Allocator, request: ports.WorkspaceReadRequest) ports.PortError!ports.WorkspaceReadResult {
        _ = request;
        const self: *PermissiveReleaseWorkspace = @ptrCast(@alignCast(ptr));
        self.read_count += 1;
        return .{ .bytes = try allocator.dupe(u8, self.read_bytes), .owns_bytes = true };
    }

    /// Fixture write: accepts any write and reports it as a replacement.
    fn write(ptr: *anyopaque, request: ports.WorkspaceWriteRequest) ports.PortError!ports.WorkspaceWriteResult {
        const self: *PermissiveReleaseWorkspace = @ptrCast(@alignCast(ptr));
        self.write_count += 1;
        return .{ .bytes_written = request.bytes.len, .replaced_existing = true };
    }
};

/// Returns a typed context backed by this fixture or runtime state.
fn releaseWorkflowTestContext(command_runner: ports.CommandRunner, workspace_store: ports.WorkspaceStore, workspace_scanner: ports.WorkspaceScanner) app_context.ReleaseWorkflowContext {
    // Route through a single workflow path so policy checks run in a consistent order.
    return .{
        .workspace = .{ .root = "/repo", .cache_root = "/repo/.zigars-cache", .transport = "test" },
        .tool_paths = .{ .zig = "zig", .zls = "zls", .zflame = "zflame", .diff_folded = "diff-folded" },
        .timeouts = .{ .command_ms = 1000, .zls_ms = 1000 },
        .command_runner = command_runner,
        .workspace_store = workspace_store,
        .workspace_scanner = workspace_scanner,
        .tool_manifest = undefined,
    };
}

test "release workflows parse CI artifacts and group failures" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const junit = try ciIngestValue(allocator, .{
        .bytes =
        \\<testsuite>
        \\  <testcase classname="unit" name="case">
        \\    <failure message="boom">src/main.zig:1:1: error: bad</failure>
        \\  </testcase>
        \\</testsuite>
        ,
        .source_kind = "inline_content",
    }, "auto", 10);
    try std.testing.expectEqualStrings("junit", junit.object.get("format").?.string);
    try std.testing.expectEqual(@as(i64, 1), junit.object.get("failure_count").?.integer);

    const sarif = try ciIngestValue(allocator, .{
        .bytes =
        \\{"runs":[{"results":[{"level":"error","message":{"text":"bad thing"},"locations":[{"physicalLocation":{"artifactLocation":{"uri":"src/main.zig"},"region":{"startLine":12}}}]}]}]}
        ,
        .source_kind = "inline_content",
        .path = "results.sarif",
    }, "auto", 10);
    try std.testing.expectEqualStrings("sarif", sarif.object.get("format").?.string);
    const sarif_failure = sarif.object.get("failures").?.array.items[0].object;
    try std.testing.expectEqualStrings("src/main.zig", sarif_failure.get("path").?.string);
    try std.testing.expectEqual(@as(i64, 12), sarif_failure.get("line").?.integer);

    const sarif_missing_location = try ciIngestValue(allocator, .{
        .bytes =
        \\{"runs":[{"results":[{"level":"warning","message":{"markdown":"missing location"},"locations":[{"physicalLocation":{"artifactLocation":{},"region":{}}}]}]}]}
        ,
        .source_kind = "inline_content",
    }, "auto", 10);
    const missing_failure = sarif_missing_location.object.get("failures").?.array.items[0].object;
    try std.testing.expect(missing_failure.get("path").? == .null);
    try std.testing.expect(missing_failure.get("line").? == .null);
    try std.testing.expectEqualStrings("log", detectCiFormat("auto", "plain log"));

    var failures = std.json.Array.init(allocator);
    try failures.append(junit.object.get("failures").?.array.items[0]);
    try failures.append(junit.object.get("failures").?.array.items[0]);
    var groups = std.json.Array.init(allocator);
    try groupFailures(allocator, .{ .array = failures }, "failure_kind", &groups);
    try std.testing.expectEqual(@as(i64, 2), groups.items[0].object.get("count").?.integer);

    // CI-reported and caller-listed paths are quoted in the repro commands.
    var hostile_failure = std.json.ObjectMap.empty;
    try hostile_failure.put(allocator, "path", .{ .string = "src/my dir/it's $(id).zig" });
    var hostile_failures = std.json.Array.init(allocator);
    try hostile_failures.append(.{ .object = hostile_failure });
    var commands = std.json.Array.init(allocator);
    try appendCiReproCommands(allocator, &commands, .{ .array = hostile_failures });
    try appendChangedFileCommands(allocator, &commands, "src/ok.zig,-x.zig");
    try std.testing.expectEqualStrings("zig ast-check 'src/my dir/it'\\''s $(id).zig'", commands.items[0].string);
    try std.testing.expectEqualStrings("zig test 'src/my dir/it'\\''s $(id).zig'", commands.items[1].string);
    try std.testing.expectEqualStrings("zig ast-check src/ok.zig", commands.items[2].string);
    try std.testing.expectEqualStrings("zig test ./-x.zig", commands.items[5].string);
}

test "release workflows cover API diff helper edges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const snapshot = (try publicDeclSnapshotValue(allocator, "src/api.zig",
        \\pub fn run() void {}
        \\pub const Thing = struct {};
        \\pub var state: usize = 0;
        \\
    )).array;
    try std.testing.expectEqual(@as(usize, 3), snapshot.items.len);
    try std.testing.expectEqualStrings("run", declName("pub fn run() void {}", "fn").?);
    try std.testing.expectEqualStrings("Thing", declName("pub const Thing = struct {};", "const").?);
    try std.testing.expectEqualStrings("state", declName("pub var state: usize = 0;", "var").?);
    try std.testing.expectEqualStrings("c_api", declName("pub extern c_api", "extern").?);
    try std.testing.expectEqualStrings("entry", declName("export entry", "export").?);
    try std.testing.expect(declName("pub usingnamespace Foo;", "namespace") == null);

    var before_obj = std.json.ObjectMap.empty;
    try before_obj.put(allocator, "name", .{ .string = "run" });
    try before_obj.put(allocator, "signature", .{ .string = "pub fn run() void {}" });
    var after_obj = std.json.ObjectMap.empty;
    try after_obj.put(allocator, "name", .{ .string = "run" });
    try after_obj.put(allocator, "signature", .{ .string = "pub fn run(value: u8) void {}" });
    var before = std.json.Array.init(allocator);
    try before.append(.{ .object = before_obj });
    var after = std.json.Array.init(allocator);
    try after.append(.{ .object = after_obj });
    var added = std.json.Array.init(allocator);
    var removed = std.json.Array.init(allocator);
    var changed = std.json.Array.init(allocator);
    try comparePublicDecls(allocator, before, after, &added, &removed, &changed);
    try std.testing.expectEqual(@as(usize, 1), changed.items.len);
    try std.testing.expect(declSignature(.{ .string = "not-object" }) == null);

    const parsed_array = (try parseBaselineText(allocator,
        \\[{"name":"run","signature":"pub fn run() void {}"}]
    )).object;
    try std.testing.expectEqualStrings("zig_api_baseline", parsed_array.get("kind").?.string);
}

test "release workflows cover dependency projections and classifiers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const deps = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"dependencies":[{"name":"alpha","url":"https://example.invalid/a.tar.gz","hash":"h1"},{"name":"beta","url":"https://example.invalid/b.tar.gz"},{"name":"local","path":"vendor/local"}],"issues":["pin beta hash"]}
    , .{});
    const deps_value = deps.value;

    const update = (try dependencyUpdatePlanValue(allocator, deps_value, "alpha", "1.2.3")).object;
    try std.testing.expectEqual(@as(i64, 1), update.get("plan_count").?.integer);
    const fetch = (try dependencyFetchCheckValue(allocator, deps_value)).object;
    try std.testing.expectEqual(@as(i64, 1), fetch.get("missing_hash_count").?.integer);
    const lock = (try dependencyLockAuditValue(allocator, deps_value, "")).object;
    try std.testing.expect(lock.get("issue_count").?.integer >= 2);
    const sbom = (try sbomValue(allocator, deps_value)).object;
    try std.testing.expectEqualStrings("CycloneDX", sbom.get("bomFormat").?.string);
    const security = (try dependencySecurityReportValue(allocator, deps_value, "CVE-2026-0001", "vulnerable", "GHSA-test")).object;
    try std.testing.expectEqualStrings("review_required", security.get("risk").?.string);
    const provenance = (try dependencyProvenanceValue(allocator, deps_value)).object;
    try std.testing.expectEqual(@as(i64, 3), provenance.get("dependency_count").?.integer);
    const licenses = (try dependencyLicenseSummaryValue(allocator, deps_value, "Apache License\n")).object;
    try std.testing.expectEqual(@as(i64, 3), licenses.get("dependency_license_unknown_count").?.integer);
    const submit = (try githubDependencySubmitPlanValue(allocator, deps_value, "deps", "refs/heads/main", "abc")).object;
    try std.testing.expectEqualStrings("deps", submit.get("payload").?.object.get("job").?.string);

    try std.testing.expectEqualStrings("MIT", detectLicenseName("MIT License").?);
    try std.testing.expectEqualStrings("GPL", detectLicenseName("GNU GENERAL PUBLIC LICENSE").?);
    try std.testing.expectEqualStrings("BSD", detectLicenseName("BSD 3-Clause").?);
    try std.testing.expectEqualStrings("unknown", detectLicenseName("Custom terms").?);
    try std.testing.expect(detectLicenseName("") == null);

    const shortened = try shortString(allocator, "  abcdefgh  ", 3);
    try std.testing.expectEqualStrings("abc...", shortened);
}

test "release workflows exercise workspace backed tools scans and artifact writes" {
    const fakes = @import("../../../testing/fakes/root.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var command = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    var workspace = PermissiveReleaseWorkspace{ .read_bytes = "old artifact" };
    var app = App.init(releaseWorkflowTestContext(command.port(), workspace.port(), scanner.port()), allocator);

    const baseline_args = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"content":"pub fn run() void {}","output":"api.json","apply":true}
    , .{});
    const baseline = try zigApiBaselineInit(&app, allocator, baseline_args.value);
    try std.testing.expect(baseline.value.object.get("applied").?.bool);

    const sbom_args = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"manifest":".{\n  .dependencies = .{\n    .alpha = .{ .url = \"https://example.invalid/a.tar.gz\", .hash = \"h1\" },\n  },\n}\n","output":"sbom.json","apply":true}
    , .{});
    const sbom = try zigSbom(&app, allocator, sbom_args.value);
    try std.testing.expect(sbom.value.object.get("applied").?.bool);

    workspace.read_bytes = "pub fn run() void {}\n";
    const api_check_args = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"file":"src/api.zig","baseline":"[{\"name\":\"run\",\"signature\":\"pub fn run() void {}\"}]"}
    , .{});
    const api_check = try zigApiCheck(&app, allocator, api_check_args.value);
    try std.testing.expect(api_check.value.object.get("ok").?.bool);

    workspace.read_bytes = "run docs";
    const docs_args = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"content":"pub fn run() void {}","docs_path":"README.md"}
    , .{});
    const docs_diff = try zigApiDocsDiff(&app, allocator, docs_args.value);
    try std.testing.expectEqual(@as(i64, 0), docs_diff.value.object.get("undocumented_count").?.integer);
    try std.testing.expectEqual(@as(usize, 1), docs_diff.value.object.get("documented").?.array.items.len);

    workspace.read_bytes = "plain log";
    const ci_args = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"path":"ci.log","format":"auto"}
    , .{});
    const ci_result = try zigCiIngest(&app, allocator, ci_args.value);
    try std.testing.expectEqualStrings("log", ci_result.value.object.get("format").?.string);

    try scanner.expectScan(.{
        .path_prefix = "",
        .max_files = 500,
        .provenance = "release.collect_public_decls",
    }, &.{ "src/api.zig", ".zig-cache/generated.zig" });
    workspace.read_bytes = "pub fn run() void {}\n";
    const workspace_baseline = try apiBaselineValue(allocator, &app, null, "workspace_snapshot");
    try std.testing.expectEqual(@as(i64, 1), workspace_baseline.object.get("declaration_count").?.integer);

    workspace.read_bytes = "{\"kind\":\"zig_api_baseline\",\"declarations\":[],\"declaration_count\":0}";
    const default_baseline = try apiBaselineFromArgs(&app, allocator, null);
    try std.testing.expectEqualStrings("zig_api_baseline", default_baseline.object.get("kind").?.string);

    try std.testing.expect(workspace.read_count >= 5);
    try std.testing.expectEqual(@as(usize, 2), workspace.write_count);
    try std.testing.expect(workspace.resolve_count >= 5);
    try scanner.verify();
}

test "release workflows cover evidence and workspace error helpers" {
    const fakes = @import("../../../testing/fakes/root.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var command = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command.deinit();
    var scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    var workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer workspace.deinit();
    var app = App.init(releaseWorkflowTestContext(command.port(), workspace.port(), scanner.port()), allocator);

    const path_args = try std.json.parseFromSlice(std.json.Value, allocator, "{\"path\":\"ci.log\"}", .{});
    try workspace.expectReadError(.{
        .path = "ci.log",
        .max_bytes = 8 * 1024 * 1024,
        .provenance = "arch110-workflow-read",
    }, error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, readEvidenceInput(&app, allocator, path_args.value, "zig_ci_ingest", true));
    try workspace.expectReadError(.{
        .path = "ci.log",
        .max_bytes = 8 * 1024 * 1024,
        .provenance = "arch110-workflow-read",
    }, error.PathOutsideWorkspace);
    try std.testing.expectError(error.PathOutsideWorkspace, readEvidenceInput(&app, allocator, path_args.value, "zig_ci_ingest", true));
    try workspace.expectReadError(.{
        .path = "ci.log",
        .max_bytes = 8 * 1024 * 1024,
        .provenance = "arch110-workflow-read",
    }, error.FileNotFound);
    try std.testing.expectError(error.FileNotFound, readEvidenceInput(&app, allocator, path_args.value, "zig_ci_ingest", true));

    const missing = try evidenceInputError(&app, allocator, "zig_ci_ingest", null, error.MissingEvidence);
    try std.testing.expect(missing.is_error);
    const path_error = try evidenceInputError(&app, allocator, "zig_ci_ingest", path_args.value, error.PathOutsideWorkspace);
    try std.testing.expect(path_error.is_error);
    const generic = try evidenceInputError(&app, allocator, "zig_ci_ingest", path_args.value, error.FileNotFound);
    try std.testing.expect(generic.is_error);
    const api_error = try apiToolError(allocator, "zig_api_check", "read_baseline", error.FileNotFound);
    try std.testing.expect(api_error.is_error);
    const dependency_error = try dependencyToolError(allocator, "zig_sbom", "read_manifest", error.FileNotFound);
    try std.testing.expect(dependency_error.is_error);

    try workspace.expectReadError(.{
        .path = "secret.json",
        .max_bytes = 16 * 1024 * 1024,
        .provenance = "arch110-workflow-read",
    }, error.AccessDenied);
    try std.testing.expectError(error.AccessDenied, preimageIdentityForPath(&app, allocator, "secret.json"));

    try workspace.expectReadError(.{
        .path = "LICENSE",
        .max_bytes = 1024 * 1024,
        .provenance = "arch110-workflow-read",
    }, error.FileNotFound);
    try workspace.expectReadError(.{
        .path = "LICENSE.md",
        .max_bytes = 1024 * 1024,
        .provenance = "arch110-workflow-read",
    }, error.FileNotFound);
    try workspace.expectReadError(.{
        .path = "COPYING",
        .max_bytes = 1024 * 1024,
        .provenance = "arch110-workflow-read",
    }, error.FileNotFound);
    try std.testing.expectEqualStrings("", try readRootLicense(&app, allocator));

    try workspace.expectRead(.{
        .path = "LICENSE",
        .max_bytes = 1024 * 1024,
        .provenance = "arch110-workflow-read",
    }, "MIT License\n");
    const license = try readRootLicense(&app, allocator);
    defer allocator.free(license);
    try std.testing.expectEqualStrings("MIT License\n", license);

    try workspace.verify();
}
