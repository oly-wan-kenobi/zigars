//! Release decision helpers for plan completeness, semver, and changelog evidence wiring.
const std = @import("std");

const release_model = @import("../../../domain/release/release_model.zig");

/// Carries release plan request data across use case and port boundaries.
pub const ReleasePlanRequest = struct {
    validation: ?[]const u8 = null,
    ci: ?[]const u8 = null,
    api: ?[]const u8 = null,
    docs: ?[]const u8 = null,
    dependencies: ?[]const u8 = null,
    security: ?[]const u8 = null,
    changelog: ?[]const u8 = null,
};

/// Carries semver request data across use case and port boundaries.
pub const SemverRequest = struct {
    api_diff: []const u8 = "",
    changelog: []const u8 = "",
    release_notes: []const u8 = "",
};

/// Carries release notes request data across use case and port boundaries.
pub const ReleaseNotesRequest = struct {
    version: ?[]const u8 = null,
    changes: ?[]const u8 = null,
    api_diff: ?[]const u8 = null,
    validation: ?[]const u8 = null,
    ci: ?[]const u8 = null,
    dependencies: ?[]const u8 = null,
    security: ?[]const u8 = null,
};

/// Carries evidence pack request data across use case and port boundaries.
pub const EvidencePackRequest = struct {
    validation: ?[]const u8 = null,
    ci: ?[]const u8 = null,
    api: ?[]const u8 = null,
    docs: ?[]const u8 = null,
    dependencies: ?[]const u8 = null,
    security: ?[]const u8 = null,
    artifacts: ?[]const u8 = null,
};

/// Shared release plan result type used by this workflow module.
pub const ReleasePlan = release_model.ReleasePlan;
/// Shared evidence check result type used by this workflow module.
pub const EvidenceCheck = release_model.EvidenceCheck;
/// Shared semver suggestion result type used by this workflow module.
pub const SemverSuggestion = release_model.SemverSuggestion;
/// Shared release notes draft result type used by this workflow module.
pub const ReleaseNotesDraft = release_model.ReleaseNotesDraft;
/// Shared release note section result type used by this workflow module.
pub const ReleaseNoteSection = release_model.ReleaseNoteSection;
/// Shared evidence pack result type used by this workflow module.
pub const EvidencePack = release_model.EvidencePack;
/// Shared evidence pointer result type used by this workflow module.
pub const EvidencePointer = release_model.EvidencePointer;
/// Number of evidence slots a pack's caller actually filled.
pub const providedCount = release_model.providedCount;

/// Builds a release readiness plan over the seven fixed evidence categories,
/// pairing each caller-supplied fragment (or its absence) with the command that
/// would verify it. Unprovided or blank categories are reported as missing,
/// never as passed, and gate evidence (validation, CI, docs, dependencies,
/// security) that reports a failure is `failing`; either blocks the release.
/// Returns an allocator-owned ReleasePlan the caller must deinit.
pub fn plan(allocator: std.mem.Allocator, request: ReleasePlanRequest) !ReleasePlan {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return release_model.buildReleasePlan(allocator, &.{
        .{ .name = "validation", .text = request.validation, .verify_with = "zigars_validation_run or zig build test", .reports_outcome = true },
        .{ .name = "ci", .text = request.ci, .verify_with = "zig_ci_ingest plus local repro plan", .reports_outcome = true },
        .{ .name = "api", .text = request.api, .verify_with = "zig_api_check" },
        .{ .name = "docs", .text = request.docs, .verify_with = "zig build docs-check and snippet checks", .reports_outcome = true },
        .{ .name = "dependencies", .text = request.dependencies, .verify_with = "zig_dependency_fetch_check and lock audit", .reports_outcome = true },
        .{ .name = "security", .text = request.security, .verify_with = "zig_dependency_security_report", .reports_outcome = true },
        .{ .name = "changelog", .text = request.changelog, .verify_with = "release notes review" },
    });
}

/// Suggests a conservative semver bump from API-diff/changelog/notes evidence.
/// A JSON API diff is read by its fields; free text is matched on whole words
/// with negations honoured. Advisory only: it classifies supplied evidence and
/// does not inspect real code or make the release decision. Borrows the
/// request strings; `allocator` only backs the temporary API-diff parse and the
/// returned suggestion owns nothing.
pub fn suggestSemver(allocator: std.mem.Allocator, request: SemverRequest) error{OutOfMemory}!SemverSuggestion {
    return release_model.suggestSemver(allocator, request.api_diff, request.changelog, request.release_notes);
}

/// Drafts editable release notes from supplied evidence fragments, emitting one
/// section per non-empty input. An omitted section means no evidence was given,
/// not that nothing changed; the draft always flags requires_review. Returns an
/// allocator-owned ReleaseNotesDraft the caller must deinit.
pub fn draftNotes(allocator: std.mem.Allocator, request: ReleaseNotesRequest) !ReleaseNotesDraft {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return release_model.draftReleaseNotes(allocator, request.version, &.{
        .{ .title = "Changes", .text = request.changes },
        .{ .title = "API", .text = request.api_diff },
        .{ .title = "Validation", .text = request.validation },
        .{ .title = "CI", .text = request.ci },
        .{ .title = "Dependencies", .text = request.dependencies },
        .{ .title = "Security", .text = request.security },
    });
}

/// Assembles a release evidence pack of seven pointer slots from caller-supplied
/// report fragments. It stores pointers and provided/absent flags only; it does
/// not execute any release gate. Returns an allocator-owned EvidencePack the
/// caller must deinit.
pub fn evidencePack(allocator: std.mem.Allocator, request: EvidencePackRequest) !EvidencePack {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return release_model.buildEvidencePack(allocator, &.{
        .{ .name = "validation", .text = request.validation },
        .{ .name = "ci", .text = request.ci },
        .{ .name = "api", .text = request.api },
        .{ .name = "docs", .text = request.docs },
        .{ .name = "dependencies", .text = request.dependencies },
        .{ .name = "security", .text = request.security },
        .{ .name = "artifacts", .text = request.artifacts },
    });
}
