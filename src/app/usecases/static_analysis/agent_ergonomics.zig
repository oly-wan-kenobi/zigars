//! Architecture-neutral agent ergonomics over parser-backed and heuristic
//! workspace evidence.
const std = @import("std");
const shell_words = @import("../../../domain/shell_words.zig");

const app_context = @import("../../context.zig");
const ports = @import("../../ports.zig");
const zig_analysis = @import("../../../domain/zig/analysis.zig");
const project_values = @import("project_values.zig");
const workspace_scans = @import("workspace_scans.zig");

/// Default workspace scan limit used by Phase 3 tools.
pub const default_limit: usize = 200;
const max_source_read = workspace_scans.default_source_read_limit;

/// Import-cycle request fields.
pub const ImportCyclesRequest = struct {
    limit: usize = default_limit,
};

/// Test-name resolution request fields.
pub const TestNameResolveRequest = struct {
    filters: ?[]const u8 = null,
    limit: usize = 500,
};

/// Workspace catalog request fields.
pub const CatalogRequest = struct {
    path: ?[]const u8 = null,
    limit: usize = default_limit,
};

/// Symbol-scoped request fields.
pub const SymbolRequest = struct {
    symbol: []const u8,
    limit: usize = default_limit,
};

/// Change-risk request fields.
pub const ChangeRiskRequest = struct {
    files: ?[]const u8 = null,
    symbols: ?[]const u8 = null,
    diff: ?[]const u8 = null,
    limit: usize = default_limit,
};

/// Insertion-site request fields.
pub const InsertionSitesRequest = struct {
    topic: []const u8,
    path: ?[]const u8 = null,
    limit: usize = 20,
};

const SourceRecord = struct {
    file: []const u8,
    bytes: []const u8,

    fn deinit(self: SourceRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.file);
        allocator.free(self.bytes);
    }
};

const TestRecord = struct {
    file: []const u8,
    line: usize,
    name: ?[]const u8,
    declaration: []const u8,
    command: []const u8,

    fn deinit(self: TestRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.file);
        if (self.name) |value| allocator.free(value);
        allocator.free(self.declaration);
        allocator.free(self.command);
    }
};

const PublicDeclRecord = struct {
    file: []const u8,
    line: usize,
    kind: []const u8,
    name: []const u8,
    signature: []const u8,

    fn deinit(self: PublicDeclRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.file);
        allocator.free(self.kind);
        allocator.free(self.name);
        allocator.free(self.signature);
    }
};

const HelperRecord = struct {
    file: []const u8,
    line: usize,
    name: []const u8,
    kind: []const u8,
    signature: []const u8,

    fn deinit(self: HelperRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.file);
        allocator.free(self.name);
        allocator.free(self.kind);
        allocator.free(self.signature);
    }
};

const WorkspaceSnapshot = struct {
    sources: []SourceRecord,
    tests: []TestRecord,
    public_decls: []PublicDeclRecord,
    helpers: []HelperRecord,
    skipped_files: usize,
    partial_files: usize,
    /// How much of the workspace the scan covered; owns its paths.
    coverage: workspace_scans.ScanCoverage = .{},

    /// Writes scan coverage, skipped files and completeness onto a result.
    fn putCoverage(self: WorkspaceSnapshot, allocator: std.mem.Allocator, obj: *std.json.ObjectMap) !void {
        try workspace_scans.putResultCoverage(allocator, obj, self.coverage, self.skipped_files);
    }

    /// `base` confidence, one tier lower when the scan left files out.
    fn confidence(self: WorkspaceSnapshot, base: []const u8) []const u8 {
        return workspace_scans.coverageConfidence(base, self.coverage);
    }

    fn deinit(self: WorkspaceSnapshot, allocator: std.mem.Allocator) void {
        // Only release owned state here to avoid invalidating borrowed data.
        for (self.sources) |item| item.deinit(allocator);
        allocator.free(self.sources);
        for (self.tests) |item| item.deinit(allocator);
        allocator.free(self.tests);
        for (self.public_decls) |item| item.deinit(allocator);
        allocator.free(self.public_decls);
        for (self.helpers) |item| item.deinit(allocator);
        allocator.free(self.helpers);
        self.coverage.deinit(allocator);
    }
};

const GraphEdge = struct {
    from: usize,
    to: usize,
    import_name: []const u8,
};

/// Finds import SCCs and cycle-oriented graph metadata without applying any
/// project-specific architecture policy.
pub fn importCyclesValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: ImportCyclesRequest) ports.PortError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var graph = try workspace_scans.importGraph(allocator, context, .{ .limit = request.limit });
    defer graph.deinit(allocator);

    var edges: std.ArrayList(GraphEdge) = .empty;
    defer edges.deinit(allocator);
    for (graph.files, 0..) |file, from| {
        for (file.imports) |import_edge| {
            if (try workspaceImportIndex(allocator, graph.files, file.file, import_edge.import)) |to| {
                try edges.append(allocator, .{ .from = from, .to = to, .import_name = import_edge.import });
            }
        }
    }

    const count = graph.files.len;
    var assigned = try allocator.alloc(bool, count);
    defer allocator.free(assigned);
    @memset(assigned, false);

    var cycles = std.json.Array.init(allocator);
    var cycle_paths = std.json.Array.init(allocator);
    var importer_counts = try allocator.alloc(usize, count);
    defer allocator.free(importer_counts);
    @memset(importer_counts, 0);
    for (edges.items) |edge| importer_counts[edge.to] += 1;

    var cycle_node_count: usize = 0;
    var largest_scc: usize = 0;
    for (0..count) |i| {
        if (assigned[i]) continue;
        var members: std.ArrayList(usize) = .empty;
        defer members.deinit(allocator);
        for (i..count) |j| {
            if (assigned[j]) continue;
            if (try mutuallyReachable(allocator, count, edges.items, i, j)) try members.append(allocator, j);
        }
        for (members.items) |member| assigned[member] = true;
        if (!isCycleComponent(members.items, edges.items)) continue;
        cycle_node_count += members.items.len;
        largest_scc = @max(largest_scc, members.items.len);
        const component = try cycleComponentValue(allocator, graph.files, edges.items, importer_counts, members.items);
        try cycles.append(component);
        const path = try cyclePathValue(allocator, graph.files, members.items);
        try cycle_paths.append(path);
    }

    var depths = std.json.Array.init(allocator);
    for (graph.files, 0..) |file, index| {
        var item = std.json.ObjectMap.empty;
        try item.put(allocator, "file", try ownedString(allocator, file.file));
        try item.put(allocator, "depth", .{ .integer = @intCast(try importDepth(allocator, count, edges.items, index)) });
        try item.put(allocator, "importer_count", .{ .integer = @intCast(importer_counts[index]) });
        try depths.append(.{ .object = item });
    }

    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_import_cycles" });
    try obj.put(allocator, "cycles", .{ .array = cycles });
    try obj.put(allocator, "cycle_paths", .{ .array = cycle_paths });
    try obj.put(allocator, "cycle_count", .{ .integer = @intCast(cycles.items.len) });
    try obj.put(allocator, "cycle_node_count", .{ .integer = @intCast(cycle_node_count) });
    try obj.put(allocator, "largest_scc_size", .{ .integer = @intCast(largest_scc) });
    try obj.put(allocator, "topological_depths", .{ .array = depths });
    try obj.put(allocator, "severity", .{ .string = cycleSeverity(largest_scc, cycle_node_count) });
    try obj.put(allocator, "confidence", .{ .string = if (graph.partial()) "low" else "medium" });
    try obj.put(allocator, "policy", .{ .string = "architecture-neutral import-cycle analysis; no zigars layer policy is applied" });
    try obj.put(allocator, "skipped_file_count", .{ .integer = @intCast(graph.skipped_files.len) });
    try graph.putCoverage(allocator, &obj);
    try obj.put(allocator, "omitted_sections", try stringArrayValue(allocator, &.{}));
    return .{ .object = obj };
}

/// Resolves requested test filters to actual parser-backed or heuristic test names.
pub fn testNameResolveValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: TestNameResolveRequest) ports.PortError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var snapshot = try loadWorkspaceSnapshot(allocator, context, request.limit, "static_analysis.test_name_resolve");
    defer snapshot.deinit(allocator);

    var filters = std.ArrayList([]const u8).empty;
    defer filters.deinit(allocator);
    defer freeStringList(allocator, filters.items);
    try appendTokens(allocator, &filters, request.filters);

    var requested = std.json.Array.init(allocator);
    for (filters.items) |filter| try requested.append(try ownedString(allocator, filter));

    var matches = std.json.Array.init(allocator);
    for (snapshot.tests) |test_record| {
        if (matches.items.len >= request.limit) break;
        const name = test_record.name orelse test_record.declaration;
        const match_kind = testFilterMatch(filters.items, name);
        if (filters.items.len > 0 and match_kind == null) continue;
        var item = try testRecordObject(allocator, test_record);
        try item.put(allocator, "match_kind", .{ .string = match_kind orelse "all" });
        try item.put(allocator, "duplicate_name", .{ .bool = testNameCount(snapshot.tests, name) > 1 });
        try matches.append(.{ .object = item });
    }

    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_test_name_resolve" });
    try obj.put(allocator, "requested_filters", .{ .array = requested });
    try obj.put(allocator, "matches", .{ .array = matches });
    try obj.put(allocator, "match_count", .{ .integer = @intCast(matches.items.len) });
    try obj.put(allocator, "test_count", .{ .integer = @intCast(snapshot.tests.len) });
    try obj.put(allocator, "confidence", .{ .string = snapshot.confidence(if (snapshot.partial_files == 0) "high" else "medium") });
    try snapshot.putCoverage(allocator, &obj);
    try obj.put(allocator, "evidence_basis", .{ .string = "std.zig.Ast test declarations with heuristic fallback for partial files" });
    try obj.put(allocator, "limitations", try stringArrayValue(allocator, &.{
        "Filters match declared test names and declarations only; custom build test routing can add or omit test binaries.",
        "Parameterized naming conventions are surfaced as declared names, not expanded runtime cases.",
    }));
    return .{ .object = obj };
}

/// Inventories likely test helpers, fixtures, fakes, and harness utilities.
pub fn testFixtureInventoryValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: CatalogRequest) ports.PortError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var snapshot = try loadWorkspaceSnapshot(allocator, context, request.limit, "static_analysis.test_fixture_inventory");
    defer snapshot.deinit(allocator);

    var listed: std.ArrayList(HelperRecord) = .empty;
    defer listed.deinit(allocator);
    for (snapshot.helpers) |helper| {
        if (listed.items.len >= request.limit) break;
        if (request.path) |prefix| if (!std.mem.startsWith(u8, helper.file, prefix)) continue;
        try listed.append(allocator, helper);
    }
    var use_counter: LineUseCounter = .{ .site_limit = fixture_usage_site_limit };
    defer use_counter.deinit(allocator);
    for (listed.items) |helper| try use_counter.addName(allocator, helper.name);
    try use_counter.countLines(allocator, snapshot.sources);

    var helpers = std.json.Array.init(allocator);
    for (listed.items) |helper| {
        var item = std.json.ObjectMap.empty;
        try item.put(allocator, "name", try ownedString(allocator, helper.name));
        try item.put(allocator, "kind", try ownedString(allocator, helper.kind));
        try item.put(allocator, "file", try ownedString(allocator, helper.file));
        try item.put(allocator, "line", .{ .integer = @intCast(helper.line) });
        try item.put(allocator, "signature", try ownedString(allocator, helper.signature));
        try item.put(allocator, "usage_count", .{ .integer = @intCast(use_counter.usesOutside(snapshot.sources, helper.name, helper.file, helper.line)) });
        try item.put(allocator, "usage_sites", try use_counter.usageSites(allocator, snapshot.sources, helper.name, helper.file, fixture_usage_site_limit));
        try helpers.append(.{ .object = item });
    }

    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_test_fixture_inventory" });
    if (request.path) |path| try obj.put(allocator, "path", try ownedString(allocator, path)) else try obj.put(allocator, "path", .null);
    try obj.put(allocator, "helpers", .{ .array = helpers });
    try obj.put(allocator, "helper_count", .{ .integer = @intCast(helpers.items.len) });
    try obj.put(allocator, "confidence", .{ .string = snapshot.confidence("medium") });
    try snapshot.putCoverage(allocator, &obj);
    try obj.put(allocator, "limitations", try stringArrayValue(allocator, &.{
        "Fixture classification is name- and path-based and should be reviewed before deletion or broad refactors.",
        "Usage counts are source-text occurrences and do not resolve aliases or comptime-selected tests.",
    }));
    return .{ .object = obj };
}

/// Catalogs safety-relevant source sites while ignoring obvious comments and
/// string literal spans on each line.
pub fn safetySiteCatalogValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: CatalogRequest) ports.PortError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var snapshot = try loadWorkspaceSnapshot(allocator, context, request.limit, "static_analysis.safety_site_catalog");
    defer snapshot.deinit(allocator);

    var sites = std.json.Array.init(allocator);
    for (snapshot.sources) |source| {
        if (request.path) |prefix| if (!std.mem.startsWith(u8, source.file, prefix)) continue;
        var lines = std.mem.splitScalar(u8, source.bytes, '\n');
        var line_no: usize = 1;
        while (lines.next()) |line| : (line_no += 1) {
            if (sites.items.len >= request.limit) break;
            const sanitized = try sanitizeCodeLine(allocator, line);
            defer allocator.free(sanitized);
            if (safetyKind(sanitized)) |kind| {
                var item = std.json.ObjectMap.empty;
                try item.put(allocator, "kind", .{ .string = kind });
                try item.put(allocator, "file", try ownedString(allocator, source.file));
                try item.put(allocator, "line", .{ .integer = @intCast(line_no) });
                try item.put(allocator, "text", try ownedString(allocator, std.mem.trim(u8, line, " \t")));
                try item.put(allocator, "confidence", .{ .string = "medium" });
                try sites.append(.{ .object = item });
            }
        }
    }

    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_safety_site_catalog" });
    try obj.put(allocator, "sites", .{ .array = sites });
    try obj.put(allocator, "site_count", .{ .integer = @intCast(sites.items.len) });
    try obj.put(allocator, "confidence", .{ .string = snapshot.confidence("medium") });
    try snapshot.putCoverage(allocator, &obj);
    try obj.put(allocator, "limitations", try stringArrayValue(allocator, &.{
        "Line-level scan masks obvious comments and string spans but does not perform full semantic safety proof.",
        "Unchecked cast categories are review prompts; some are intentional and safe after local invariants are checked.",
    }));
    return .{ .object = obj };
}

/// Maps a symbol to likely tests using test names, source occurrences, and test-file proximity.
pub fn testForSymbolValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: SymbolRequest) ports.PortError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var snapshot = try loadWorkspaceSnapshot(allocator, context, request.limit, "static_analysis.test_for_symbol");
    defer snapshot.deinit(allocator);

    var tests = std.json.Array.init(allocator);
    var commands = std.json.Array.init(allocator);
    for (snapshot.tests) |test_record| {
        if (tests.items.len >= request.limit) break;
        const score = testSymbolScore(snapshot.sources, test_record, request.symbol);
        if (score == 0) continue;
        var item = try testRecordObject(allocator, test_record);
        try item.put(allocator, "score", .{ .integer = @intCast(score) });
        try item.put(allocator, "reason", .{ .string = testSymbolReason(score) });
        try tests.append(.{ .object = item });
        try appendUniqueStringValue(allocator, &commands, test_record.command);
    }
    try appendUniqueStringValue(allocator, &commands, "zig build test");

    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_test_select" });
    try obj.put(allocator, "mode", .{ .string = "symbol" });
    try obj.put(allocator, "symbol", try ownedString(allocator, request.symbol));
    try obj.put(allocator, "candidate_tests", .{ .array = tests });
    try obj.put(allocator, "commands", .{ .array = commands });
    try obj.put(allocator, "coverage_status", .{ .string = if (tests.items.len == 0) "no_direct_matches" else "candidate_matches" });
    try obj.put(allocator, "confidence", .{ .string = snapshot.confidence(if (tests.items.len == 0) "low" else "medium") });
    try snapshot.putCoverage(allocator, &obj);
    try obj.put(allocator, "omitted_sections", try stringArrayValue(allocator, &.{"compiler coverage data"}));
    return .{ .object = obj };
}

/// Builds a directory-level public surface aggregate.
pub fn moduleSurfaceValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: CatalogRequest) ports.PortError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var snapshot = try loadWorkspaceSnapshot(allocator, context, request.limit, "static_analysis.module_surface");
    defer snapshot.deinit(allocator);
    const prefix = request.path orelse "";

    var use_counter: LineUseCounter = .{};
    defer use_counter.deinit(allocator);
    for (snapshot.public_decls) |decl| {
        if (prefix.len > 0 and !std.mem.startsWith(u8, decl.file, prefix)) continue;
        try use_counter.addName(allocator, decl.name);
    }
    try use_counter.countLines(allocator, snapshot.sources);

    // `limit` caps each returned list; the counts cover every match.
    var exports = std.json.Array.init(allocator);
    var reexports = std.json.Array.init(allocator);
    var unused = std.json.Array.init(allocator);
    var export_count: usize = 0;
    var reexport_count: usize = 0;
    var unused_count: usize = 0;
    for (snapshot.public_decls) |decl| {
        if (prefix.len > 0 and !std.mem.startsWith(u8, decl.file, prefix)) continue;
        const uses = use_counter.usesOutside(snapshot.sources, decl.name, decl.file, decl.line);
        const reexport = std.mem.indexOf(u8, decl.signature, "@import(") != null;
        export_count += 1;
        if (reexport) reexport_count += 1;
        if (uses == 0) unused_count += 1;
        if (exports.items.len < request.limit) {
            var item = try publicDeclObject(allocator, decl);
            try item.put(allocator, "consumer_reference_count", .{ .integer = @intCast(uses) });
            try exports.append(.{ .object = item });
        }
        if (reexport and reexports.items.len < request.limit) try reexports.append(try publicDeclObjectValue(allocator, decl));
        if (uses == 0 and unused.items.len < request.limit) try unused.append(try publicDeclObjectValue(allocator, decl));
    }

    var consumers = std.json.Array.init(allocator);
    var consumer_count: usize = 0;
    for (snapshot.sources) |source| {
        if (prefix.len > 0 and std.mem.startsWith(u8, source.file, prefix)) continue;
        if (!sourceImportsPrefix(source.bytes, prefix)) continue;
        consumer_count += 1;
        if (consumers.items.len < request.limit) try consumers.append(try ownedString(allocator, source.file));
    }
    const truncated = export_count > exports.items.len or reexport_count > reexports.items.len or
        unused_count > unused.items.len or consumer_count > consumers.items.len;

    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_module_surface" });
    try obj.put(allocator, "path", try ownedString(allocator, if (prefix.len == 0) "." else prefix));
    try obj.put(allocator, "public_exports", .{ .array = exports });
    try obj.put(allocator, "re_exports", .{ .array = reexports });
    try obj.put(allocator, "consumers", .{ .array = consumers });
    try obj.put(allocator, "unused_exports", .{ .array = unused });
    try obj.put(allocator, "public_export_count", .{ .integer = @intCast(export_count) });
    try obj.put(allocator, "re_export_count", .{ .integer = @intCast(reexport_count) });
    try obj.put(allocator, "consumer_count", .{ .integer = @intCast(consumer_count) });
    try obj.put(allocator, "unused_export_count", .{ .integer = @intCast(unused_count) });
    try obj.put(allocator, "truncated", .{ .bool = truncated });
    try obj.put(allocator, "module_role_hints", try moduleRoleHintsValue(allocator, prefix));
    try obj.put(allocator, "confidence", .{ .string = snapshot.confidence("medium") });
    try snapshot.putCoverage(allocator, &obj);
    try obj.put(allocator, "limitations", try stringArrayValue(allocator, &.{
        "Directory surface is parser-backed for declarations but source-scan based for consumers.",
        "Unused export candidates require ZLS/compiler/reference verification before removal.",
    }));
    return .{ .object = obj };
}

/// Returns a symbol-scoped dossier for review and planning.
pub fn symbolDossierValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: SymbolRequest) ports.PortError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var snapshot = try loadWorkspaceSnapshot(allocator, context, request.limit, "static_analysis.symbol_dossier");
    defer snapshot.deinit(allocator);

    // `limit` caps each returned list; the counts cover every match.
    var declarations = std.json.Array.init(allocator);
    var declaration_count: usize = 0;
    for (snapshot.public_decls) |decl| {
        if (!std.mem.eql(u8, decl.name, request.symbol)) continue;
        declaration_count += 1;
        if (declarations.items.len < request.limit) try declarations.append(try publicDeclObjectValue(allocator, decl));
    }

    var callers = std.json.Array.init(allocator);
    try appendSymbolLineMatches(allocator, &callers, snapshot.sources, request.symbol, request.limit);

    var tests = std.json.Array.init(allocator);
    var test_count: usize = 0;
    for (snapshot.tests) |test_record| {
        const score = testSymbolScore(snapshot.sources, test_record, request.symbol);
        if (score == 0) continue;
        test_count += 1;
        if (tests.items.len < request.limit) try tests.append(.{ .object = try testRecordObject(allocator, test_record) });
    }

    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_symbol_dossier" });
    try obj.put(allocator, "symbol", try ownedString(allocator, request.symbol));
    try obj.put(allocator, "declarations", .{ .array = declarations });
    try obj.put(allocator, "declaration_count", .{ .integer = @intCast(declaration_count) });
    try obj.put(allocator, "public_api_member", .{ .bool = declaration_count > 0 });
    try obj.put(allocator, "callers", .{ .array = callers });
    try obj.put(allocator, "tests", .{ .array = tests });
    try obj.put(allocator, "test_count", .{ .integer = @intCast(test_count) });
    try obj.put(allocator, "truncated", .{ .bool = declaration_count > declarations.items.len or test_count > tests.items.len });
    try obj.put(allocator, "module_role_hints", try moduleRoleHintsForSymbolValue(allocator, snapshot.public_decls, request.symbol));
    try obj.put(allocator, "confidence", .{ .string = snapshot.confidence(if (declaration_count > 0) "medium" else "low") });
    try snapshot.putCoverage(allocator, &obj);
    try obj.put(allocator, "omitted_sections", try stringArrayValue(allocator, &.{ "diagnostics", "lint findings", "git history" }));
    try obj.put(allocator, "limitations", try stringArrayValue(allocator, &.{"Symbol dossier is parser/source-scan evidence and does not resolve aliases or comptime-generated declarations."}));
    return .{ .object = obj };
}

/// Risk-ranks a proposed or current change set with architecture-neutral weights.
pub fn changeRiskAuditValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: ChangeRiskRequest) ports.PortError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var snapshot = try loadWorkspaceSnapshot(allocator, context, request.limit, "static_analysis.change_risk_audit");
    defer snapshot.deinit(allocator);

    var files = std.ArrayList([]const u8).empty;
    defer files.deinit(allocator);
    defer freeStringList(allocator, files.items);
    try appendTokens(allocator, &files, request.files);
    try appendFilesFromDiff(allocator, &files, request.diff);

    var symbols = std.ArrayList([]const u8).empty;
    defer symbols.deinit(allocator);
    defer freeStringList(allocator, symbols.items);
    try appendTokens(allocator, &symbols, request.symbols);

    var findings = std.json.Array.init(allocator);
    var total_score: usize = 0;
    for (files.items) |file| {
        const score = fileRiskScore(snapshot, file);
        total_score += score;
        var item = std.json.ObjectMap.empty;
        try item.put(allocator, "kind", .{ .string = "file" });
        try item.put(allocator, "file", try ownedString(allocator, file));
        try item.put(allocator, "score", .{ .integer = @intCast(score) });
        try item.put(allocator, "risk", .{ .string = riskLabel(score) });
        try item.put(allocator, "reasons", try fileRiskReasonsValue(allocator, snapshot, file));
        try findings.append(.{ .object = item });
    }
    for (symbols.items) |symbol| {
        const score = symbolRiskScore(snapshot, symbol);
        total_score += score;
        var item = std.json.ObjectMap.empty;
        try item.put(allocator, "kind", .{ .string = "symbol" });
        try item.put(allocator, "symbol", try ownedString(allocator, symbol));
        try item.put(allocator, "score", .{ .integer = @intCast(score) });
        try item.put(allocator, "risk", .{ .string = riskLabel(score) });
        try findings.append(.{ .object = item });
    }
    if (request.diff) |diff| if (std.mem.indexOf(u8, diff, "pub ") != null) {
        total_score += 3;
        var item = std.json.ObjectMap.empty;
        try item.put(allocator, "kind", .{ .string = "diff_signal" });
        try item.put(allocator, "signal", .{ .string = "public_api_delta" });
        try item.put(allocator, "score", .{ .integer = 3 });
        try item.put(allocator, "risk", .{ .string = "medium" });
        try findings.append(.{ .object = item });
    };

    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zigars_impact" });
    try obj.put(allocator, "mode", .{ .string = "risk" });
    try obj.put(allocator, "overall_risk", .{ .string = riskLabel(total_score) });
    try obj.put(allocator, "score", .{ .integer = @intCast(total_score) });
    try obj.put(allocator, "weights", try riskWeightsValue(allocator));
    try obj.put(allocator, "findings", .{ .array = findings });
    try obj.put(allocator, "confidence", .{ .string = snapshot.confidence("medium") });
    try snapshot.putCoverage(allocator, &obj);
    try obj.put(allocator, "omitted_sections", try stringArrayValue(allocator, &.{"runtime coverage delta"}));
    return .{ .object = obj };
}

/// Ranks insertion sites for a topic using local names, declarations, imports,
/// and sibling path evidence.
pub fn insertionSitesValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: InsertionSitesRequest) ports.PortError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var snapshot = try loadWorkspaceSnapshot(allocator, context, request.limit *| 10, "static_analysis.insertion_sites");
    defer snapshot.deinit(allocator);

    var recommendations = std.json.Array.init(allocator);
    for (snapshot.sources) |source| {
        if (recommendations.items.len >= request.limit) break;
        if (request.path) |prefix| if (!std.mem.startsWith(u8, source.file, prefix)) continue;
        const score = topicScore(allocator, request.topic, source.file, source.bytes) catch 0;
        if (score == 0) continue;
        var item = std.json.ObjectMap.empty;
        try item.put(allocator, "file", try ownedString(allocator, source.file));
        try item.put(allocator, "score", .{ .integer = @intCast(score) });
        try item.put(allocator, "reason", try insertionReasonValue(allocator, request.topic, source.file, source.bytes));
        try item.put(allocator, "recommendation", .{ .string = "inspect this existing module before adding a new file" });
        try recommendations.append(.{ .object = item });
    }

    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_insertion_sites" });
    try obj.put(allocator, "topic", try ownedString(allocator, request.topic));
    try obj.put(allocator, "recommendations", .{ .array = recommendations });
    try obj.put(allocator, "recommendation_count", .{ .integer = @intCast(recommendations.items.len) });
    try obj.put(allocator, "confidence", .{ .string = snapshot.confidence(if (recommendations.items.len == 0) "low" else "medium") });
    try snapshot.putCoverage(allocator, &obj);
    try obj.put(allocator, "limitations", try stringArrayValue(allocator, &.{
        "Recommendation-oriented ranking only; it does not prove ownership or design intent.",
        "Scores are based on project-local text and path evidence, not architecture policy.",
    }));
    return .{ .object = obj };
}

/// Reads and parses the workspace's Zig files into one snapshot. `limit` is
/// the caller's result limit: it caps returned records, not files, so the
/// scan covers at least `workspace_scans.record_scan_floor` files and the
/// snapshot's `coverage` says whether the cap or an unreadable directory
/// still left files out. Unreadable files are counted in `skipped_files`.
fn loadWorkspaceSnapshot(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, limit: usize, provenance: []const u8) ports.PortError!WorkspaceSnapshot {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const scan_limit = workspace_scans.recordScanLimit(limit);
    var scan = try context.workspace_scanner.scanZigFiles(allocator, .{
        .max_files = scan_limit,
        .provenance = provenance,
    });
    defer scan.deinit(allocator);

    var sources: std.ArrayList(SourceRecord) = .empty;
    var tests: std.ArrayList(TestRecord) = .empty;
    var public_decls: std.ArrayList(PublicDeclRecord) = .empty;
    var helpers: std.ArrayList(HelperRecord) = .empty;
    var skipped: usize = 0;
    var partial: usize = 0;
    defer {
        for (sources.items) |item| item.deinit(allocator);
        sources.deinit(allocator);
        for (tests.items) |item| item.deinit(allocator);
        tests.deinit(allocator);
        for (public_decls.items) |item| item.deinit(allocator);
        public_decls.deinit(allocator);
        for (helpers.items) |item| item.deinit(allocator);
        helpers.deinit(allocator);
    }

    for (scan.files) |file| {
        const read = context.workspace_store.read(allocator, .{
            .path = file.path,
            .max_bytes = max_source_read,
            .provenance = provenance,
        }) catch {
            skipped += 1;
            continue;
        };
        defer read.deinit(allocator);
        {
            // Scoped so these errdefers end once `sources` owns the copies.
            const owned_file = try allocator.dupe(u8, file.path);
            errdefer allocator.free(owned_file);
            const owned_bytes = try allocator.dupe(u8, read.bytes);
            errdefer allocator.free(owned_bytes);
            try sources.append(allocator, .{ .file = owned_file, .bytes = owned_bytes });
        }

        const summary = zig_analysis.parseSourceSummary(allocator, file.path, read.bytes) catch null;
        if (summary) |parsed| {
            defer parsed.deinit(allocator);
            if (parsed.parse.partial_result) partial += 1;
            for (parsed.tests) |test_item| try appendOwned(TestRecord, allocator, &tests, try copyTestRecord(allocator, test_item.file, test_item.line, test_item.name, test_item.declaration, test_item.command));
            for (parsed.declarations) |decl| {
                if (decl.public and decl.name != null) try appendOwned(PublicDeclRecord, allocator, &public_decls, try copyPublicDecl(allocator, file.path, decl));
                if (isHelperDecl(file.path, decl.name, decl.signature)) try appendOwned(HelperRecord, allocator, &helpers, try copyHelper(allocator, file.path, decl));
            }
        } else {
            partial += 1;
            try appendHeuristicTests(allocator, &tests, file.path, read.bytes);
            try appendHeuristicDecls(allocator, &public_decls, &helpers, file.path, read.bytes);
        }
    }

    // A list moved out is empty, so the deferred cleanup above skips it and
    // the errdefers below free what has been moved.
    const coverage = try workspace_scans.ScanCoverage.fromScan(scan_limit, scan).clone(allocator, "");
    errdefer coverage.deinit(allocator);
    const owned_sources = try sources.toOwnedSlice(allocator);
    errdefer freeRecords(SourceRecord, allocator, owned_sources);
    const owned_tests = try tests.toOwnedSlice(allocator);
    errdefer freeRecords(TestRecord, allocator, owned_tests);
    const owned_public_decls = try public_decls.toOwnedSlice(allocator);
    errdefer freeRecords(PublicDeclRecord, allocator, owned_public_decls);
    return .{
        .sources = owned_sources,
        .tests = owned_tests,
        .public_decls = owned_public_decls,
        .helpers = try helpers.toOwnedSlice(allocator),
        .skipped_files = skipped,
        .partial_files = partial,
        .coverage = coverage,
    };
}

/// Frees each record of `records` and then the slice.
fn freeRecords(comptime Record: type, allocator: std.mem.Allocator, records: []Record) void {
    for (records) |item| item.deinit(allocator);
    allocator.free(records);
}

fn copyTestRecord(allocator: std.mem.Allocator, file: []const u8, line: usize, name: ?[]const u8, declaration: []const u8, command: []const u8) !TestRecord {
    // Each copy is freed again if a later one fails.
    const owned_file = try allocator.dupe(u8, file);
    errdefer allocator.free(owned_file);
    const owned_name = if (name) |value| try allocator.dupe(u8, value) else null;
    errdefer if (owned_name) |value| allocator.free(value);
    const owned_declaration = try allocator.dupe(u8, declaration);
    errdefer allocator.free(owned_declaration);
    return .{
        .file = owned_file,
        .line = line,
        .name = owned_name,
        .declaration = owned_declaration,
        .command = try allocator.dupe(u8, command),
    };
}

fn copyPublicDecl(allocator: std.mem.Allocator, file: []const u8, decl: zig_analysis.Declaration) !PublicDeclRecord {
    return copyPublicDeclFields(allocator, file, decl.line, decl.kind, decl.name orelse "", decl.signature);
}

fn copyPublicDeclFields(allocator: std.mem.Allocator, file: []const u8, line: usize, kind: []const u8, name: []const u8, signature: []const u8) !PublicDeclRecord {
    // Each copy is freed again if a later one fails.
    const owned_file = try allocator.dupe(u8, file);
    errdefer allocator.free(owned_file);
    const owned_kind = try allocator.dupe(u8, kind);
    errdefer allocator.free(owned_kind);
    const owned_name = try allocator.dupe(u8, name);
    errdefer allocator.free(owned_name);
    return .{
        .file = owned_file,
        .line = line,
        .kind = owned_kind,
        .name = owned_name,
        .signature = try allocator.dupe(u8, signature),
    };
}

fn copyHelper(allocator: std.mem.Allocator, file: []const u8, decl: zig_analysis.Declaration) !HelperRecord {
    return copyHelperFields(allocator, file, decl.line, decl.name orelse "", decl.kind, decl.signature);
}

fn copyHelperFields(allocator: std.mem.Allocator, file: []const u8, line: usize, name: []const u8, kind: []const u8, signature: []const u8) !HelperRecord {
    // Each copy is freed again if a later one fails.
    const owned_file = try allocator.dupe(u8, file);
    errdefer allocator.free(owned_file);
    const owned_name = try allocator.dupe(u8, name);
    errdefer allocator.free(owned_name);
    const owned_kind = try allocator.dupe(u8, kind);
    errdefer allocator.free(owned_kind);
    return .{
        .file = owned_file,
        .line = line,
        .name = owned_name,
        .kind = owned_kind,
        .signature = try allocator.dupe(u8, signature),
    };
}

/// Appends `record` to `list`, freeing it when the append fails.
fn appendOwned(comptime Record: type, allocator: std.mem.Allocator, list: *std.ArrayList(Record), record: Record) !void {
    errdefer record.deinit(allocator);
    try list.append(allocator, record);
}

fn appendHeuristicTests(allocator: std.mem.Allocator, tests: *std.ArrayList(TestRecord), file: []const u8, bytes: []const u8) !void {
    // Append in deterministic order so completion and snapshot output remain stable.
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var line_no: usize = 1;
    while (lines.next()) |line| : (line_no += 1) {
        const trimmed = std.mem.trim(u8, line, " \t");
        if (!std.mem.startsWith(u8, trimmed, "test ")) continue;
        const command = try shell_words.pathCommand(allocator, "zig test", file);
        defer allocator.free(command);
        try appendOwned(TestRecord, allocator, tests, try copyTestRecord(allocator, file, line_no, project_values.testNameFromLine(trimmed), trimmed, command));
    }
}

fn appendHeuristicDecls(allocator: std.mem.Allocator, public_decls: *std.ArrayList(PublicDeclRecord), helpers: *std.ArrayList(HelperRecord), file: []const u8, bytes: []const u8) !void {
    // Append in deterministic order so completion and snapshot output remain stable.
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var line_no: usize = 1;
    while (lines.next()) |line| : (line_no += 1) {
        const trimmed = std.mem.trim(u8, line, " \t");
        const kind = zig_analysis.declKind(trimmed) orelse continue;
        const name = project_values.declName(trimmed, kind) orelse continue;
        if (std.mem.startsWith(u8, trimmed, "pub ")) try appendOwned(PublicDeclRecord, allocator, public_decls, try copyPublicDeclFields(allocator, file, line_no, kind, name, trimmed));
        if (isHelperName(file, name)) try appendOwned(HelperRecord, allocator, helpers, try copyHelperFields(allocator, file, line_no, name, kind, trimmed));
    }
}

fn workspaceImportIndex(allocator: std.mem.Allocator, files: []const workspace_scans.ImportFile, from_file: []const u8, import_name: []const u8) !?usize {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (!std.mem.endsWith(u8, import_name, ".zig")) return null;
    const dir = std.fs.path.dirname(from_file) orelse "";
    // Workspace-relative logical paths stay `/`-separated on every platform;
    // std.fs.path.join would insert `\` on Windows and never match scan paths.
    const candidate = if (dir.len == 0)
        try allocator.dupe(u8, import_name)
    else
        try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, import_name });
    defer allocator.free(candidate);
    for (files, 0..) |file, index| {
        if (std.mem.eql(u8, file.file, candidate)) return index;
    }
    return null;
}

fn reachable(allocator: std.mem.Allocator, count: usize, edges: []const GraphEdge, start: usize, target: usize) !bool {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (start == target) return true;
    var seen = try allocator.alloc(bool, count);
    defer allocator.free(seen);
    @memset(seen, false);
    var stack: std.ArrayList(usize) = .empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, start);
    while (stack.pop()) |node| {
        if (node == target) return true;
        if (seen[node]) continue;
        seen[node] = true;
        for (edges) |edge| if (edge.from == node and !seen[edge.to]) try stack.append(allocator, edge.to);
    }
    return false;
}

fn mutuallyReachable(allocator: std.mem.Allocator, count: usize, edges: []const GraphEdge, a: usize, b: usize) !bool {
    return (try reachable(allocator, count, edges, a, b)) and (try reachable(allocator, count, edges, b, a));
}

fn isCycleComponent(members: []const usize, edges: []const GraphEdge) bool {
    if (members.len > 1) return true;
    if (members.len == 0) return false;
    for (edges) |edge| if (edge.from == members[0] and edge.to == members[0]) return true;
    return false;
}

fn cycleComponentValue(allocator: std.mem.Allocator, files: []const workspace_scans.ImportFile, edges: []const GraphEdge, importer_counts: []const usize, members: []const usize) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var file_values = std.json.Array.init(allocator);
    var edge_values = std.json.Array.init(allocator);
    var importer_total: usize = 0;
    for (members) |member| {
        importer_total += importer_counts[member];
        try file_values.append(try ownedString(allocator, files[member].file));
    }
    for (edges) |edge| {
        if (!containsIndex(members, edge.from) or !containsIndex(members, edge.to)) continue;
        var item = std.json.ObjectMap.empty;
        try item.put(allocator, "from", try ownedString(allocator, files[edge.from].file));
        try item.put(allocator, "to", try ownedString(allocator, files[edge.to].file));
        try item.put(allocator, "import", try ownedString(allocator, edge.import_name));
        try edge_values.append(.{ .object = item });
    }
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "files", .{ .array = file_values });
    try obj.put(allocator, "size", .{ .integer = @intCast(members.len) });
    try obj.put(allocator, "edges", .{ .array = edge_values });
    try obj.put(allocator, "severity", .{ .string = cycleSeverity(members.len, importer_total) });
    try obj.put(allocator, "confidence", .{ .string = "medium" });
    return .{ .object = obj };
}

fn cyclePathValue(allocator: std.mem.Allocator, files: []const workspace_scans.ImportFile, members: []const usize) !std.json.Value {
    var array = std.json.Array.init(allocator);
    for (members) |member| try array.append(try ownedString(allocator, files[member].file));
    if (members.len > 0) try array.append(try ownedString(allocator, files[members[0]].file));
    return .{ .array = array };
}

fn importDepth(allocator: std.mem.Allocator, count: usize, edges: []const GraphEdge, target: usize) !usize {
    var max_depth: usize = 0;
    for (0..count) |start| {
        if (start == target) continue;
        if (try reachable(allocator, count, edges, start, target)) max_depth += 1;
    }
    return max_depth;
}

fn containsIndex(values: []const usize, needle: usize) bool {
    for (values) |value| if (value == needle) return true;
    return false;
}

fn cycleSeverity(largest_scc: usize, affected: usize) []const u8 {
    if (largest_scc >= 5 or affected >= 10) return "high";
    if (largest_scc >= 2 or affected > 0) return "medium";
    return "none";
}

fn testFilterMatch(filters: []const []const u8, name: []const u8) ?[]const u8 {
    for (filters) |filter| {
        if (std.mem.eql(u8, name, filter)) return "exact";
        if (std.mem.indexOf(u8, name, filter) != null) return "substring";
        if (asciiContainsIgnoreCase(name, filter)) return "case_insensitive";
    }
    return null;
}

fn testNameCount(tests: []const TestRecord, name: []const u8) usize {
    var count: usize = 0;
    for (tests) |test_record| {
        const candidate = test_record.name orelse test_record.declaration;
        if (std.mem.eql(u8, candidate, name)) count += 1;
    }
    return count;
}

fn testRecordObject(allocator: std.mem.Allocator, test_record: TestRecord) !std.json.ObjectMap {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var item = std.json.ObjectMap.empty;
    try item.put(allocator, "file", try ownedString(allocator, test_record.file));
    try item.put(allocator, "line", .{ .integer = @intCast(test_record.line) });
    if (test_record.name) |name| try item.put(allocator, "name", try ownedString(allocator, name)) else try item.put(allocator, "name", .null);
    try item.put(allocator, "declaration", try ownedString(allocator, test_record.declaration));
    try item.put(allocator, "command", try ownedString(allocator, test_record.command));
    return item;
}

fn isHelperDecl(file: []const u8, name: ?[]const u8, signature: []const u8) bool {
    if (name) |value| if (isHelperName(file, value)) return true;
    return std.mem.indexOf(u8, signature, "std.testing") != null and std.mem.indexOf(u8, file, "test") != null;
}

fn isHelperName(file: []const u8, name: []const u8) bool {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return containsWordIgnoreCase(file, "test") or
        containsWordIgnoreCase(file, "fixture") or
        containsWordIgnoreCase(file, "fake") or
        containsWordIgnoreCase(file, "harness") or
        containsWordIgnoreCase(name, "fixture") or
        containsWordIgnoreCase(name, "fake") or
        containsWordIgnoreCase(name, "helper") or
        containsWordIgnoreCase(name, "harness") or
        containsWordIgnoreCase(name, "expect");
}

/// Counts the source lines, other than line `decl_line` of `decl_file`, that
/// contain `symbol`, stopping once `limit` lines are found. This is one pass
/// over every source per call: count many names with `LineUseCounter`.
fn symbolUseCount(sources: []const SourceRecord, symbol: []const u8, decl_file: []const u8, decl_line: usize, limit: usize) usize {
    var count: usize = 0;
    for (sources) |source| {
        var lines = std.mem.splitScalar(u8, source.bytes, '\n');
        var line_no: usize = 1;
        while (lines.next()) |line| : (line_no += 1) {
            if (count >= limit) return count;
            if (std.mem.eql(u8, source.file, decl_file) and line_no == decl_line) continue;
            if (std.mem.indexOf(u8, line, symbol) != null) count += 1;
        }
    }
    return count;
}

/// Source-line use counts for many names in one pass over the sources:
/// `usesOutside` returns exactly what `symbolUseCount` returns for one name
/// (lines that contain the name as a substring, a line counted once, minus
/// the declaration's own line), without a pass over every source per name.
/// A name made of identifier characters can only occur inside one
/// identifier run of a line, so each distinct run is matched against the
/// names once and its other occurrences reuse the result. A name with other
/// characters, such as a test name, is anchored on its longest identifier
/// run: a line can only contain the name if it contains that run, so the
/// name is searched for only on those lines. A name with no identifier run
/// is searched for on every line. With `site_limit` set it also keeps, per
/// name, the first `site_limit` matching lines of each source, which is all
/// `usageSitesValue` can return, so `usageSites` needs no second pass.
const LineUseCounter = struct {
    names: std.StringArrayHashMapUnmanaged(NameState) = .empty,
    /// Lengths of the names matched through identifier runs.
    lengths: std.StaticBitSet(max_run_name_len + 1) = .empty,
    /// Matching lines kept per name and source; 0 keeps none.
    site_limit: usize = 0,
    counted: bool = false,

    const max_run_name_len = 255;

    const NameState = struct {
        /// Lines that contain the name.
        lines: usize = 0,
        last_line: usize = 0,
        last_run: usize = 0,
        /// Matched through identifier runs rather than searched for.
        in_runs: bool,
        /// Searched for only on lines its anchor entry is found on.
        anchored: bool = false,
        /// Indexes of the anchored names that use this entry as anchor.
        dependents: std.ArrayList(u32) = .empty,
        /// The first matching lines of each source, in source order.
        sites: std.ArrayList(Site) = .empty,
        /// 1 + the index of the source the last site came from.
        site_source: usize = 0,
        site_source_count: usize = 0,
    };

    const Site = struct {
        source: usize,
        line_no: usize,
        line: []const u8,
    };

    const LineRef = struct {
        id: usize,
        source: usize,
        line_no: usize,
        text: []const u8,
    };

    /// Adds `name`, borrowed until `deinit`, to the names to count.
    fn addName(self: *LineUseCounter, allocator: std.mem.Allocator, name: []const u8) !void {
        const entry = try self.names.getOrPut(allocator, name);
        if (entry.found_existing) return;
        const index: u32 = @intCast(entry.index);
        const in_runs = name.len > 0 and name.len <= max_run_name_len and isIdentifierText(name);
        entry.value_ptr.* = .{ .in_runs = in_runs };
        if (in_runs) {
            self.lengths.set(name.len);
            return;
        }
        const anchor_text = longestIdentifierRun(name, max_run_name_len) orelse return;
        const anchor = try self.names.getOrPut(allocator, anchor_text);
        if (!anchor.found_existing) {
            anchor.value_ptr.* = .{ .in_runs = true };
            self.lengths.set(anchor_text.len);
        }
        try anchor.value_ptr.dependents.append(allocator, index);
        self.names.values()[index].anchored = true;
    }

    /// Counts, for every added name, the lines of `sources` that contain it.
    fn countLines(self: *LineUseCounter, allocator: std.mem.Allocator, sources: []const SourceRecord) !void {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        // Names found in each distinct identifier run, keyed by the run text.
        var runs: std.StringHashMapUnmanaged([]const u32) = .empty;
        var searched: std.ArrayList(u32) = .empty;
        for (self.names.values(), 0..) |state, index| {
            if (!state.in_runs and !state.anchored) try searched.append(arena, @intCast(index));
        }
        var found: std.ArrayList(u32) = .empty;
        var run_id: usize = 0;
        var line_id: usize = 0;
        for (sources, 0..) |source, source_index| {
            var lines = std.mem.splitScalar(u8, source.bytes, '\n');
            var line_no: usize = 0;
            while (lines.next()) |line| {
                line_id += 1;
                line_no += 1;
                const ref: LineRef = .{ .id = line_id, .source = source_index, .line_no = line_no, .text = line };
                var pos: usize = 0;
                while (pos < line.len) {
                    if (!isIdentifierByte(line[pos])) {
                        pos += 1;
                        continue;
                    }
                    const start = pos;
                    while (pos < line.len and isIdentifierByte(line[pos])) pos += 1;
                    const run = try runs.getOrPut(arena, line[start..pos]);
                    if (!run.found_existing) {
                        run_id += 1;
                        found.clearRetainingCapacity();
                        try self.namesInRun(arena, &found, line[start..pos], run_id);
                        run.value_ptr.* = try arena.dupe(u32, found.items);
                    }
                    for (run.value_ptr.*) |index| try self.markLine(allocator, index, ref);
                }
                for (searched.items) |index| {
                    if (std.mem.indexOf(u8, line, self.names.keys()[index]) != null) try self.markLine(allocator, index, ref);
                }
            }
        }
        self.counted = true;
    }

    /// Appends to `found`, once each, the run-matched names inside `run`.
    fn namesInRun(self: *LineUseCounter, arena: std.mem.Allocator, found: *std.ArrayList(u32), run: []const u8, run_id: usize) !void {
        const states = self.names.values();
        for (0..run.len) |start| {
            var lengths = self.lengths.iterator(.{});
            while (lengths.next()) |len| {
                if (start + len > run.len) break;
                const index = self.names.getIndex(run[start..][0..len]) orelse continue;
                if (!states[index].in_runs or states[index].last_run == run_id) continue;
                states[index].last_run = run_id;
                try found.append(arena, @intCast(index));
            }
        }
    }

    /// Records that line `ref` contains entry `index`, then searches the line
    /// for the names anchored on that entry.
    fn markLine(self: *LineUseCounter, allocator: std.mem.Allocator, index: u32, ref: LineRef) !void {
        if (!try self.countLine(allocator, index, ref)) return;
        for (self.names.values()[index].dependents.items) |dependent| {
            if (std.mem.indexOf(u8, ref.text, self.names.keys()[dependent]) != null) _ = try self.countLine(allocator, dependent, ref);
        }
    }

    /// Counts line `ref` for entry `index` once; false if it already was.
    fn countLine(self: *LineUseCounter, allocator: std.mem.Allocator, index: u32, ref: LineRef) !bool {
        const state = &self.names.values()[index];
        if (state.last_line == ref.id) return false;
        state.last_line = ref.id;
        state.lines += 1;
        if (self.site_limit == 0) return true;
        if (state.site_source != ref.source + 1) {
            state.site_source = ref.source + 1;
            state.site_source_count = 0;
        }
        if (state.site_source_count >= self.site_limit) return true;
        state.site_source_count += 1;
        try state.sites.append(allocator, .{ .source = ref.source, .line_no = ref.line_no, .line = ref.text });
        return true;
    }

    /// The unbounded `symbolUseCount(sources, name, decl_file, decl_line)`.
    /// `name` must have been added before `countLines` ran: there is no
    /// per-name fallback scan, which is what made many names slow.
    fn usesOutside(self: *const LineUseCounter, sources: []const SourceRecord, name: []const u8, decl_file: []const u8, decl_line: usize) usize {
        std.debug.assert(self.counted);
        const state = self.names.get(name).?;
        return state.lines - declLineMatches(sources, decl_file, decl_line, name);
    }

    /// `usageSitesValue(allocator, sources, name, decl_file, limit)` for an
    /// added name, built from the lines kept while counting; `limit` must not
    /// exceed `site_limit`.
    fn usageSites(self: *const LineUseCounter, allocator: std.mem.Allocator, sources: []const SourceRecord, name: []const u8, decl_file: []const u8, limit: usize) !std.json.Value {
        std.debug.assert(self.counted and limit <= self.site_limit);
        const state = self.names.get(name).?;
        var array = std.json.Array.init(allocator);
        for (state.sites.items) |site| {
            if (array.items.len >= limit) break;
            const source = sources[site.source];
            if (std.mem.eql(u8, source.file, decl_file)) continue;
            var item = std.json.ObjectMap.empty;
            try item.put(allocator, "file", try ownedString(allocator, source.file));
            try item.put(allocator, "line", .{ .integer = @intCast(site.line_no) });
            try item.put(allocator, "text", try ownedString(allocator, std.mem.trim(u8, site.line, " \t")));
            try array.append(.{ .object = item });
        }
        return .{ .array = array };
    }

    fn deinit(self: *LineUseCounter, allocator: std.mem.Allocator) void {
        for (self.names.values()) |*state| {
            state.sites.deinit(allocator);
            state.dependents.deinit(allocator);
        }
        self.names.deinit(allocator);
    }
};

fn isIdentifierByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

fn isIdentifierText(text: []const u8) bool {
    for (text) |byte| if (!isIdentifierByte(byte)) return false;
    return true;
}

/// The first longest run of identifier bytes in `text` that is at most
/// `max_len` bytes long, if any.
fn longestIdentifierRun(text: []const u8, max_len: usize) ?[]const u8 {
    var best: ?[]const u8 = null;
    var pos: usize = 0;
    while (pos < text.len) {
        if (!isIdentifierByte(text[pos])) {
            pos += 1;
            continue;
        }
        const start = pos;
        while (pos < text.len and isIdentifierByte(text[pos])) pos += 1;
        const run = text[start..pos];
        if (run.len <= max_len and (best == null or run.len > best.?.len)) best = run;
    }
    return best;
}

/// How many sources named `file` have a line `line_no` (1-based) that
/// contains `needle`: the lines `symbolUseCount` leaves out.
fn declLineMatches(sources: []const SourceRecord, file: []const u8, line_no: usize, needle: []const u8) usize {
    var count: usize = 0;
    for (sources) |source| {
        if (!std.mem.eql(u8, source.file, file)) continue;
        var lines = std.mem.splitScalar(u8, source.bytes, '\n');
        var current: usize = 1;
        while (lines.next()) |line| : (current += 1) {
            if (current != line_no) continue;
            if (std.mem.indexOf(u8, line, needle) != null) count += 1;
            break;
        }
    }
    return count;
}

/// Usage sites listed per test fixture helper.
const fixture_usage_site_limit = 5;

/// The first `limit` source lines outside `decl_file` that contain `symbol`.
/// One pass over every source per call: for many names, keep sites in a
/// `LineUseCounter` instead.
fn usageSitesValue(allocator: std.mem.Allocator, sources: []const SourceRecord, symbol: []const u8, decl_file: []const u8, limit: usize) !std.json.Value {
    var array = std.json.Array.init(allocator);
    for (sources) |source| {
        var lines = std.mem.splitScalar(u8, source.bytes, '\n');
        var line_no: usize = 1;
        while (lines.next()) |line| : (line_no += 1) {
            if (array.items.len >= limit) return .{ .array = array };
            if (std.mem.eql(u8, source.file, decl_file) and std.mem.indexOf(u8, line, symbol) != null) continue;
            if (std.mem.indexOf(u8, line, symbol) == null) continue;
            var item = std.json.ObjectMap.empty;
            try item.put(allocator, "file", try ownedString(allocator, source.file));
            try item.put(allocator, "line", .{ .integer = @intCast(line_no) });
            try item.put(allocator, "text", try ownedString(allocator, std.mem.trim(u8, line, " \t")));
            try array.append(.{ .object = item });
        }
    }
    return .{ .array = array };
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

fn safetyKind(line: []const u8) ?[]const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (std.mem.indexOf(u8, line, "catch unreachable") != null) return "catch_unreachable";
    if (std.mem.indexOf(u8, line, "@panic(") != null) return "panic";
    if (std.mem.indexOf(u8, line, "unreachable") != null) return "unreachable";
    if (std.mem.indexOf(u8, line, "@ptrCast(") != null) return "unchecked_cast_ptr";
    if (std.mem.indexOf(u8, line, "@alignCast(") != null) return "unchecked_cast_align";
    if (std.mem.indexOf(u8, line, "@bitCast(") != null) return "unchecked_cast_bit";
    if (std.mem.indexOf(u8, line, "@intFromPtr(") != null or std.mem.indexOf(u8, line, "@ptrFromInt(") != null) return "pointer_integer_cast";
    if (std.mem.indexOf(u8, line, "@enumFromInt(") != null or std.mem.indexOf(u8, line, "@truncate(") != null) return "unchecked_integer_cast";
    return null;
}

fn testSymbolScore(sources: []const SourceRecord, test_record: TestRecord, symbol: []const u8) usize {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var score: usize = 0;
    if (test_record.name) |name| {
        if (std.mem.indexOf(u8, name, symbol) != null) score += 5;
    }
    if (std.mem.indexOf(u8, test_record.declaration, symbol) != null) score += 3;
    for (sources) |source| {
        if (!std.mem.eql(u8, source.file, test_record.file)) continue;
        if (std.mem.indexOf(u8, source.bytes, symbol) != null) score += 2;
    }
    return score;
}

fn testSymbolReason(score: usize) []const u8 {
    if (score >= 5) return "test name/declaration mentions the symbol";
    if (score >= 2) return "test file source mentions the symbol";
    return "weak source proximity";
}

fn publicDeclObject(allocator: std.mem.Allocator, decl: PublicDeclRecord) !std.json.ObjectMap {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var item = std.json.ObjectMap.empty;
    try item.put(allocator, "file", try ownedString(allocator, decl.file));
    try item.put(allocator, "line", .{ .integer = @intCast(decl.line) });
    try item.put(allocator, "kind", try ownedString(allocator, decl.kind));
    try item.put(allocator, "name", try ownedString(allocator, decl.name));
    try item.put(allocator, "signature", try ownedString(allocator, decl.signature));
    return item;
}

fn publicDeclObjectValue(allocator: std.mem.Allocator, decl: PublicDeclRecord) !std.json.Value {
    return .{ .object = try publicDeclObject(allocator, decl) };
}

fn sourceImportsPrefix(bytes: []const u8, prefix: []const u8) bool {
    if (prefix.len == 0) return false;
    return std.mem.indexOf(u8, bytes, prefix) != null;
}

fn moduleRoleHintsValue(allocator: std.mem.Allocator, path: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var array = std.json.Array.init(allocator);
    if (containsWordIgnoreCase(path, "test")) try array.append(.{ .string = "test_support" });
    if (containsWordIgnoreCase(path, "domain")) try array.append(.{ .string = "domain_logic" });
    if (containsWordIgnoreCase(path, "adapter")) try array.append(.{ .string = "adapter_boundary" });
    if (containsWordIgnoreCase(path, "tool")) try array.append(.{ .string = "tool_projection" });
    if (array.items.len == 0) try array.append(.{ .string = "project_local_module" });
    return .{ .array = array };
}

fn moduleRoleHintsForSymbolValue(allocator: std.mem.Allocator, decls: []const PublicDeclRecord, symbol: []const u8) !std.json.Value {
    for (decls) |decl| if (std.mem.eql(u8, decl.name, symbol)) return moduleRoleHintsValue(allocator, decl.file);
    return moduleRoleHintsValue(allocator, "");
}

fn appendSymbolLineMatches(allocator: std.mem.Allocator, out: *std.json.Array, sources: []const SourceRecord, symbol: []const u8, limit: usize) !void {
    // Append in deterministic order so completion and snapshot output remain stable.
    for (sources) |source| {
        var lines = std.mem.splitScalar(u8, source.bytes, '\n');
        var line_no: usize = 1;
        while (lines.next()) |line| : (line_no += 1) {
            if (out.items.len >= limit) return;
            if (std.mem.indexOf(u8, line, symbol) == null) continue;
            var item = std.json.ObjectMap.empty;
            try item.put(allocator, "file", try ownedString(allocator, source.file));
            try item.put(allocator, "line", .{ .integer = @intCast(line_no) });
            try item.put(allocator, "text", try ownedString(allocator, std.mem.trim(u8, line, " \t")));
            try out.append(.{ .object = item });
        }
    }
}

fn appendFilesFromDiff(allocator: std.mem.Allocator, files: *std.ArrayList([]const u8), diff: ?[]const u8) !void {
    // Append in deterministic order so completion and snapshot output remain stable.
    const text = diff orelse return;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const prefix = "+++ b/";
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        const path = line[prefix.len..];
        if (path.len == 0 or std.mem.eql(u8, path, "/dev/null")) continue;
        try appendUniqueToken(allocator, files, path);
    }
}

fn fileRiskScore(snapshot: WorkspaceSnapshot, file: []const u8) usize {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var score: usize = 0;
    if (std.mem.eql(u8, file, "build.zig") or std.mem.eql(u8, file, "build.zig.zon")) score += 3;
    for (snapshot.public_decls) |decl| {
        if (std.mem.eql(u8, decl.file, file)) score += 2;
    }
    for (snapshot.sources) |source| {
        if (!std.mem.eql(u8, source.file, file) and std.mem.indexOf(u8, source.bytes, file) != null) score += 1;
    }
    for (snapshot.tests) |test_record| {
        if (std.mem.eql(u8, test_record.file, file)) score = if (score > 0) score - 1 else 0;
    }
    return score;
}

fn symbolRiskScore(snapshot: WorkspaceSnapshot, symbol: []const u8) usize {
    var score: usize = 0;
    for (snapshot.public_decls) |decl| {
        if (std.mem.eql(u8, decl.name, symbol)) score += 3;
    }
    // Only the first five uses change the score, so stop counting there.
    score += symbolUseCount(snapshot.sources, symbol, "", 0, 5);
    return score;
}

fn fileRiskReasonsValue(allocator: std.mem.Allocator, snapshot: WorkspaceSnapshot, file: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var array = std.json.Array.init(allocator);
    if (std.mem.eql(u8, file, "build.zig") or std.mem.eql(u8, file, "build.zig.zon")) try array.append(.{ .string = "build or dependency metadata" });
    for (snapshot.public_decls) |decl| if (std.mem.eql(u8, decl.file, file)) {
        try array.append(.{ .string = "public API declaration in file" });
        break;
    };
    if (array.items.len == 0) try array.append(.{ .string = "localized source change" });
    return .{ .array = array };
}

fn riskWeightsValue(allocator: std.mem.Allocator) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "public_api_delta", .{ .integer = 3 });
    try obj.put(allocator, "build_metadata", .{ .integer = 3 });
    try obj.put(allocator, "importer_reference", .{ .integer = 1 });
    try obj.put(allocator, "test_coverage_presence", .{ .integer = -1 });
    return .{ .object = obj };
}

fn riskLabel(score: usize) []const u8 {
    if (score >= 8) return "high";
    if (score >= 3) return "medium";
    return "low";
}

fn topicScore(allocator: std.mem.Allocator, topic: []const u8, file: []const u8, bytes: []const u8) !usize {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var score: usize = 0;
    var tokens = std.mem.tokenizeAny(u8, topic, " .,_-/\t\r\n");
    while (tokens.next()) |token| {
        if (token.len < 3) continue;
        if (containsWordIgnoreCase(file, token)) score += 3;
        if (try containsTextIgnoreCase(allocator, bytes, token)) score += 1;
    }
    return score;
}

fn insertionReasonValue(allocator: std.mem.Allocator, topic: []const u8, file: []const u8, bytes: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var array = std.json.Array.init(allocator);
    var tokens = std.mem.tokenizeAny(u8, topic, " .,_-/\t\r\n");
    while (tokens.next()) |token| {
        if (token.len < 3) continue;
        if (containsWordIgnoreCase(file, token)) try array.append(.{ .string = try std.fmt.allocPrint(allocator, "path matches `{s}`", .{token}) });
        if (try containsTextIgnoreCase(allocator, bytes, token)) try array.append(.{ .string = try std.fmt.allocPrint(allocator, "source mentions `{s}`", .{token}) });
        if (array.items.len >= 3) break;
    }
    if (array.items.len == 0) try array.append(.{ .string = "weak project-local similarity" });
    return .{ .array = array };
}

fn appendTokens(allocator: std.mem.Allocator, list: *std.ArrayList([]const u8), text: ?[]const u8) !void {
    const raw = text orelse return;
    var tokens = std.mem.tokenizeAny(u8, raw, ",\n\r\t ");
    while (tokens.next()) |token| try appendUniqueToken(allocator, list, token);
}

fn appendUniqueToken(allocator: std.mem.Allocator, list: *std.ArrayList([]const u8), token: []const u8) !void {
    for (list.items) |existing| if (std.mem.eql(u8, existing, token)) return;
    try list.append(allocator, try allocator.dupe(u8, token));
}

fn freeStringList(allocator: std.mem.Allocator, values: []const []const u8) void {
    for (values) |value| allocator.free(value);
}

fn appendUniqueStringValue(allocator: std.mem.Allocator, array: *std.json.Array, value: []const u8) !void {
    for (array.items) |item| switch (item) {
        .string => |existing| if (std.mem.eql(u8, existing, value)) return,
        else => {},
    };
    try array.append(try ownedString(allocator, value));
}

fn ownedString(allocator: std.mem.Allocator, value: []const u8) !std.json.Value {
    return .{ .string = try allocator.dupe(u8, value) };
}

fn stringArrayValue(allocator: std.mem.Allocator, values: []const []const u8) !std.json.Value {
    var array = std.json.Array.init(allocator);
    for (values) |value| try array.append(.{ .string = value });
    return .{ .array = array };
}

fn containsWordIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    // Compare case-insensitively without a fixed-size buffer so needles longer
    // than 128 bytes (e.g. a long caller-supplied topic) are not silently dropped.
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn asciiContainsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn containsTextIgnoreCase(allocator: std.mem.Allocator, haystack: []const u8, needle: []const u8) !bool {
    const lower_haystack = try std.ascii.allocLowerString(allocator, haystack);
    defer allocator.free(lower_haystack);
    const lower_needle = try std.ascii.allocLowerString(allocator, needle);
    defer allocator.free(lower_needle);
    return std.mem.indexOf(u8, lower_haystack, lower_needle) != null;
}

const fakes = @import("../../../testing/fakes/root.zig");

test "import cycles reports workspace SCCs without architecture policy labels" {
    var fake_scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer fake_scanner.deinit();
    var fake_workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer fake_workspace.deinit();

    try fake_scanner.expectScan(.{
        .path_prefix = "",
        .max_files = 4,
        .provenance = "static_analysis.import_graph",
    }, &.{ "src/a.zig", "src/b.zig", "src/c.zig" });
    try fake_workspace.expectRead(.{
        .path = "src/a.zig",
        .max_bytes = max_source_read,
        .provenance = "static_analysis.import_graph",
    }, "const b = @import(\"b.zig\");\n");
    try fake_workspace.expectRead(.{
        .path = "src/b.zig",
        .max_bytes = max_source_read,
        .provenance = "static_analysis.import_graph",
    }, "const a = @import(\"a.zig\");\n");
    try fake_workspace.expectRead(.{
        .path = "src/c.zig",
        .max_bytes = max_source_read,
        .provenance = "static_analysis.import_graph",
    }, "const std = @import(\"std\");\n");

    const ctx = app_context.StaticAnalysisContext{
        .workspace = .{ .root = "/workspace" },
        .workspace_store = fake_workspace.port(),
        .workspace_scanner = fake_scanner.port(),
    };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try importCyclesValue(arena.allocator(), ctx, .{ .limit = 4 });
    const obj = value.object;
    try std.testing.expectEqual(@as(i64, 1), obj.get("cycle_count").?.integer);
    try std.testing.expectEqualStrings("medium", obj.get("severity").?.string);
    try std.testing.expect(std.mem.indexOf(u8, obj.get("policy").?.string, "hexagonal") == null);
    try fake_scanner.verify();
    try fake_workspace.verify();
}

test "safety catalog ignores obvious comments and strings" {
    var fake_scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer fake_scanner.deinit();
    var fake_workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer fake_workspace.deinit();

    try fake_scanner.expectScan(.{
        .path_prefix = "",
        .max_files = workspace_scans.record_scan_floor,
        .provenance = "static_analysis.safety_site_catalog",
    }, &.{"src/main.zig"});
    try fake_workspace.expectRead(.{
        .path = "src/main.zig",
        .max_bytes = max_source_read,
        .provenance = "static_analysis.safety_site_catalog",
    },
        \\// @panic("comment")
        \\const text = "unreachable";
        \\fn f() void { _ = foo() catch unreachable; }
    );

    const ctx = app_context.StaticAnalysisContext{
        .workspace = .{ .root = "/workspace" },
        .workspace_store = fake_workspace.port(),
        .workspace_scanner = fake_scanner.port(),
    };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try safetySiteCatalogValue(arena.allocator(), ctx, .{ .limit = 10 });
    const sites = value.object.get("sites").?.array;
    try std.testing.expectEqual(@as(usize, 1), sites.items.len);
    try std.testing.expectEqualStrings("catch_unreachable", sites.items[0].object.get("kind").?.string);
}

/// Comptime string repetition (the `**` operator was removed in Zig 0.17).
fn repeated(comptime pattern: []const u8, comptime count: usize) *const [pattern.len * count]u8 {
    return comptime blk: {
        var out: [pattern.len * count]u8 = undefined;
        for (0..count) |index| @memcpy(out[index * pattern.len ..][0..pattern.len], pattern);
        const final = out;
        break :blk &final;
    };
}

test "containsWordIgnoreCase matches needles longer than 128 bytes" {
    // A topic token longer than the former 128-byte buffer ceiling must still
    // match case-insensitively rather than silently returning false.
    const needle = comptime repeated("Aa", 80); // 160 bytes, > 128
    try std.testing.expect(needle.len > 128);

    var haystack: [256]u8 = undefined;
    const lowered = std.ascii.lowerString(haystack[0..needle.len], needle);
    try std.testing.expect(containsWordIgnoreCase(lowered, needle));
    try std.testing.expect(containsWordIgnoreCase("prefix/" ++ comptime repeated("aA", 80), needle));
    try std.testing.expect(!containsWordIgnoreCase("short", needle));
}

test "snapshot tools scan past a small result limit and find a test in a late file" {
    var fake_scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer fake_scanner.deinit();
    var fake_workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer fake_workspace.deinit();

    // `limit` caps returned matches: a limit of 1 used to scan one file,
    // so a test in any later path was never seen.
    try fake_scanner.expectScan(.{ .max_files = workspace_scans.record_scan_floor, .provenance = "static_analysis.test_name_resolve" }, &.{ "src/a.zig", "src/b.zig", "src/zz_needle.zig" });
    try fake_workspace.expectRead(.{ .path = "src/a.zig", .max_bytes = max_source_read, .provenance = "static_analysis.test_name_resolve" }, "test \"alpha\" {}\n");
    try fake_workspace.expectRead(.{ .path = "src/b.zig", .max_bytes = max_source_read, .provenance = "static_analysis.test_name_resolve" }, "pub fn b() void {}\n");
    try fake_workspace.expectRead(.{ .path = "src/zz_needle.zig", .max_bytes = max_source_read, .provenance = "static_analysis.test_name_resolve" }, "test \"needle\" {}\n");

    const ctx = app_context.StaticAnalysisContext{
        .workspace = .{ .root = "/workspace" },
        .workspace_store = fake_workspace.port(),
        .workspace_scanner = fake_scanner.port(),
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try testNameResolveValue(arena.allocator(), ctx, .{ .filters = "needle", .limit = 1 });
    const obj = value.object;
    const matches = obj.get("matches").?.array;
    try std.testing.expectEqual(@as(usize, 1), matches.items.len);
    try std.testing.expectEqualStrings("src/zz_needle.zig", matches.items[0].object.get("file").?.string);
    try std.testing.expectEqualStrings("high", obj.get("confidence").?.string);
    try std.testing.expect(!obj.get("scan_truncated").?.bool);
    try std.testing.expect(obj.get("result_complete").?.bool);
    try std.testing.expectEqual(@as(i64, workspace_scans.record_scan_floor), obj.get("scan_limit").?.integer);
    try fake_scanner.verify();
    try fake_workspace.verify();
}

test "snapshot tools report a truncated scan and lower their confidence" {
    var fake_scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer fake_scanner.deinit();
    var fake_workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer fake_workspace.deinit();

    const scan_limit = workspace_scans.record_scan_floor + 1000;
    try fake_scanner.expectTruncatedScan(.{ .max_files = scan_limit, .provenance = "static_analysis.module_surface" }, &.{"src/a.zig"}, scan_limit + 25);
    try fake_workspace.expectRead(.{ .path = "src/a.zig", .max_bytes = max_source_read, .provenance = "static_analysis.module_surface" }, "pub fn a() void {}\n");
    try fake_scanner.expectScanWithUnreadableDirs(.{ .max_files = workspace_scans.record_scan_floor, .provenance = "static_analysis.symbol_dossier" }, &.{"src/a.zig"}, &.{"private"}, 1);
    try fake_workspace.expectRead(.{ .path = "src/a.zig", .max_bytes = max_source_read, .provenance = "static_analysis.symbol_dossier" }, "pub fn a() void {}\n");

    const ctx = app_context.StaticAnalysisContext{
        .workspace = .{ .root = "/workspace" },
        .workspace_store = fake_workspace.port(),
        .workspace_scanner = fake_scanner.port(),
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const surface = (try moduleSurfaceValue(arena.allocator(), ctx, .{ .limit = scan_limit })).object;
    try std.testing.expectEqualStrings("low", surface.get("confidence").?.string);
    try std.testing.expect(surface.get("scan_truncated").?.bool);
    try std.testing.expectEqual(@as(i64, scan_limit + 25), surface.get("matched_file_count").?.integer);
    try std.testing.expectEqual(@as(i64, 25), surface.get("omitted_file_count").?.integer);
    try std.testing.expect(surface.get("partial_result").?.bool);

    const dossier = (try symbolDossierValue(arena.allocator(), ctx, .{ .symbol = "a", .limit = 5 })).object;
    try std.testing.expectEqualStrings("low", dossier.get("confidence").?.string);
    try std.testing.expect(!dossier.get("scan_truncated").?.bool);
    try std.testing.expectEqual(@as(i64, 1), dossier.get("unreadable_dir_count").?.integer);
    try std.testing.expect(!dossier.get("result_complete").?.bool);
    try fake_scanner.verify();
    try fake_workspace.verify();
}

test "module surface and dossier cap returned lists at limit and count every match" {
    var fake_scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer fake_scanner.deinit();
    var fake_workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer fake_workspace.deinit();
    const files = [_][]const u8{ "src/a.zig", "src/b.zig", "tools/use_a.zig", "tools/use_b.zig" };
    const bytes = [_][]const u8{
        "pub fn one() void {}\npub fn two() void {}\npub const sub = @import(\"b.zig\");\n",
        "pub fn one() void {}\npub const more = @import(\"c.zig\");\ntest \"one\" { one(); }\ntest \"one again\" { one(); }\n",
        "const a = @import(\"../src/a.zig\");\n",
        "const b = @import(\"../src/b.zig\");\n",
    };
    for ([_][]const u8{ "static_analysis.module_surface", "static_analysis.symbol_dossier" }) |provenance| {
        try fake_scanner.expectScan(.{ .max_files = workspace_scans.record_scan_floor, .provenance = provenance }, &files);
        for (files, bytes) |file, text| try fake_workspace.expectRead(.{ .path = file, .max_bytes = max_source_read, .provenance = provenance }, text);
    }
    const ctx = app_context.StaticAnalysisContext{
        .workspace = .{ .root = "/workspace" },
        .workspace_store = fake_workspace.port(),
        .workspace_scanner = fake_scanner.port(),
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // The scan no longer stops at `limit` files, so `limit` caps the lists.
    const surface = (try moduleSurfaceValue(arena.allocator(), ctx, .{ .path = "src", .limit = 1 })).object;
    try std.testing.expectEqual(@as(usize, 1), surface.get("public_exports").?.array.items.len);
    try std.testing.expectEqual(@as(i64, 5), surface.get("public_export_count").?.integer);
    try std.testing.expectEqual(@as(usize, 1), surface.get("re_exports").?.array.items.len);
    try std.testing.expectEqual(@as(i64, 2), surface.get("re_export_count").?.integer);
    try std.testing.expectEqual(@as(usize, 1), surface.get("consumers").?.array.items.len);
    try std.testing.expectEqual(@as(i64, 2), surface.get("consumer_count").?.integer);
    try std.testing.expect(surface.get("unused_export_count").?.integer >= 1);
    try std.testing.expect(surface.get("truncated").?.bool);
    try std.testing.expect(surface.get("result_complete").?.bool);

    const dossier = (try symbolDossierValue(arena.allocator(), ctx, .{ .symbol = "one", .limit = 1 })).object;
    try std.testing.expectEqual(@as(usize, 1), dossier.get("declarations").?.array.items.len);
    try std.testing.expectEqual(@as(i64, 2), dossier.get("declaration_count").?.integer);
    try std.testing.expectEqual(@as(usize, 1), dossier.get("tests").?.array.items.len);
    try std.testing.expectEqual(@as(i64, 2), dossier.get("test_count").?.integer);
    try std.testing.expect(dossier.get("truncated").?.bool);
    try std.testing.expect(dossier.get("public_api_member").?.bool);
    try fake_scanner.verify();
    try fake_workspace.verify();
}

test "workspace snapshot frees every copy when an allocation fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, loadSnapshotWithAllocator, .{});
}

/// Loads a two-file snapshot with tests, public declarations and helpers on
/// `allocator`, so each allocation of the loader can be made to fail.
fn loadSnapshotWithAllocator(allocator: std.mem.Allocator) !void {
    var fake_scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer fake_scanner.deinit();
    var fake_workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer fake_workspace.deinit();
    try fake_scanner.expectScanWithUnreadableDirs(.{ .max_files = workspace_scans.record_scan_floor, .provenance = "snapshot" }, &.{ "src/a.zig", "src/testing/b.zig" }, &.{"private"}, 1);
    try fake_workspace.expectRead(.{ .path = "src/a.zig", .max_bytes = max_source_read, .provenance = "snapshot" }, "pub fn a() void {}\ntest \"a\" { a(); }\n");
    try fake_workspace.expectRead(.{ .path = "src/testing/b.zig", .max_bytes = max_source_read, .provenance = "snapshot" }, "pub fn makeFixture() void {}\ntest \"b\" {}\n");
    const ctx = app_context.StaticAnalysisContext{
        .workspace = .{ .root = "/workspace" },
        .workspace_store = fake_workspace.port(),
        .workspace_scanner = fake_scanner.port(),
    };
    const snapshot = try loadWorkspaceSnapshot(allocator, ctx, 1, "snapshot");
    defer snapshot.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), snapshot.sources.len);
    try std.testing.expectEqual(@as(usize, 2), snapshot.tests.len);
    try std.testing.expectEqual(@as(usize, 1), snapshot.coverage.unreadable_dir_count);
}

test "batched use counts match the per-name line scan" {
    // Longer than the identifier runs names are matched through.
    const long_x: [301]u8 = @splat('x');
    const long_y: [300]u8 = @splat('y');
    const sources = [_]SourceRecord{
        .{ .file = "src/a.zig", .bytes = "pub fn init() void {}\npub fn deinit() void { init(); init(); }\r\nconst x = @\"odd name\";\n// init deinit reinit\n" },
        .{ .file = "src/b.zig", .bytes = "const a = @import(\"a.zig\");\ntest { a.init(); a.deinit(); }\nconst y = @\"odd name\"; const z = initial;\nlast_line_init" },
        .{ .file = "src/a.zig", .bytes = "pub fn init() void {}\n" },
        .{ .file = "src/empty.zig", .bytes = "" },
        .{ .file = "src/long.zig", .bytes = long_x ++ "\n" ++ long_y ++ " init deinit\n" },
    };
    const names = [_][]const u8{ "init", "deinit", "@\"odd name\"", "odd name", "a.init", "initial", "last_line_init", "init(); init", "", "missing", "i", "_", "();", "init deinit", "a.deinit()", long_x[0..300], long_y ++ " init" };
    var counter: LineUseCounter = .{ .site_limit = 2 };
    defer counter.deinit(std.testing.allocator);
    for (names) |name| try counter.addName(std.testing.allocator, name);
    try counter.addName(std.testing.allocator, "init");
    try counter.countLines(std.testing.allocator, &sources);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const files = [_][]const u8{ "src/a.zig", "src/b.zig", "src/empty.zig", "src/long.zig", "src/none.zig", "" };
    for (names) |name| {
        for (files) |file| {
            for (0..7) |line| {
                try std.testing.expectEqual(symbolUseCount(&sources, name, file, line, std.math.maxInt(usize)), counter.usesOutside(&sources, name, file, line));
            }
            for (0..3) |limit| {
                const expected = (try usageSitesValue(arena.allocator(), &sources, name, file, limit)).array.items;
                const actual = (try counter.usageSites(arena.allocator(), &sources, name, file, limit)).array.items;
                try std.testing.expectEqual(expected.len, actual.len);
                for (expected, actual) |want, got| {
                    try std.testing.expectEqualStrings(want.object.get("file").?.string, got.object.get("file").?.string);
                    try std.testing.expectEqual(want.object.get("line").?.integer, got.object.get("line").?.integer);
                    try std.testing.expectEqualStrings(want.object.get("text").?.string, got.object.get("text").?.string);
                }
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 3), symbolUseCount(&sources, "init", "src/a.zig", 1, 3));
    try std.testing.expectEqual(@as(usize, 6), counter.usesOutside(&sources, "init", "src/a.zig", 1));
}

test "batched use counts free their scratch when an allocation fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, countUsesWithAllocator, .{});
}

fn countUsesWithAllocator(allocator: std.mem.Allocator) !void {
    const sources = [_]SourceRecord{
        .{ .file = "src/a.zig", .bytes = "pub fn alpha() void {}\nfn beta() void { alpha(); }\n" },
        .{ .file = "src/b.zig", .bytes = "test { a.alpha(); a.beta(); }\n" },
    };
    var counter: LineUseCounter = .{ .site_limit = 1 };
    defer counter.deinit(allocator);
    try counter.addName(allocator, "alpha");
    try counter.addName(allocator, "beta");
    try counter.addName(allocator, "a.beta");
    try counter.addName(allocator, "x y");
    try counter.countLines(allocator, &sources);
    try std.testing.expectEqual(@as(usize, 2), counter.usesOutside(&sources, "alpha", "src/a.zig", 1));
}
