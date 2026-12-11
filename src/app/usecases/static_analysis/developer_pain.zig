//! Zig-specific developer-pain analyzers for migration, memory, safety, and
//! comptime review workflows.
const std = @import("std");
const command_timeouts = @import("../../../domain/command_timeouts.zig");

const app_context = @import("../../context.zig");
const ports = @import("../../ports.zig");
const layout_probes = @import("layout_probes.zig");
const migration_catalog = @import("../../../domain/zig/migration_catalog.zig");
const toolchain_awareness = @import("toolchain_awareness.zig");
const workspace_scans = @import("workspace_scans.zig");

/// Default scan limit for Phase 4 parser-backed analyzers.
pub const default_limit: usize = 200;
const max_source_read = workspace_scans.default_source_read_limit;

/// Workspace source scan request.
pub const SourceScanRequest = struct {
    path: ?[]const u8 = null,
    limit: usize = default_limit,
    measure: bool = false,
    targets: ?[]const u8 = null,
    allow_project_comptime: bool = false,
    timeout_ms: ?u64 = null,
};

/// Text or file-backed log analysis request.
pub const TextEvidenceRequest = struct {
    text: ?[]const u8 = null,
    path: ?[]const u8 = null,
    limit: usize = default_limit,
};

/// Comptime diagnostic request.
pub const ComptimeDiagnoseRequest = struct {
    text: ?[]const u8 = null,
    path: ?[]const u8 = null,
    diagnostic: ?[]const u8 = null,
    limit: usize = default_limit,
};

const SourceRecord = struct {
    file: []const u8,
    bytes: []const u8,

    fn deinit(self: SourceRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.file);
        allocator.free(self.bytes);
    }
};

const SourceSet = struct {
    sources: []SourceRecord,
    skipped_files: usize,
    partial_files: usize,
    /// How much of the workspace the scan covered; owns its paths.
    coverage: workspace_scans.ScanCoverage = .{},

    /// Writes scan coverage, skipped files and completeness onto a result.
    fn putCoverage(self: SourceSet, allocator: std.mem.Allocator, obj: *std.json.ObjectMap) !void {
        try workspace_scans.putResultCoverage(allocator, obj, self.coverage, self.skipped_files);
        try obj.put(allocator, "walk_errors", .{ .integer = @intCast(self.coverage.unreadable_dir_count) });
    }

    fn deinit(self: SourceSet, allocator: std.mem.Allocator) void {
        for (self.sources) |source| source.deinit(allocator);
        allocator.free(self.sources);
        self.coverage.deinit(allocator);
    }
};

/// Release migration scan request.
pub const MigrationScanRequest = struct {
    path: ?[]const u8 = null,
    limit: usize = default_limit,
    /// Explicit migration; null picks the one ending at the project's Zig release.
    migration: ?migration_catalog.Migration = null,
};

/// Confidence tallies for migration findings.
const ConfidenceCounts = struct {
    exact: usize = 0,
    likely: usize = 0,
    manual_review: usize = 0,

    fn add(self: *ConfidenceCounts, confidence: migration_catalog.Confidence) void {
        switch (confidence) {
            .exact => self.exact += 1,
            .likely => self.likely += 1,
            .manual_review => self.manual_review += 1,
        }
    }
};

/// Finds likely Zig release migration sites without editing source. The
/// migration table is the `migration` argument, else the one that ends at
/// the project's Zig release (the cached `zig version` or build.zig.zon
/// minimum; this pure-analysis tool never spawns): 0.15-0.16 std.io/std.Io
/// for 0.16 projects, 0.16-0.17 language, std, and build changes for 0.17
/// projects and when the version is unknown.
pub fn ioMigrationScanValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: MigrationScanRequest) ports.PortError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const project = try toolchain_awareness.cachedProjectVersionInfo(allocator, context);
    const selection: migration_catalog.Selection = if (request.migration) |migration|
        .{ .migration = migration, .reason = "argument" }
    else
        migration_catalog.defaultFor(project.version);
    const migration = selection.migration;

    var sources = try loadSources(allocator, context, .{ .path = request.path, .limit = request.limit }, "static_analysis.io_migration_scan");
    defer sources.deinit(allocator);

    var findings = std.json.Array.init(allocator);
    var counts: ConfidenceCounts = .{};
    for (sources.sources) |source| {
        try appendMigrationFindings(allocator, &findings, source, migration, request.limit, &counts);
        if (findings.items.len >= request.limit) break;
    }

    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_io_migration_scan" });
    try obj.put(allocator, "migration", .{ .string = migration.text() });
    try obj.put(allocator, "migration_selection", .{ .string = selection.reason });
    try obj.put(allocator, "available_migrations", try stringArrayValue(allocator, &migration_catalog.migration_names));
    try obj.put(allocator, "project_zig_version", if (project.version) |version| .{ .string = version } else .null);
    try obj.put(allocator, "project_version_source", .{ .string = project.source });
    try obj.put(allocator, "from_version", .{ .string = migration.fromVersion() });
    try obj.put(allocator, "to_version", .{ .string = migration.toVersion() });
    try obj.put(allocator, "findings", .{ .array = findings });
    try obj.put(allocator, "finding_count", .{ .integer = @intCast(findings.items.len) });
    try obj.put(allocator, "confidence_counts", try confidenceCountsValue(allocator, counts.exact, counts.likely, counts.manual_review));
    try obj.put(allocator, "rules", try migrationRulesValue(allocator, migration));
    try obj.put(allocator, "notes", try stringArrayValue(allocator, migration_catalog.migrationNotes(migration)));
    const release_safe = try std.fmt.allocPrint(allocator, "zig build -Doptimize={s}", .{try toolchain_awareness.projectOptimizeModeName(allocator, context, .safe)});
    const verification: []const []const u8 = switch (migration) {
        .@"0.15-0.16" => &.{ "zig fmt --check .", "zig build test", release_safe },
        .@"0.16-0.17" => &.{ "zig fmt --check .", "zig build test", release_safe, "zig build --help", "zig ast-check <file> for each ** or @cImport finding" },
    };
    try obj.put(allocator, "suggested_verification_commands", try stringArrayValue(allocator, verification));
    try obj.put(allocator, "partial_file_count", .{ .integer = @intCast(sources.partial_files) });
    try sources.putCoverage(allocator, &obj);
    return .{ .object = obj };
}

/// The rule table of a migration, without the per-line matchers.
fn migrationRulesValue(allocator: std.mem.Allocator, migration: migration_catalog.Migration) !std.json.Value {
    var rules = std.json.Array.init(allocator);
    for (migration.rules()) |rule| {
        var item = std.json.ObjectMap.empty;
        try item.put(allocator, "id", .{ .string = rule.id });
        try item.put(allocator, "pattern", .{ .string = rule.pattern });
        try item.put(allocator, "replacement", .{ .string = rule.replacement });
        try item.put(allocator, "confidence", .{ .string = rule.confidence.text() });
        try item.put(allocator, "change", .{ .string = rule.kind.text() });
        try item.put(allocator, "verification_command", .{ .string = rule.verify_with });
        try item.put(allocator, "fmt_auto_migrates", .{ .bool = rule.fmt_auto_migrates });
        try rules.append(.{ .object = item });
    }
    return .{ .array = rules };
}

/// Parses GPA leak stderr and groups repeated allocation traces.
pub fn leakTriageValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: TextEvidenceRequest) ports.PortError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const evidence = try loadTextEvidence(allocator, context, request, "static_analysis.leak_triage");
    defer allocator.free(evidence.text);

    var groups = std.json.Array.init(allocator);
    var leak_count: usize = 0;
    var malformed_count: usize = 0;
    try appendLeakGroups(allocator, &groups, evidence.text, request.limit, &leak_count, &malformed_count);

    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_leak_triage" });
    try obj.put(allocator, "source", try ownedString(allocator, evidence.source));
    try obj.put(allocator, "leak_count", .{ .integer = @intCast(leak_count) });
    try obj.put(allocator, "group_count", .{ .integer = @intCast(groups.items.len) });
    try obj.put(allocator, "malformed_trace_count", .{ .integer = @intCast(malformed_count) });
    try obj.put(allocator, "groups", .{ .array = groups });
    try obj.put(allocator, "symbolizer_status", .{ .string = "unavailable" });
    try obj.put(allocator, "evidence_basis", .{ .string = "GPA leak stderr text; groups use repeated first Zig stack frame when present" });
    try obj.put(allocator, "limitations", try stringArrayValue(allocator, &.{
        "No external symbolizer is executed by this parser-only tool.",
        "Optimized builds and stripped binaries can omit useful allocation frames.",
    }));
    return .{ .object = obj };
}

/// Diagnoses likely comptime failures from source snippets and compiler text.
pub fn comptimeDiagnoseValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: ComptimeDiagnoseRequest) ports.PortError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const source_text: TextEvidence = if (request.text != null or request.path != null)
        try loadTextEvidence(allocator, context, .{ .text = request.text, .path = request.path, .limit = request.limit }, "static_analysis.comptime_diagnose")
    else
        TextEvidence{ .text = try allocator.dupe(u8, ""), .source = "none" };
    defer allocator.free(source_text.text);

    var findings = std.json.Array.init(allocator);
    if (request.diagnostic) |diagnostic| try appendComptimeDiagnosticFindings(allocator, &findings, diagnostic, request.limit);
    try appendComptimeSourceFindings(allocator, &findings, source_text.text, source_text.source, request.limit);

    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_comptime_diagnose" });
    try obj.put(allocator, "analysis_mode", .{ .string = "parser_only" });
    try obj.put(allocator, "source", try ownedString(allocator, source_text.source));
    try obj.put(allocator, "findings", .{ .array = findings });
    try obj.put(allocator, "finding_count", .{ .integer = @intCast(findings.items.len) });
    try obj.put(allocator, "runtime_tainted_operands", try runtimeTaintedOperandsValue(allocator, source_text.text, request.diagnostic));
    try obj.put(allocator, "likely_fixes", try stringArrayValue(allocator, &.{
        "Move runtime-only values out of comptime contexts or make the dependency an explicit comptime parameter.",
        "Prefer inline loops or comptime-known tables only when all operands are compile-time known.",
        "Use the compiler diagnostic location as the source of truth before applying a fix.",
    }));
    try obj.put(allocator, "limitations", try stringArrayValue(allocator, &.{
        "This tool does not execute compiler probes or evaluate comptime code.",
        "Parser-only evidence can identify likely causes but cannot prove Zig semantic requirements.",
    }));
    return .{ .object = obj };
}

/// Catalogs layout-sensitive declarations for review and optional ABI probing.
pub fn memoryLayoutValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: SourceScanRequest) ports.PortError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var sources = try loadSources(allocator, context, request, "static_analysis.memory_layout");
    defer sources.deinit(allocator);

    var candidates = std.json.Array.init(allocator);
    for (sources.sources) |source| {
        try appendMemoryLayoutCandidates(allocator, &candidates, source, request.limit);
        if (candidates.items.len >= request.limit) break;
    }

    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_memory_layout" });
    try obj.put(allocator, "analysis_mode", .{ .string = "parser_backed_line_catalog" });
    try obj.put(allocator, "candidates", .{ .array = candidates });
    try obj.put(allocator, "candidate_count", .{ .integer = @intCast(candidates.items.len) });
    try obj.put(allocator, "probe_status", .{ .string = "not_executed" });
    try obj.put(allocator, "measurement_mode", .{ .string = if (request.measure) "requested" else "parser_only" });
    try obj.put(allocator, "evidence_basis", .{ .string = "comment/string-masked source scan for struct, union, enum, opaque, packed, and extern layout declarations" });
    try obj.put(allocator, "limitations", try stringArrayValue(allocator, &.{
        "Layout candidates are source declarations; actual size, alignment, and offsets require compiler probes for a concrete target.",
        "Nested anonymous container declarations may need manual review.",
    }));
    try sources.putCoverage(allocator, &obj);
    if (request.measure) {
        const declarations = try collectLayoutProbeDeclarations(allocator, sources, request.limit, false);
        defer declarations.deinit(allocator);
        const evidence = try layout_probes.compilerEvidenceValue(allocator, context, declarations.declarations, .{
            .tool_name = "zig_memory_layout",
            .targets = request.targets,
            .timeout_ms = request.timeout_ms orelse normalizedTimeout(context.timeouts.command_ms),
            .allow_project_comptime = request.allow_project_comptime,
            .compare_targets = false,
        });
        try attachCompilerEvidence(allocator, &obj, evidence, false);
    }
    return .{ .object = obj };
}

/// Catalogs unsafe or boundary-sensitive Zig operations for review.
pub fn unsafeOperationsAuditValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: SourceScanRequest) ports.PortError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var sources = try loadSources(allocator, context, request, "static_analysis.unsafe_operations_audit");
    defer sources.deinit(allocator);

    var operations = std.json.Array.init(allocator);
    var high: usize = 0;
    var medium: usize = 0;
    for (sources.sources) |source| {
        try appendUnsafeOperations(allocator, &operations, source, request.limit, &high, &medium);
        if (operations.items.len >= request.limit) break;
    }

    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_unsafe_operations_audit" });
    try obj.put(allocator, "operations", .{ .array = operations });
    try obj.put(allocator, "operation_count", .{ .integer = @intCast(operations.items.len) });
    try obj.put(allocator, "high_severity_count", .{ .integer = @intCast(high) });
    try obj.put(allocator, "medium_severity_count", .{ .integer = @intCast(medium) });
    try obj.put(allocator, "evidence_basis", .{ .string = "comment/string-masked line scan for unsafe builtins, unreachable paths, runtime-safety toggles, packed/extern boundaries, volatile, and anyopaque" });
    try obj.put(allocator, "recommended_cross_checks", try stringArrayValue(allocator, &.{ "zig_safety_site_catalog", "zig build test", "code review at FFI and pointer boundaries" }));
    try obj.put(allocator, "limitations", try stringArrayValue(allocator, &.{
        "The audit is a review catalog and does not prove an operation is incorrect.",
        "Semantic safety depends on invariants that may live outside the matched line.",
    }));
    try sources.putCoverage(allocator, &obj);
    return .{ .object = obj };
}

/// Produces a bounded ABI layout probe plan without executing compiler probes.
pub fn abiLayoutDiffValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: SourceScanRequest) ports.PortError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var sources = try loadSources(allocator, context, request, "static_analysis.abi_layout_diff");
    defer sources.deinit(allocator);

    var probes = std.json.Array.init(allocator);
    for (sources.sources) |source| {
        try appendAbiProbePlans(allocator, &probes, source, request.limit);
        if (probes.items.len >= request.limit) break;
    }

    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_abi_layout_diff" });
    try obj.put(allocator, "analysis_mode", .{ .string = "probe_plan_only" });
    try obj.put(allocator, "backend_status", .{ .string = "compiler_probe_not_executed" });
    try obj.put(allocator, "measurement_mode", .{ .string = if (request.measure) "requested" else "parser_only" });
    try obj.put(allocator, "probes", .{ .array = probes });
    try obj.put(allocator, "probe_count", .{ .integer = @intCast(probes.items.len) });
    try obj.put(allocator, "cache_layout", .{ .string = ".zigars-cache/abi-layout/<probe-id>.zig plus .zigars-cache/abi-layout/cache when compiler probing is enabled" });
    try obj.put(allocator, "limitations", try stringArrayValue(allocator, &.{
        "Parser-only mode does not execute compiler probes.",
        "Actual ABI differences require concrete target pairs and generated @sizeOf/@alignOf/@offsetOf/@bitOffsetOf code.",
    }));
    try sources.putCoverage(allocator, &obj);
    if (request.measure) {
        const declarations = try collectLayoutProbeDeclarations(allocator, sources, request.limit, true);
        defer declarations.deinit(allocator);
        const evidence = try layout_probes.compilerEvidenceValue(allocator, context, declarations.declarations, .{
            .tool_name = "zig_abi_layout_diff",
            .targets = request.targets,
            .timeout_ms = request.timeout_ms orelse normalizedTimeout(context.timeouts.command_ms),
            .allow_project_comptime = request.allow_project_comptime,
            .compare_targets = true,
        });
        try attachCompilerEvidence(allocator, &obj, evidence, true);
    }
    return .{ .object = obj };
}

const TextEvidence = struct {
    text: []u8,
    source: []const u8,
};

fn loadTextEvidence(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: TextEvidenceRequest, provenance: []const u8) ports.PortError!TextEvidence {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (request.text) |text| return .{ .text = try allocator.dupe(u8, text), .source = "inline_text" };
    const path = request.path orelse return .{ .text = try allocator.dupe(u8, ""), .source = "empty" };
    const read = try context.workspace_store.read(allocator, .{
        .path = path,
        .max_bytes = max_source_read,
        .provenance = provenance,
    });
    defer read.deinit(allocator);
    return .{ .text = try allocator.dupe(u8, read.bytes), .source = path };
}

/// Reads the Zig sources a scan request names: one `.zig` file, or the files
/// under `path` (the workspace when null). `request.limit` caps returned
/// records, not files, so the scan covers at least
/// `workspace_scans.record_scan_floor` files, and `coverage` says whether
/// the cap or an unreadable directory still left files out. Unreadable files
/// are counted in `skipped_files`.
fn loadSources(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: SourceScanRequest, provenance: []const u8) ports.PortError!SourceSet {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (request.path) |path| {
        if (std.mem.endsWith(u8, path, ".zig")) {
            const read = try context.workspace_store.read(allocator, .{
                .path = path,
                .max_bytes = max_source_read,
                .provenance = provenance,
            });
            defer read.deinit(allocator);
            const file = try allocator.dupe(u8, path);
            errdefer allocator.free(file);
            const bytes = try allocator.dupe(u8, read.bytes);
            errdefer allocator.free(bytes);
            const slice = try allocator.alloc(SourceRecord, 1);
            slice[0] = .{ .file = file, .bytes = bytes };
            return .{ .sources = slice, .skipped_files = 0, .partial_files = 0, .coverage = .{ .limit = 1, .matched_file_count = 1 } };
        }
    }

    const scan_limit = workspace_scans.recordScanLimit(request.limit);
    var scan = try context.workspace_scanner.scanZigFiles(allocator, .{
        .path_prefix = request.path orelse "",
        .max_files = scan_limit,
        .provenance = provenance,
    });
    defer scan.deinit(allocator);

    var sources: std.ArrayList(SourceRecord) = .empty;
    var skipped: usize = 0;
    defer {
        for (sources.items) |source| source.deinit(allocator);
        sources.deinit(allocator);
    }

    // The scanner reports paths relative to the scanned prefix directory;
    // reads and findings need workspace-relative paths.
    const prefix = std.mem.trimEnd(u8, request.path orelse "", "/");
    for (scan.files) |file| {
        const rel_path = if (prefix.len == 0 or std.mem.eql(u8, prefix, "."))
            try allocator.dupe(u8, file.path)
        else
            try std.fmt.allocPrint(allocator, "{s}/{s}", .{ prefix, file.path });
        var rel_owned = true;
        defer if (rel_owned) allocator.free(rel_path);
        const read = context.workspace_store.read(allocator, .{
            .path = rel_path,
            .max_bytes = max_source_read,
            .provenance = provenance,
        }) catch {
            skipped += 1;
            continue;
        };
        defer read.deinit(allocator);
        const bytes = try allocator.dupe(u8, read.bytes);
        errdefer allocator.free(bytes);
        try sources.append(allocator, .{ .file = rel_path, .bytes = bytes });
        rel_owned = false;
    }

    // Skipped directories are named relative to the scanned prefix too.
    const coverage = try workspace_scans.ScanCoverage.fromScan(scan_limit, scan).clone(allocator, prefix);
    errdefer coverage.deinit(allocator);
    return .{
        .sources = try sources.toOwnedSlice(allocator),
        .skipped_files = skipped,
        .partial_files = 0,
        .coverage = coverage,
    };
}

/// Appends one finding per matching rule per line (each rule at most once a
/// line) until `limit` findings exist; finding strings are owned by `allocator`.
fn appendMigrationFindings(
    allocator: std.mem.Allocator,
    findings: *std.json.Array,
    source: SourceRecord,
    migration: migration_catalog.Migration,
    limit: usize,
    counts: *ConfidenceCounts,
) !void {
    // Append in deterministic order so completion and snapshot output remain stable.
    var matches: std.ArrayList(migration_catalog.LineMatch) = .empty;
    defer {
        for (matches.items) |match| match.deinit(allocator);
        matches.deinit(allocator);
    }
    var lines = std.mem.splitScalar(u8, source.bytes, '\n');
    var line_no: usize = 1;
    while (lines.next()) |raw_line| : (line_no += 1) {
        if (findings.items.len >= limit) return;
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        for (matches.items) |match| match.deinit(allocator);
        matches.clearRetainingCapacity();
        try migration_catalog.matchLine(allocator, migration.rules(), line, &matches);
        for (matches.items) |match| {
            if (findings.items.len >= limit) return;
            counts.add(match.confidence);
            const rule = match.rule.*;
            var item = std.json.ObjectMap.empty;
            try item.put(allocator, "file", try ownedString(allocator, source.file));
            try item.put(allocator, "line", .{ .integer = @intCast(line_no) });
            try item.put(allocator, "column", .{ .integer = @intCast(match.column) });
            try item.put(allocator, "rule_id", .{ .string = rule.id });
            try item.put(allocator, "change", .{ .string = rule.kind.text() });
            try item.put(allocator, "pattern", .{ .string = rule.pattern });
            try item.put(allocator, "matched", .{ .string = match.matched });
            try item.put(allocator, "suggested_replacement", try ownedString(allocator, match.replacement));
            try item.put(allocator, "confidence", .{ .string = match.confidence.text() });
            try item.put(allocator, "note", .{ .string = rule.note });
            try item.put(allocator, "verification_command", .{ .string = try migration_catalog.verificationCommand(allocator, rule, source.file) });
            try item.put(allocator, "fmt_auto_migrates", .{ .bool = rule.fmt_auto_migrates });
            try item.put(allocator, "text", try ownedString(allocator, std.mem.trim(u8, line, " \t")));
            try findings.append(.{ .object = item });
        }
    }
}

fn appendLeakGroups(allocator: std.mem.Allocator, groups: *std.json.Array, text: []const u8, limit: usize, leak_count: *usize, malformed_count: *usize) !void {
    // Append in deterministic order so completion and snapshot output remain stable.
    var current_key: ?[]const u8 = null;
    var current_count: usize = 0;
    var current_frames = std.json.Array.init(allocator);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (isLeakStart(trimmed)) {
            if (current_key != null) try flushLeakGroup(allocator, groups, current_key.?, current_count, current_frames);
            leak_count.* += 1;
            current_key = "unresolved allocation site";
            current_count = 1;
            current_frames = std.json.Array.init(allocator);
            continue;
        }
        if (current_key == null) continue;
        if (std.mem.indexOf(u8, trimmed, ".zig:") != null) {
            if (std.mem.eql(u8, current_key.?, "unresolved allocation site")) current_key = try allocator.dupe(u8, trimmed);
            if (current_frames.items.len < 8) try current_frames.append(try ownedString(allocator, trimmed));
        }
    }
    if (current_key != null) try flushLeakGroup(allocator, groups, current_key.?, current_count, current_frames);
    if (leak_count.* == 0 and std.mem.indexOf(u8, text, ".zig:") != null) malformed_count.* += 1;
    if (groups.items.len > limit) groups.items.len = limit;
}

fn flushLeakGroup(allocator: std.mem.Allocator, groups: *std.json.Array, key: []const u8, count: usize, frames: std.json.Array) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    for (groups.items) |*existing| {
        if (existing.* != .object) continue;
        const existing_key = existing.object.get("allocation_site") orelse continue;
        if (existing_key != .string or !std.mem.eql(u8, existing_key.string, key)) continue;
        const old = existing.object.get("count").?.integer;
        try existing.object.put(allocator, "count", .{ .integer = old + @as(i64, @intCast(count)) });
        return;
    }
    var item = std.json.ObjectMap.empty;
    try item.put(allocator, "allocation_site", try ownedString(allocator, key));
    try item.put(allocator, "count", .{ .integer = @intCast(count) });
    try item.put(allocator, "frames", .{ .array = frames });
    try item.put(allocator, "confidence", .{ .string = if (std.mem.eql(u8, key, "unresolved allocation site")) "low" else "medium" });
    try groups.append(.{ .object = item });
}

fn appendComptimeDiagnosticFindings(allocator: std.mem.Allocator, findings: *std.json.Array, diagnostic: []const u8, limit: usize) !void {
    // Append in deterministic order so completion and snapshot output remain stable.
    var lines = std.mem.splitScalar(u8, diagnostic, '\n');
    var line_no: usize = 1;
    while (lines.next()) |line| : (line_no += 1) {
        if (findings.items.len >= limit) return;
        const cause = comptimeDiagnosticCause(line) orelse continue;
        var item = std.json.ObjectMap.empty;
        try item.put(allocator, "source", .{ .string = "compiler_diagnostic_text" });
        try item.put(allocator, "line", .{ .integer = @intCast(line_no) });
        try item.put(allocator, "likely_cause", .{ .string = cause });
        try item.put(allocator, "confidence", .{ .string = "medium" });
        try item.put(allocator, "text", try ownedString(allocator, std.mem.trim(u8, line, " \t\r")));
        try findings.append(.{ .object = item });
    }
}

fn appendComptimeSourceFindings(allocator: std.mem.Allocator, findings: *std.json.Array, text: []const u8, source: []const u8, limit: usize) !void {
    // Append in deterministic order so completion and snapshot output remain stable.
    var lines = std.mem.splitScalar(u8, text, '\n');
    var line_no: usize = 1;
    while (lines.next()) |line| : (line_no += 1) {
        if (findings.items.len >= limit) return;
        const sanitized = try sanitizeCodeLine(allocator, line);
        defer allocator.free(sanitized);
        const cause = comptimeSourceCause(sanitized) orelse continue;
        var item = std.json.ObjectMap.empty;
        try item.put(allocator, "source", try ownedString(allocator, source));
        try item.put(allocator, "line", .{ .integer = @intCast(line_no) });
        try item.put(allocator, "likely_cause", .{ .string = cause });
        try item.put(allocator, "confidence", .{ .string = "low" });
        try item.put(allocator, "text", try ownedString(allocator, std.mem.trim(u8, line, " \t")));
        try findings.append(.{ .object = item });
    }
}

fn appendMemoryLayoutCandidates(allocator: std.mem.Allocator, candidates: *std.json.Array, source: SourceRecord, limit: usize) !void {
    // Append in deterministic order so completion and snapshot output remain stable.
    var lines = std.mem.splitScalar(u8, source.bytes, '\n');
    var line_no: usize = 1;
    while (lines.next()) |line| : (line_no += 1) {
        if (candidates.items.len >= limit) return;
        const sanitized = try sanitizeCodeLine(allocator, line);
        defer allocator.free(sanitized);
        const kind = layoutKind(sanitized) orelse continue;
        var item = std.json.ObjectMap.empty;
        try item.put(allocator, "file", try ownedString(allocator, source.file));
        try item.put(allocator, "line", .{ .integer = @intCast(line_no) });
        try item.put(allocator, "kind", .{ .string = kind });
        try item.put(allocator, "layout_sensitivity", .{ .string = layoutSensitivity(kind) });
        try item.put(allocator, "probe_recommendation", .{ .string = "probe @sizeOf, @alignOf, and field @offsetOf for concrete target triples before ABI claims" });
        try item.put(allocator, "text", try ownedString(allocator, std.mem.trim(u8, line, " \t")));
        try candidates.append(.{ .object = item });
    }
}

fn appendUnsafeOperations(allocator: std.mem.Allocator, operations: *std.json.Array, source: SourceRecord, limit: usize, high: *usize, medium: *usize) !void {
    // Append in deterministic order so completion and snapshot output remain stable.
    var lines = std.mem.splitScalar(u8, source.bytes, '\n');
    var line_no: usize = 1;
    while (lines.next()) |line| : (line_no += 1) {
        if (operations.items.len >= limit) return;
        const sanitized = try sanitizeCodeLine(allocator, line);
        defer allocator.free(sanitized);
        const kind = unsafeKind(sanitized) orelse continue;
        const severity = unsafeSeverity(kind);
        if (std.mem.eql(u8, severity, "high")) high.* += 1 else medium.* += 1;
        var item = std.json.ObjectMap.empty;
        try item.put(allocator, "file", try ownedString(allocator, source.file));
        try item.put(allocator, "line", .{ .integer = @intCast(line_no) });
        try item.put(allocator, "kind", .{ .string = kind });
        try item.put(allocator, "severity", .{ .string = severity });
        try item.put(allocator, "review_prompt", .{ .string = unsafeReviewPrompt(kind) });
        try item.put(allocator, "text", try ownedString(allocator, std.mem.trim(u8, line, " \t")));
        try operations.append(.{ .object = item });
    }
}

fn appendAbiProbePlans(allocator: std.mem.Allocator, probes: *std.json.Array, source: SourceRecord, limit: usize) !void {
    // Append in deterministic order so completion and snapshot output remain stable.
    var lines = std.mem.splitScalar(u8, source.bytes, '\n');
    var line_no: usize = 1;
    while (lines.next()) |line| : (line_no += 1) {
        if (probes.items.len >= limit) return;
        const sanitized = try sanitizeCodeLine(allocator, line);
        defer allocator.free(sanitized);
        const kind = layoutKind(sanitized) orelse continue;
        if (!std.mem.eql(u8, kind, "extern_struct") and !std.mem.eql(u8, kind, "packed_struct") and !std.mem.eql(u8, kind, "extern_union") and !std.mem.eql(u8, kind, "packed_union")) continue;
        var item = std.json.ObjectMap.empty;
        try item.put(allocator, "file", try ownedString(allocator, source.file));
        try item.put(allocator, "line", .{ .integer = @intCast(line_no) });
        try item.put(allocator, "kind", .{ .string = kind });
        try item.put(allocator, "planned_measurements", try stringArrayValue(allocator, &.{ "@sizeOf", "@alignOf", "@offsetOf for named fields", "@bitOffsetOf for packed/bit-sensitive fields" }));
        try item.put(allocator, "argv_shape", try stringArrayValue(allocator, &.{ "zig", "build-obj", ".zigars-cache/abi-layout/<probe>.zig", "-target", "<target>", "-fno-emit-bin", "--cache-dir", ".zigars-cache/abi-layout/cache" }));
        try item.put(allocator, "text", try ownedString(allocator, std.mem.trim(u8, line, " \t")));
        try probes.append(.{ .object = item });
    }
}

fn collectLayoutProbeDeclarations(allocator: std.mem.Allocator, sources: SourceSet, limit: usize, abi_only: bool) !layout_probes.DeclarationSet {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var declarations: std.ArrayList(layout_probes.LayoutDeclaration) = .empty;
    errdefer {
        for (declarations.items) |declaration| declaration.deinit(allocator);
        declarations.deinit(allocator);
    }
    for (sources.sources) |source| {
        try layout_probes.appendDeclarations(allocator, &declarations, source.file, source.bytes, limit, abi_only);
        if (declarations.items.len >= limit) break;
    }
    return .{ .declarations = try declarations.toOwnedSlice(allocator) };
}

fn attachCompilerEvidence(allocator: std.mem.Allocator, obj: *std.json.ObjectMap, evidence: std.json.Value, abi_diff: bool) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (evidence == .object) {
        if (evidence.object.get("backend_status")) |status| if (status == .string) {
            try obj.put(allocator, if (abi_diff) "backend_status" else "probe_status", .{ .string = status.string });
        };
        if (evidence.object.get("measurement_mode")) |mode| if (mode == .string) {
            try obj.put(allocator, "measurement_mode", .{ .string = mode.string });
        };
        if (evidence.object.get("measurement_count")) |count| try obj.put(allocator, "measurement_count", count);
        if (evidence.object.get("unsupported_count")) |count| try obj.put(allocator, "unsupported_count", count);
        if (abi_diff) {
            if (evidence.object.get("layout_differences")) |differences| try obj.put(allocator, "layout_differences", differences);
            if (evidence.object.get("unchanged_layouts")) |unchanged| try obj.put(allocator, "unchanged_layouts", unchanged);
        }
    }
    try obj.put(allocator, "compiler_evidence", evidence);
}

fn normalizedTimeout(timeout_ms: i64) u64 {
    return @intCast(command_timeouts.clampPerCall(timeout_ms));
}

fn sanitizeCodeLine(allocator: std.mem.Allocator, line: []const u8) ![]u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var out = try allocator.alloc(u8, line.len);
    var in_string = false;
    var escaped = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (!in_string and i + 1 < line.len and line[i] == '/' and line[i + 1] == '/') {
            @memset(out[i..], ' ');
            break;
        }
        if (line[i] == '"' and !escaped) {
            in_string = !in_string;
            out[i] = ' ';
            continue;
        }
        escaped = in_string and line[i] == '\\' and !escaped;
        out[i] = if (in_string) ' ' else line[i];
        if (line[i] != '\\') escaped = false;
    }
    return out;
}

fn isLeakStart(line: []const u8) bool {
    return std.mem.indexOf(u8, line, "leaked") != null and
        (std.mem.indexOf(u8, line, "memory address") != null or std.mem.indexOf(u8, line, "error(gpa)") != null);
}

fn comptimeDiagnosticCause(line: []const u8) ?[]const u8 {
    if (std.mem.indexOf(u8, line, "unable to resolve comptime value") != null) return "runtime-known value required in comptime-known position";
    if (std.mem.indexOf(u8, line, "must be comptime-known") != null) return "operand or type parameter is not comptime-known";
    if (std.mem.indexOf(u8, line, "depends on runtime control flow") != null) return "comptime expression depends on runtime control flow";
    if (std.mem.indexOf(u8, line, "comptime call") != null) return "called function cannot be evaluated at comptime";
    return null;
}

fn comptimeSourceCause(line: []const u8) ?[]const u8 {
    if (std.mem.indexOf(u8, line, "comptime ") != null and std.mem.indexOf(u8, line, "var ") != null) return "mutable comptime state may depend on runtime-fed values";
    if (std.mem.indexOf(u8, line, "inline for") != null or std.mem.indexOf(u8, line, "inline while") != null) return "inline loop requires comptime-known iteration shape";
    if (std.mem.indexOf(u8, line, "@field(") != null or std.mem.indexOf(u8, line, "@hasDecl(") != null) return "reflection builtin requires comptime-known type/name operands";
    if (std.mem.indexOf(u8, line, "@TypeOf(") != null or std.mem.indexOf(u8, line, "@typeInfo(") != null) return "type reflection result may force comptime-known operands";
    return null;
}

fn runtimeTaintedOperandsValue(allocator: std.mem.Allocator, source: []const u8, diagnostic: ?[]const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var array = std.json.Array.init(allocator);
    if (diagnostic) |text| {
        if (std.mem.indexOf(u8, text, "runtime") != null) try array.append(.{ .string = "compiler diagnostic mentions runtime dependency" });
    }
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "var ") != null and std.mem.indexOf(u8, line, "comptime") == null) {
            try array.append(.{ .string = "runtime var near comptime-sensitive source snippet" });
            break;
        }
    }
    return .{ .array = array };
}

fn layoutKind(line: []const u8) ?[]const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (std.mem.indexOf(u8, line, "extern struct") != null) return "extern_struct";
    if (std.mem.indexOf(u8, line, "packed struct") != null) return "packed_struct";
    if (std.mem.indexOf(u8, line, "extern union") != null) return "extern_union";
    if (std.mem.indexOf(u8, line, "packed union") != null) return "packed_union";
    if (std.mem.indexOf(u8, line, "struct") != null) return "struct";
    if (std.mem.indexOf(u8, line, "union") != null) return "union";
    if (std.mem.indexOf(u8, line, "enum") != null) return "enum";
    if (std.mem.indexOf(u8, line, "opaque") != null) return "opaque";
    return null;
}

fn layoutSensitivity(kind: []const u8) []const u8 {
    if (std.mem.startsWith(u8, kind, "extern") or std.mem.startsWith(u8, kind, "packed")) return "high";
    if (std.mem.eql(u8, kind, "opaque")) return "ffi_boundary";
    return "target_dependent";
}

fn unsafeKind(line: []const u8) ?[]const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (std.mem.indexOf(u8, line, "@setRuntimeSafety(false)") != null) return "runtime_safety_disabled";
    if (std.mem.indexOf(u8, line, "catch unreachable") != null) return "catch_unreachable";
    if (std.mem.indexOf(u8, line, "unreachable") != null) return "unreachable";
    if (std.mem.indexOf(u8, line, "@ptrCast(") != null) return "ptr_cast";
    if (std.mem.indexOf(u8, line, "@alignCast(") != null) return "align_cast";
    if (std.mem.indexOf(u8, line, "@bitCast(") != null) return "bit_cast";
    if (std.mem.indexOf(u8, line, "@intFromPtr(") != null or std.mem.indexOf(u8, line, "@ptrFromInt(") != null) return "pointer_integer_cast";
    if (std.mem.indexOf(u8, line, "@enumFromInt(") != null or std.mem.indexOf(u8, line, "@truncate(") != null) return "unchecked_integer_cast";
    if (std.mem.indexOf(u8, line, "allowzero") != null) return "allowzero_pointer";
    if (std.mem.indexOf(u8, line, "volatile") != null) return "volatile_boundary";
    if (std.mem.indexOf(u8, line, "anyopaque") != null) return "opaque_pointer_boundary";
    if (std.mem.indexOf(u8, line, "extern ") != null) return "extern_boundary";
    if (std.mem.indexOf(u8, line, "packed struct") != null or std.mem.indexOf(u8, line, "packed union") != null) return "packed_layout_boundary";
    return null;
}

fn unsafeSeverity(kind: []const u8) []const u8 {
    if (std.mem.eql(u8, kind, "runtime_safety_disabled") or
        std.mem.eql(u8, kind, "pointer_integer_cast") or
        std.mem.eql(u8, kind, "ptr_cast") or
        std.mem.eql(u8, kind, "catch_unreachable")) return "high";
    return "medium";
}

fn unsafeReviewPrompt(kind: []const u8) []const u8 {
    if (std.mem.eql(u8, kind, "runtime_safety_disabled")) return "Confirm why runtime safety is disabled and whether tests cover the unsafe region.";
    if (std.mem.eql(u8, kind, "ptr_cast") or std.mem.eql(u8, kind, "align_cast")) return "Verify pointer provenance, alignment, lifetime, and aliasing invariants.";
    if (std.mem.eql(u8, kind, "extern_boundary")) return "Verify ABI, ownership, and error contracts at the foreign boundary.";
    return "Review the local invariant that makes this operation safe.";
}

fn confidenceCountsValue(allocator: std.mem.Allocator, exact: usize, likely: usize, manual: usize) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "exact", .{ .integer = @intCast(exact) });
    try obj.put(allocator, "likely", .{ .integer = @intCast(likely) });
    try obj.put(allocator, "manual_review", .{ .integer = @intCast(manual) });
    return .{ .object = obj };
}

fn ownedString(allocator: std.mem.Allocator, value: []const u8) !std.json.Value {
    return .{ .string = try allocator.dupe(u8, value) };
}

fn stringArrayValue(allocator: std.mem.Allocator, values: []const []const u8) !std.json.Value {
    var array = std.json.Array.init(allocator);
    for (values) |value| try array.append(.{ .string = value });
    return .{ .array = array };
}

const fakes = @import("../../../testing/fakes/root.zig");

test "io migration scan masks comments and strings" {
    var fake_scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer fake_scanner.deinit();
    var fake_workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer fake_workspace.deinit();

    try fake_scanner.expectScan(.{ .path_prefix = "", .max_files = workspace_scans.record_scan_floor, .provenance = "static_analysis.io_migration_scan" }, &.{"src/main.zig"});
    try fake_workspace.expectRead(.{ .path = "src/main.zig", .max_bytes = max_source_read, .provenance = "static_analysis.io_migration_scan" },
        \\// std.io.AnyWriter
        \\const msg = "std.io.AnyReader";
        \\const Writer = std.io.AnyWriter;
    );

    const ctx = app_context.StaticAnalysisContext{
        .workspace = .{ .root = "/workspace" },
        .workspace_store = fake_workspace.port(),
        .workspace_scanner = fake_scanner.port(),
    };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try ioMigrationScanValue(arena.allocator(), ctx, .{ .limit = 10, .migration = .@"0.15-0.16" });
    try std.testing.expectEqual(@as(i64, 1), value.object.get("finding_count").?.integer);
    try std.testing.expectEqualStrings("exact", value.object.get("findings").?.array.items[0].object.get("confidence").?.string);
    try std.testing.expectEqualStrings("argument", value.object.get("migration_selection").?.string);
    try std.testing.expectEqualStrings("0.15", value.object.get("from_version").?.string);
    try std.testing.expectEqualStrings("io_any_writer", value.object.get("findings").?.array.items[0].object.get("rule_id").?.string);
    // Unknown project toolchain: the optimize spelling both Zig 0.16 and 0.17 accept.
    try std.testing.expectEqualStrings("zig build -Doptimize=ReleaseSafe", value.object.get("suggested_verification_commands").?.array.items[2].string);
}

test "io migration verification command follows the project's Zig optimize spelling" {
    var fake_scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer fake_scanner.deinit();
    var fake_workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer fake_workspace.deinit();
    var zig17: fakes.FakeToolchainVersion = .{ .version = "0.17.1" };
    try fake_scanner.expectScan(.{ .path_prefix = "", .max_files = workspace_scans.record_scan_floor, .provenance = "static_analysis.io_migration_scan" }, &.{});
    const ctx = app_context.StaticAnalysisContext{
        .workspace = .{ .root = "/workspace" },
        .workspace_store = fake_workspace.port(),
        .workspace_scanner = fake_scanner.port(),
        .toolchain_version = zig17.port(),
    };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try ioMigrationScanValue(arena.allocator(), ctx, .{ .limit = 10 });
    try std.testing.expectEqualStrings("zig build -Doptimize=safe", value.object.get("suggested_verification_commands").?.array.items[2].string);
    // Pure analysis: the version comes from the cache, never a probe.
    try std.testing.expectEqual(@as(usize, 0), zig17.probe_calls);
}

test "migration scan defaults to the migration ending at the project's Zig release" {
    var fake_scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer fake_scanner.deinit();
    var fake_workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer fake_workspace.deinit();
    var zig17: fakes.FakeToolchainVersion = .{ .version = "0.17.1" };
    try fake_scanner.expectScan(.{ .path_prefix = "", .max_files = workspace_scans.record_scan_floor, .provenance = "static_analysis.io_migration_scan" }, &.{"src/legacy.zig"});
    try fake_workspace.expectRead(.{ .path = "src/legacy.zig", .max_bytes = max_source_read, .provenance = "static_analysis.io_migration_scan" },
        \\pub const zeros = [_]u8{0} ** 4;
        \\const Writer = std.io.AnyWriter;
        \\fn tag(e: E) u8 {
        \\    return @intFromEnum(e);
        \\}
        \\// zig build --zig-lib-dir /tmp
    );
    const ctx = app_context.StaticAnalysisContext{
        .workspace = .{ .root = "/workspace" },
        .workspace_store = fake_workspace.port(),
        .workspace_scanner = fake_scanner.port(),
        .toolchain_version = zig17.port(),
    };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try ioMigrationScanValue(arena.allocator(), ctx, .{ .limit = 10 });
    const obj = value.object;
    try std.testing.expectEqualStrings("0.16-0.17", obj.get("migration").?.string);
    try std.testing.expectEqualStrings("project_toolchain", obj.get("migration_selection").?.string);
    try std.testing.expectEqualStrings("0.17.1", obj.get("project_zig_version").?.string);
    try std.testing.expectEqualStrings("zig_version", obj.get("project_version_source").?.string);
    try std.testing.expectEqual(@as(i64, 2), obj.get("finding_count").?.integer);
    const repetition = obj.get("findings").?.array.items[0].object;
    try std.testing.expectEqualStrings("repetition_operator", repetition.get("rule_id").?.string);
    try std.testing.expectEqualStrings("**", repetition.get("matched").?.string);
    try std.testing.expectEqual(@as(i64, 1), repetition.get("line").?.integer);
    try std.testing.expectEqual(@as(i64, 28), repetition.get("column").?.integer);
    try std.testing.expectEqualStrings("@as([4]u8, @splat(0))", repetition.get("suggested_replacement").?.string);
    try std.testing.expectEqualStrings("zig ast-check src/legacy.zig", repetition.get("verification_command").?.string);
    const rename = obj.get("findings").?.array.items[1].object;
    try std.testing.expectEqualStrings("int_from_enum", rename.get("rule_id").?.string);
    try std.testing.expect(rename.get("fmt_auto_migrates").?.bool);
    try std.testing.expectEqual(@as(i64, 1), obj.get("confidence_counts").?.object.get("exact").?.integer);
    try std.testing.expectEqual(@as(usize, 17), obj.get("rules").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 2), obj.get("notes").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 0), zig17.probe_calls);
}

test "migration scan picks 0.15-0.16 for a 0.16 project and honors an explicit migration" {
    var fake_scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer fake_scanner.deinit();
    var fake_workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer fake_workspace.deinit();
    var zig16: fakes.FakeToolchainVersion = .{ .version = "0.16.0" };
    const source =
        \\const Writer = std.io.AnyWriter;
        \\pub const zeros = [_]u8{0} ** 4;
    ;
    for (0..2) |_| {
        try fake_scanner.expectScan(.{ .path_prefix = "", .max_files = workspace_scans.record_scan_floor, .provenance = "static_analysis.io_migration_scan" }, &.{"src/a.zig"});
        try fake_workspace.expectRead(.{ .path = "src/a.zig", .max_bytes = max_source_read, .provenance = "static_analysis.io_migration_scan" }, source);
    }
    const ctx = app_context.StaticAnalysisContext{
        .workspace = .{ .root = "/workspace" },
        .workspace_store = fake_workspace.port(),
        .workspace_scanner = fake_scanner.port(),
        .toolchain_version = zig16.port(),
    };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const by_project = try ioMigrationScanValue(arena.allocator(), ctx, .{ .limit = 10 });
    try std.testing.expectEqualStrings("0.15-0.16", by_project.object.get("migration").?.string);
    try std.testing.expectEqual(@as(i64, 1), by_project.object.get("finding_count").?.integer);
    try std.testing.expectEqualStrings("io_any_writer", by_project.object.get("findings").?.array.items[0].object.get("rule_id").?.string);

    const explicit = try ioMigrationScanValue(arena.allocator(), ctx, .{ .limit = 10, .migration = .@"0.16-0.17" });
    try std.testing.expectEqualStrings("argument", explicit.object.get("migration_selection").?.string);
    try std.testing.expectEqual(@as(i64, 1), explicit.object.get("finding_count").?.integer);
    try std.testing.expectEqualStrings("repetition_operator", explicit.object.get("findings").?.array.items[0].object.get("rule_id").?.string);
}

test "directory scans read files relative to the workspace, not the scanned prefix" {
    var fake_scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer fake_scanner.deinit();
    var fake_workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer fake_workspace.deinit();
    // The real scanner walks `src` and returns `legacy_repeat.zig`, not `src/legacy_repeat.zig`.
    try fake_scanner.expectScan(.{ .path_prefix = "src/", .max_files = workspace_scans.record_scan_floor, .provenance = "static_analysis.io_migration_scan" }, &.{"legacy_repeat.zig"});
    try fake_workspace.expectRead(.{ .path = "src/legacy_repeat.zig", .max_bytes = max_source_read, .provenance = "static_analysis.io_migration_scan" }, "pub const zeros = [_]u8{0} ** 4;\n");
    const ctx = app_context.StaticAnalysisContext{
        .workspace = .{ .root = "/workspace" },
        .workspace_store = fake_workspace.port(),
        .workspace_scanner = fake_scanner.port(),
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try ioMigrationScanValue(arena.allocator(), ctx, .{ .path = "src/", .limit = 10, .migration = .@"0.16-0.17" });
    try std.testing.expectEqual(@as(i64, 0), value.object.get("skipped_file_count").?.integer);
    try std.testing.expectEqual(@as(i64, 1), value.object.get("finding_count").?.integer);
    const finding = value.object.get("findings").?.array.items[0].object;
    try std.testing.expectEqualStrings("src/legacy_repeat.zig", finding.get("file").?.string);
    try std.testing.expectEqualStrings("@as([4]u8, @splat(0))", finding.get("suggested_replacement").?.string);
}

test "migration scan without a known project version uses the newest migration" {
    var fake_scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer fake_scanner.deinit();
    var fake_workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer fake_workspace.deinit();
    try fake_scanner.expectScan(.{ .path_prefix = "", .max_files = workspace_scans.record_scan_floor, .provenance = "static_analysis.io_migration_scan" }, &.{});
    const ctx = app_context.StaticAnalysisContext{
        .workspace = .{ .root = "/workspace" },
        .workspace_store = fake_workspace.port(),
        .workspace_scanner = fake_scanner.port(),
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try ioMigrationScanValue(arena.allocator(), ctx, .{ .limit = 10 });
    try std.testing.expectEqualStrings("0.16-0.17", value.object.get("migration").?.string);
    try std.testing.expectEqualStrings("project_version_unknown", value.object.get("migration_selection").?.string);
    try std.testing.expect(value.object.get("project_zig_version").? == .null);
    try std.testing.expectEqualStrings("none", value.object.get("project_version_source").?.string);
}

test "leak triage groups GPA traces by first Zig frame" {
    var fake_workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer fake_workspace.deinit();
    var fake_scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer fake_scanner.deinit();
    const ctx = app_context.StaticAnalysisContext{
        .workspace = .{ .root = "/workspace" },
        .workspace_store = fake_workspace.port(),
        .workspace_scanner = fake_scanner.port(),
    };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try leakTriageValue(arena.allocator(), ctx, .{
        .text =
        \\error(gpa): memory address 0x1 leaked:
        \\    /workspace/src/a.zig:10:5: 0xabc in make (test)
        \\error(gpa): memory address 0x2 leaked:
        \\    /workspace/src/a.zig:10:5: 0xabc in make (test)
        ,
        .limit = 10,
    });
    try std.testing.expectEqual(@as(i64, 2), value.object.get("leak_count").?.integer);
    try std.testing.expectEqual(@as(i64, 1), value.object.get("group_count").?.integer);
}

test "unsafe audit ignores comments and reports ptr casts" {
    var fake_scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer fake_scanner.deinit();
    var fake_workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer fake_workspace.deinit();

    try fake_scanner.expectScan(.{ .path_prefix = "", .max_files = workspace_scans.record_scan_floor, .provenance = "static_analysis.unsafe_operations_audit" }, &.{"src/main.zig"});
    try fake_workspace.expectRead(.{ .path = "src/main.zig", .max_bytes = max_source_read, .provenance = "static_analysis.unsafe_operations_audit" },
        \\// @ptrCast(foo)
        \\const text = "@alignCast(foo)";
        \\const p: *T = @ptrCast(raw);
    );

    const ctx = app_context.StaticAnalysisContext{
        .workspace = .{ .root = "/workspace" },
        .workspace_store = fake_workspace.port(),
        .workspace_scanner = fake_scanner.port(),
    };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try unsafeOperationsAuditValue(arena.allocator(), ctx, .{ .limit = 10 });
    try std.testing.expectEqual(@as(i64, 1), value.object.get("operation_count").?.integer);
    try std.testing.expectEqualStrings("ptr_cast", value.object.get("operations").?.array.items[0].object.get("kind").?.string);
}

test "source scans cover more files than the result limit and report what they left out" {
    var fake_scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer fake_scanner.deinit();
    var fake_workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer fake_workspace.deinit();

    // `limit` caps returned operations: a limit of 1 used to scan one file,
    // so an operation in any later path was never seen.
    const provenance = "static_analysis.unsafe_operations_audit";
    try fake_scanner.expectScan(.{ .path_prefix = "src", .max_files = workspace_scans.record_scan_floor, .provenance = provenance }, &.{ "a.zig", "b.zig", "zz_needle.zig" });
    try fake_workspace.expectRead(.{ .path = "src/a.zig", .max_bytes = max_source_read, .provenance = provenance }, "pub fn a() void {}\n");
    try fake_workspace.expectRead(.{ .path = "src/b.zig", .max_bytes = max_source_read, .provenance = provenance }, "pub fn b() void {}\n");
    try fake_workspace.expectRead(.{ .path = "src/zz_needle.zig", .max_bytes = max_source_read, .provenance = provenance }, "const p: *T = @ptrCast(raw);\n");
    // A truncated scan of a prefix whose sub-directory could not be read.
    try fake_scanner.expectTruncatedScan(.{ .path_prefix = "", .max_files = workspace_scans.record_scan_floor, .provenance = "static_analysis.memory_layout" }, &.{"a.zig"}, workspace_scans.record_scan_floor + 7);
    try fake_workspace.expectRead(.{ .path = "a.zig", .max_bytes = max_source_read, .provenance = "static_analysis.memory_layout" }, "const S = struct {};\n");
    try fake_scanner.expectScanWithUnreadableDirs(.{ .path_prefix = "src", .max_files = workspace_scans.record_scan_floor, .provenance = "static_analysis.abi_layout_diff" }, &.{}, &.{"private"}, 1);

    const ctx = app_context.StaticAnalysisContext{
        .workspace = .{ .root = "/workspace" },
        .workspace_store = fake_workspace.port(),
        .workspace_scanner = fake_scanner.port(),
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const audit = (try unsafeOperationsAuditValue(arena.allocator(), ctx, .{ .path = "src", .limit = 1 })).object;
    try std.testing.expectEqual(@as(i64, 1), audit.get("operation_count").?.integer);
    try std.testing.expectEqualStrings("src/zz_needle.zig", audit.get("operations").?.array.items[0].object.get("file").?.string);
    try std.testing.expect(!audit.get("scan_truncated").?.bool);
    try std.testing.expect(audit.get("result_complete").?.bool);

    const layout = (try memoryLayoutValue(arena.allocator(), ctx, .{ .limit = 5 })).object;
    try std.testing.expect(layout.get("scan_truncated").?.bool);
    try std.testing.expectEqual(@as(i64, 7), layout.get("omitted_file_count").?.integer);
    try std.testing.expect(layout.get("partial_result").?.bool);

    const abi = (try abiLayoutDiffValue(arena.allocator(), ctx, .{ .path = "src", .limit = 5 })).object;
    try std.testing.expectEqual(@as(i64, 1), abi.get("unreadable_dir_count").?.integer);
    try std.testing.expectEqual(@as(i64, 1), abi.get("walk_errors").?.integer);
    try std.testing.expectEqualStrings("src/private", abi.get("unreadable_dirs").?.array.items[0].string);
    try std.testing.expect(!abi.get("result_complete").?.bool);
    try fake_scanner.verify();
    try fake_workspace.verify();
}
