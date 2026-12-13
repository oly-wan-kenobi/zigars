//! Workspace scanning use-cases for import graph and targeted source extraction.
const std = @import("std");

const app_context = @import("../../context.zig");
const ports = @import("../../ports.zig");
const zig_analysis = @import("../../../domain/zig/analysis.zig");
const parser_toolchain = @import("../../../domain/zig/parser_toolchain.zig");

/// Default scan limit used when the caller omits an explicit value. A scan
/// that hits it says so (`scan_truncated`, `partial_result`), so callers can
/// raise `limit` instead of trusting an incomplete graph.
pub const default_scan_limit: usize = 200;
/// Default source read limit used when the caller omits an explicit value.
pub const default_source_read_limit: usize = 512 * 1024;

/// How much of the workspace a file-capped scan covered. Files are taken in
/// sorted path order, so the same files are covered on every run.
pub const ScanCoverage = struct {
    /// File cap the scan ran with.
    limit: usize = 0,
    /// True when the workspace holds more matching files than `limit`.
    truncated: bool = false,
    /// Matching files found before the cap; null when the scanner did not count.
    matched_file_count: ?usize = null,
    /// Directories the scan could not open or read and skipped; files under
    /// them are missing from the result whatever `limit` is.
    unreadable_dir_count: usize = 0,
    /// Paths of the first skipped directories. Borrowed from the scan result
    /// for `fromScan`; owned by a `clone`, which `deinit` frees.
    unreadable_dirs: []const []const u8 = &.{},

    /// Coverage of one scanner result that was requested with `limit`.
    /// Borrows the skipped-directory paths from `scan`.
    pub fn fromScan(limit: usize, scan: ports.WorkspaceScanResult) ScanCoverage {
        return .{
            .limit = limit,
            .truncated = scan.truncated,
            .matched_file_count = scan.matched_file_count,
            .unreadable_dir_count = scan.unreadable_dir_count,
            .unreadable_dirs = scan.unreadable_dirs,
        };
    }

    /// Copy that owns its skipped-directory paths, for a result that
    /// outlives the scan; free it with `deinit`. A scan of a sub-directory
    /// reports paths relative to it: pass that directory as `prefix` to make
    /// them workspace-relative (empty or "." keeps them as they are).
    pub fn clone(self: ScanCoverage, allocator: std.mem.Allocator, prefix: []const u8) !ScanCoverage {
        const base = std.mem.trimEnd(u8, prefix, "/");
        const dirs = try allocator.alloc([]const u8, self.unreadable_dirs.len);
        var filled: usize = 0;
        errdefer {
            for (dirs[0..filled]) |dir| allocator.free(dir);
            allocator.free(dirs);
        }
        for (self.unreadable_dirs, 0..) |dir, index| {
            dirs[index] = if (base.len == 0 or std.mem.eql(u8, base, "."))
                try allocator.dupe(u8, dir)
            else
                try std.fmt.allocPrint(allocator, "{s}/{s}", .{ base, dir });
            filled += 1;
        }
        var copy = self;
        copy.unreadable_dirs = dirs;
        return copy;
    }

    /// Frees the paths of a `clone`; do not call on a `fromScan` value.
    pub fn deinit(self: ScanCoverage, allocator: std.mem.Allocator) void {
        for (self.unreadable_dirs) |dir| allocator.free(dir);
        allocator.free(self.unreadable_dirs);
    }

    /// True when files were left out: the cap cut the listing or a
    /// directory could not be read.
    pub fn incomplete(self: ScanCoverage) bool {
        return self.truncated or self.unreadable_dir_count > 0;
    }
};

/// Writes scan coverage onto a result object: `scan_limit`, `scan_truncated`,
/// and, when the scanner counted them, `matched_file_count` and
/// `omitted_file_count`, then `unreadable_dir_count` and `unreadable_dirs`
/// (directories the walk skipped). Result objects that carry
/// `scan_truncated: true` or a non-zero `unreadable_dir_count` are
/// incomplete, and the MCP adapter lowers their stated confidence. Strings
/// are copied with `allocator`, which owns the whole object.
pub fn putScanCoverage(allocator: std.mem.Allocator, obj: *std.json.ObjectMap, coverage: ScanCoverage) !void {
    try obj.put(allocator, "scan_limit", .{ .integer = @intCast(coverage.limit) });
    try obj.put(allocator, "scan_truncated", .{ .bool = coverage.truncated });
    if (coverage.matched_file_count) |matched| {
        try obj.put(allocator, "matched_file_count", .{ .integer = @intCast(matched) });
        try obj.put(allocator, "omitted_file_count", .{ .integer = @intCast(matched -| coverage.limit) });
    }
    try obj.put(allocator, "unreadable_dir_count", .{ .integer = @intCast(coverage.unreadable_dir_count) });
    var dirs = std.json.Array.init(allocator);
    for (coverage.unreadable_dirs) |dir| try dirs.append(.{ .string = try allocator.dupe(u8, dir) });
    try obj.put(allocator, "unreadable_dirs", .{ .array = dirs });
}

/// Fewest files a tool scans when its `limit` caps returned records rather
/// than files (the semantic index's default scan size): a small record limit
/// must not shrink the scan and hide files. A larger `limit` raises it.
pub const record_scan_floor: usize = 2000;

/// File cap for a workspace scan behind a result of at most `result_limit`
/// records.
pub fn recordScanLimit(result_limit: usize) usize {
    return @max(result_limit, record_scan_floor);
}

/// Writes scan coverage, `skipped_file_count`, and `partial_result`/
/// `result_complete` (files were left out: by the cap, an unreadable
/// directory, or `skipped_file_count` unreadable files) onto a result.
pub fn putResultCoverage(allocator: std.mem.Allocator, obj: *std.json.ObjectMap, coverage: ScanCoverage, skipped_file_count: usize) !void {
    try putScanCoverage(allocator, obj, coverage);
    const partial = coverage.incomplete() or skipped_file_count > 0;
    try obj.put(allocator, "skipped_file_count", .{ .integer = @intCast(skipped_file_count) });
    try obj.put(allocator, "partial_result", .{ .bool = partial });
    try obj.put(allocator, "result_complete", .{ .bool = !partial });
}

/// `confidence` one tier lower when the scan left files out, since a match
/// missing from those files is not evidence of absence.
pub fn coverageConfidence(confidence: []const u8, coverage: ScanCoverage) []const u8 {
    return if (coverage.incomplete()) parser_toolchain.downgradeConfidence(confidence) else confidence;
}

/// Carries import graph request data across use case and port boundaries.
pub const ImportGraphRequest = struct {
    limit: usize = default_scan_limit,
    max_bytes: usize = default_source_read_limit,
};

/// Carries import edge data across use case and port boundaries.
pub const ImportEdge = struct {
    import: []const u8,
};

/// Carries import file data across use case and port boundaries.
pub const ImportFile = struct {
    file: []const u8,
    imports: []ImportEdge,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: ImportFile, allocator: std.mem.Allocator) void {
        allocator.free(self.file);
        for (self.imports) |item| allocator.free(item.import);
        allocator.free(self.imports);
    }
};

/// Carries skipped file data across use case and port boundaries.
pub const SkippedFile = struct {
    path: []const u8,
    error_name: []const u8,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: SkippedFile, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.error_name);
    }
};

/// Carries import graph result data across use case and port boundaries.
pub const ImportGraphResult = struct {
    files: []ImportFile,
    skipped_files: []SkippedFile,
    /// How much of the workspace the scan covered; owns its paths.
    coverage: ScanCoverage = .{},

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: ImportGraphResult, allocator: std.mem.Allocator) void {
        for (self.files) |file| file.deinit(allocator);
        allocator.free(self.files);
        for (self.skipped_files) |item| item.deinit(allocator);
        allocator.free(self.skipped_files);
        self.coverage.deinit(allocator);
    }

    /// True when files were left out: the scan hit its cap, a directory
    /// could not be read, or a file read failed.
    pub fn partial(self: ImportGraphResult) bool {
        return self.coverage.incomplete() or self.skipped_files.len > 0;
    }

    /// Writes scan coverage plus `partial_result`/`result_complete` onto a
    /// result object built from this graph.
    pub fn putCoverage(self: ImportGraphResult, allocator: std.mem.Allocator, obj: *std.json.ObjectMap) !void {
        try putScanCoverage(allocator, obj, self.coverage);
        try obj.put(allocator, "partial_result", .{ .bool = self.partial() });
        try obj.put(allocator, "result_complete", .{ .bool = !self.partial() });
    }
};

/// Builds an advisory import graph from the string-literal `@import("...")`
/// calls in each workspace .zig file's token stream (no parse, so dynamic or
/// aliased imports are missed; text in comments and strings is not an import).
/// Unreadable files are recorded in `skipped_files` instead of failing the
/// scan, and `coverage` says whether the file cap or an unreadable directory
/// left files out. The returned
/// result owns every slice and string; the caller `deinit`s it.
pub fn importGraph(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: ImportGraphRequest) ports.PortError!ImportGraphResult {
    const normalized_limit = @max(request.limit, 1);
    var scan = try context.workspace_scanner.scanZigFiles(allocator, .{
        .max_files = normalized_limit,
        .provenance = "static_analysis.import_graph",
    });
    defer scan.deinit(allocator);

    // `*_owned` flags drive the defers: while true the list (and its entries) are
    // freed on any early error; once ownership is handed to the result they flip
    // to false so success does not double-free what the caller now owns.
    var files: std.ArrayList(ImportFile) = .empty;
    var files_owned = true;
    defer if (files_owned) files.deinit(allocator);
    defer if (files_owned) for (files.items) |item| item.deinit(allocator);
    var skipped_files: std.ArrayList(SkippedFile) = .empty;
    var skipped_owned = true;
    defer if (skipped_owned) skipped_files.deinit(allocator);
    defer if (skipped_owned) for (skipped_files.items) |item| item.deinit(allocator);

    for (scan.files) |file| {
        const read = context.workspace_store.read(allocator, .{
            .path = file.path,
            .max_bytes = request.max_bytes,
            .provenance = "static_analysis.import_graph",
        }) catch |err| {
            const skipped_path = try allocator.dupe(u8, file.path);
            errdefer allocator.free(skipped_path);
            const error_name = try allocator.dupe(u8, @errorName(err));
            errdefer allocator.free(error_name);
            try skipped_files.append(allocator, .{ .path = skipped_path, .error_name = error_name });
            continue;
        };
        defer read.deinit(allocator);

        var imports = std.ArrayList(ImportEdge).empty;
        var imports_owned = true;
        defer if (imports_owned) imports.deinit(allocator);
        defer if (imports_owned) for (imports.items) |item| allocator.free(item.import);
        const source = try allocator.dupeSentinel(u8, read.bytes, 0);
        defer allocator.free(source);
        var targets = zig_analysis.ImportTargetIterator.init(source);
        while (targets.next()) |target| {
            const name = try zig_analysis.importTargetName(allocator, target);
            errdefer allocator.free(name);
            try imports.append(allocator, .{ .import = name });
        }

        const owned_file = try allocator.dupe(u8, file.path);
        var file_owned = true;
        defer if (file_owned) allocator.free(owned_file);
        const owned_imports = try imports.toOwnedSlice(allocator);
        imports_owned = false;
        errdefer {
            for (owned_imports) |item| allocator.free(item.import);
            allocator.free(owned_imports);
        }
        try files.append(allocator, .{
            .file = owned_file,
            .imports = owned_imports,
        });
        file_owned = false;
    }

    const coverage = try ScanCoverage.fromScan(normalized_limit, scan).clone(allocator, "");
    errdefer coverage.deinit(allocator);
    const owned_files = try files.toOwnedSlice(allocator);
    files_owned = false;
    errdefer {
        for (owned_files) |item| item.deinit(allocator);
        allocator.free(owned_files);
    }
    const owned_skipped = try skipped_files.toOwnedSlice(allocator);
    skipped_owned = false;
    return .{
        .files = owned_files,
        .skipped_files = owned_skipped,
        .coverage = coverage,
    };
}

/// Renders an `importGraph` result as advisory Markdown (one section per file).
/// Borrows `result`; the returned text is allocator-owned and freed by the caller.
pub fn importGraphText(allocator: std.mem.Allocator, result: ImportGraphResult) ![]u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var out: std.ArrayList(u8) = .empty;
    var out_owned = true;
    defer if (out_owned) out.deinit(allocator);
    try out.appendSlice(allocator, "# Import graph\n\n");
    try out.appendSlice(allocator, "Capability tier: advisory_orientation. Confidence: medium heuristic string-literal @import scan (orientation_only). Use `zig_imports` with mode=file or compiler/ZLS checks when precision matters.\n\n");

    for (result.files) |file| {
        try out.print(allocator, "## {s}\n", .{file.file});
        if (file.imports.len == 0) {
            try out.appendSlice(allocator, "- no string-literal imports found\n\n");
            continue;
        }
        for (file.imports) |item| {
            try out.print(allocator, "- {s}\n", .{item.import});
        }
        try out.append(allocator, '\n');
    }
    if (result.skipped_files.len > 0) {
        try out.print(allocator, "\nSkipped unreadable files: {d}\n", .{result.skipped_files.len});
    }
    if (result.coverage.truncated) {
        try out.print(allocator, "\nScan truncated: only the first {d} Zig files in path order were read", .{result.coverage.limit});
        if (result.coverage.matched_file_count) |matched| try out.print(allocator, " ({d} found)", .{matched});
        try out.appendSlice(allocator, "; raise `limit` to cover the rest.\n");
    }
    if (result.coverage.unreadable_dir_count > 0) {
        try out.print(allocator, "\nSkipped unreadable directories: {d}", .{result.coverage.unreadable_dir_count});
        for (result.coverage.unreadable_dirs, 0..) |dir, index| {
            try out.print(allocator, "{s}{s}", .{ if (index == 0) " (" else ", ", dir });
        }
        if (result.coverage.unreadable_dirs.len > 0) try out.append(allocator, ')');
        try out.append(allocator, '\n');
    }
    const text = try out.toOwnedSlice(allocator);
    out_owned = false;
    return text;
}
