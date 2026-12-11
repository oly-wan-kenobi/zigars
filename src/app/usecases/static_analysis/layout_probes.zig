//! Standalone compiler probes for Zig layout evidence.
//!
//! Probes are generated under the workspace cache and invoke direct `zig`
//! commands. They do not import project modules or execute build.zig.
const std = @import("std");

const app_context = @import("../../context.zig");
const ports = @import("../../ports.zig");
const artifact_paths = @import("../../../domain/artifact_paths.zig");
const parser_toolchain = @import("../../../domain/zig/parser_toolchain.zig");

pub const default_memory_targets = "x86_64-linux";
pub const default_abi_targets = "x86_64-linux x86-linux";

const max_targets = 5;
const max_measured_declarations = 16;
const max_command_output = 24 * 1024;
const target_metadata_output = 4096;
const probe_provenance = "static_analysis.layout_probe";

/// A member of a struct body that the probe leaves unmeasured, and why.
pub const SkippedField = struct {
    /// Allocator-owned text of the member as written in the source.
    name: []const u8,
    /// Static explanation.
    reason: []const u8,
};

/// Extracted layout-sensitive declaration that can be copied into a standalone
/// probe without importing project modules.
pub const LayoutDeclaration = struct {
    file: []const u8,
    line: usize,
    name: []const u8,
    kind: []const u8,
    source: []const u8,
    /// Names of the struct's own fields, in source order. Fields of a nested
    /// anonymous struct belong to that struct and are not listed.
    fields: []const []const u8,
    /// Members of the struct body that are not probed (see `SkippedField`).
    skipped_fields: []const SkippedField = &.{},

    pub fn deinit(self: LayoutDeclaration, allocator: std.mem.Allocator) void {
        allocator.free(self.file);
        allocator.free(self.name);
        allocator.free(self.source);
        for (self.fields) |field| allocator.free(field);
        allocator.free(self.fields);
        for (self.skipped_fields) |skipped| allocator.free(skipped.name);
        allocator.free(self.skipped_fields);
    }
};

/// Owned declaration list.
pub const DeclarationSet = struct {
    declarations: []LayoutDeclaration,

    pub fn deinit(self: DeclarationSet, allocator: std.mem.Allocator) void {
        for (self.declarations) |declaration| declaration.deinit(allocator);
        allocator.free(self.declarations);
    }
};

/// Compiler probe options supplied by an MCP tool.
pub const ProbeOptions = struct {
    tool_name: []const u8,
    targets: ?[]const u8 = null,
    timeout_ms: u64,
    allow_project_comptime: bool = false,
    compare_targets: bool = false,
};

const TargetList = struct {
    values: []const []const u8,

    fn deinit(self: TargetList, allocator: std.mem.Allocator) void {
        for (self.values) |value| allocator.free(value);
        allocator.free(self.values);
    }
};

const ProbeStatus = struct {
    label: []const u8,
    measured: usize,
    /// Measurements with size and alignment but an incomplete field list.
    partial: usize,
    unsupported: usize,
    failed: usize,
};

/// Adds layout declarations found in `bytes` to `out`.
pub fn appendDeclarations(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(LayoutDeclaration),
    file: []const u8,
    bytes: []const u8,
    limit: usize,
    abi_only: bool,
) !void {
    // Append in deterministic order so completion and snapshot output remain stable.
    var offset: usize = 0;
    var line_no: usize = 1;
    while (offset < bytes.len and out.items.len < limit) {
        const line_end = std.mem.indexOfScalarPos(u8, bytes, offset, '\n') orelse bytes.len;
        const line = bytes[offset..line_end];
        defer {
            offset = if (line_end < bytes.len) line_end + 1 else bytes.len;
            line_no += 1;
        }

        const sanitized = try sanitizeCodeLine(allocator, line);
        defer allocator.free(sanitized);
        const kind = layoutKind(sanitized) orelse continue;
        if (abi_only and !abiLayoutKind(kind)) continue;
        const name = declarationName(sanitized) orelse continue;
        const declaration_source = extractDeclarationSource(bytes, offset) orelse continue;
        const members = try scanStructMembers(allocator, declaration_source, std.mem.endsWith(u8, kind, "struct"));
        errdefer members.deinit(allocator);
        try out.append(allocator, .{
            .file = try allocator.dupe(u8, file),
            .line = line_no,
            .name = try allocator.dupe(u8, name),
            .kind = kind,
            .source = try allocator.dupe(u8, declaration_source),
            .fields = members.fields,
            .skipped_fields = members.skipped,
        });
    }
}

/// Runs standalone `zig build-obj` layout probes and returns structured evidence.
/// Fails closed to an empty, non-measured result when no command runner is bound,
/// when the compiler cache directory does not resolve to a location inside the
/// zigars cache (see `prepareCacheDir`), or when the toolchain is outside the
/// supported window (Zig 0.16.x and 0.17.x),
/// caps work at `max_measured_declarations`,
/// and skips declarations that need project context (see `unsupportedReason`).
/// Returns an allocator-owned result object.
pub fn compilerEvidenceValue(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    declarations: []const LayoutDeclaration,
    options: ProbeOptions,
) ports.PortError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const requested_targets = options.targets orelse if (options.compare_targets) default_abi_targets else default_memory_targets;
    const targets = try parseTargets(allocator, requested_targets);
    defer targets.deinit(allocator);

    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "measurement_mode", .{ .string = "compiler_backed_standalone" });
    try obj.put(allocator, "targets", try dynamicStringArrayValue(allocator, targets.values));
    try obj.put(allocator, "target_count", .{ .integer = @intCast(targets.values.len) });
    const layout_cache_dir = try cacheDir(allocator, context);
    defer allocator.free(layout_cache_dir);
    try obj.put(allocator, "cache_dir", try ownedString(allocator, layout_cache_dir));
    try obj.put(allocator, "output_limit_bytes", .{ .integer = max_command_output });
    try obj.put(allocator, "execution_risk", try executionRiskValue(allocator, options.allow_project_comptime));

    const command_runner = context.command_runner orelse {
        try obj.put(allocator, "backend_status", .{ .string = "unavailable" });
        try obj.put(allocator, "resolution", .{ .string = "Bind a command runner and configured Zig executable before requesting compiler-backed layout measurements." });
        try putEmptyResults(allocator, &obj);
        return .{ .object = obj };
    };

    // The compiler writes its cache wherever `--cache-dir` points, so that
    // location is settled before any command runs.
    const cache_path = prepareCacheDir(allocator, context, layout_cache_dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try obj.put(allocator, "backend_status", .{ .string = "cache_dir_rejected" });
            try obj.put(allocator, "error", .{ .string = @errorName(err) });
            try obj.put(allocator, "resolution", .{ .string = "No compiler command was run: the layout probe cache directory (cache_dir) must be a real directory inside the zigars cache. Remove the symlink or file in its path and retry." });
            try putEmptyResults(allocator, &obj);
            return .{ .object = obj };
        },
    };
    defer allocator.free(cache_path);

    const zig_version = try runZigVersionValue(allocator, context, command_runner, options.timeout_ms);
    try obj.put(allocator, "zig_version", zig_version);
    const version_text = versionStringFromValue(obj.get("zig_version").?);
    if (!layoutProbeVersionSupported(version_text)) {
        try obj.put(allocator, "backend_status", .{ .string = "unsupported_zig_version" });
        try obj.put(allocator, "resolution", .{ .string = "Install or select a Zig release in the supported window (" ++ parser_toolchain.supported_window_text ++ ") before trusting compiler-backed ABI/layout measurements." });
        try putEmptyResults(allocator, &obj);
        return .{ .object = obj };
    }

    try obj.put(allocator, "target_metadata", try targetMetadataValues(allocator, context, command_runner, targets.values, options.timeout_ms));

    var measurements = std.json.Array.init(allocator);
    var unsupported = std.json.Array.init(allocator);
    var command_count: usize = 1 + targets.values.len;
    var measured_count: usize = 0;
    var partial_count: usize = 0;
    var failed_count: usize = 0;
    const declaration_limit = @min(declarations.len, max_measured_declarations);
    for (declarations[0..declaration_limit]) |declaration| {
        if (unsupportedReason(declaration, options.allow_project_comptime)) |reason| {
            try unsupported.append(try unsupportedValue(allocator, declaration, reason, options.allow_project_comptime));
            continue;
        }
        for (targets.values) |target| {
            const measurement = runDeclarationProbe(allocator, context, command_runner, declaration, target, cache_path, options.timeout_ms) catch |err| {
                failed_count += 1;
                try unsupported.append(try commandFailureValue(allocator, declaration, target, err));
                continue;
            };
            command_count += 1;
            if (stringField(measurement.object, "status")) |status| {
                if (std.mem.eql(u8, status, "measured")) {
                    measured_count += 1;
                } else if (std.mem.eql(u8, status, "partial")) {
                    partial_count += 1;
                } else {
                    failed_count += 1;
                }
            }
            try measurements.append(measurement);
        }
    }

    const status = probeStatus(.{
        .label = "compiler_probe_executed",
        .measured = measured_count,
        .partial = partial_count,
        .unsupported = unsupported.items.len,
        .failed = failed_count,
    });
    const comparison = try compareLayouts(allocator, measurements.items);
    try obj.put(allocator, "backend_status", .{ .string = status });
    try obj.put(allocator, "command_count", .{ .integer = @intCast(command_count) });
    try obj.put(allocator, "measured_declaration_limit", .{ .integer = @intCast(max_measured_declarations) });
    try obj.put(allocator, "measurement_count", .{ .integer = @intCast(measurements.items.len) });
    try obj.put(allocator, "partial_measurement_count", .{ .integer = @intCast(partial_count) });
    try obj.put(allocator, "unsupported_count", .{ .integer = @intCast(unsupported.items.len) });
    try obj.put(allocator, "measurements", .{ .array = measurements });
    try obj.put(allocator, "unsupported_measurements", .{ .array = unsupported });
    try obj.put(allocator, "layout_differences", .{ .array = comparison.changed });
    try obj.put(allocator, "unchanged_layouts", .{ .array = comparison.unchanged });
    try obj.put(allocator, "uncompared_layouts", .{ .array = comparison.uncompared });
    try obj.put(allocator, "resolution", .{ .string = "Use measurements only for declarations reported as measured; a partial measurement has a trustworthy size and alignment but names the fields it could not measure, and unsupported declarations need stronger project-aware evidence before ABI claims." });
    return .{ .object = obj };
}

/// The result lists of a run that measured nothing.
fn putEmptyResults(allocator: std.mem.Allocator, obj: *std.json.ObjectMap) !void {
    try obj.put(allocator, "measurements", .{ .array = std.json.Array.init(allocator) });
    try obj.put(allocator, "unsupported_measurements", .{ .array = std.json.Array.init(allocator) });
    try obj.put(allocator, "layout_differences", .{ .array = std.json.Array.init(allocator) });
    try obj.put(allocator, "unchanged_layouts", .{ .array = std.json.Array.init(allocator) });
    try obj.put(allocator, "uncompared_layouts", .{ .array = std.json.Array.init(allocator) });
}

fn probeStatus(status: ProbeStatus) []const u8 {
    const usable = status.measured + status.partial;
    if (usable == 0 and status.failed == 0 and status.unsupported == 0) return "no_layout_declarations";
    if (usable == 0) return "unsupported";
    if (status.partial > 0 or status.failed > 0 or status.unsupported > 0) return "partial";
    return status.label;
}

fn runZigVersionValue(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    command_runner: ports.CommandRunner,
    timeout_ms: u64,
) ports.PortError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var result = try command_runner.run(allocator, .{
        .argv = &.{ context.tool_paths.zig, "version" },
        .cwd = context.workspace.root,
        .timeout_ms = timeout_ms,
        .max_stdout_bytes = 128,
        .max_stderr_bytes = 2048,
        .provenance = probe_provenance,
    });
    defer result.deinit(allocator);

    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "version", try ownedString(allocator, std.mem.trim(u8, result.stdout, " \t\r\n")));
    try obj.put(allocator, "command", try commandResultValue(allocator, &.{ context.tool_paths.zig, "version" }, context.workspace.root, timeout_ms, 128, 2048, result));
    return .{ .object = obj };
}

fn targetMetadataValues(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    command_runner: ports.CommandRunner,
    targets: []const []const u8,
    timeout_ms: u64,
) ports.PortError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var array = std.json.Array.init(allocator);
    for (targets) |target| {
        const argv = &.{ context.tool_paths.zig, "build-exe", "--show-builtin", "-target", target };
        var result = command_runner.run(allocator, .{
            .argv = argv,
            .cwd = context.workspace.root,
            .timeout_ms = timeout_ms,
            .max_stdout_bytes = target_metadata_output,
            .max_stderr_bytes = 2048,
            .provenance = probe_provenance,
        }) catch |err| {
            var item = std.json.ObjectMap.empty;
            try item.put(allocator, "target", try ownedString(allocator, target));
            try item.put(allocator, "status", .{ .string = "metadata_unavailable" });
            try item.put(allocator, "error", .{ .string = @errorName(err) });
            try item.put(allocator, "command_argv", try dynamicStringArrayValue(allocator, argv));
            try array.append(.{ .object = item });
            continue;
        };
        defer result.deinit(allocator);
        var item = std.json.ObjectMap.empty;
        try item.put(allocator, "target", try ownedString(allocator, target));
        try item.put(allocator, "status", .{ .string = if (result.effectiveTerm().failed()) "command_failed" else "available" });
        try item.put(allocator, "basis", .{ .string = "zig build-exe --show-builtin -target" });
        try item.put(allocator, "stdout_excerpt", try ownedString(allocator, bounded(result.stdout, 1024)));
        try item.put(allocator, "command", try commandResultValue(allocator, argv, context.workspace.root, timeout_ms, target_metadata_output, 2048, result));
        try array.append(.{ .object = item });
    }
    return .{ .array = array };
}

/// Writes one probe and compiles it. `cache_path` is the absolute compiler
/// cache directory from `prepareCacheDir`.
fn runDeclarationProbe(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    command_runner: ports.CommandRunner,
    declaration: LayoutDeclaration,
    target: []const u8,
    cache_path: []const u8,
    timeout_ms: u64,
) ports.PortError!std.json.Value {
    const probe_source = try buildProbeSource(allocator, declaration);
    defer allocator.free(probe_source);
    const path = try probePath(allocator, declaration, target, probe_source);
    defer allocator.free(path);

    _ = try context.workspace_store.write(.{
        .path = path,
        .bytes = probe_source,
        .create_parent_dirs = true,
        .replace_existing = true,
        .provenance = probe_provenance,
    });
    // The compiler is handed the canonical location of the file just written,
    // not a relative name for it to look up again from its working directory.
    const probe_file = try context.workspace_store.resolve(allocator, .{
        .path = path,
        .for_output = true,
        .provenance = probe_provenance,
    });
    defer probe_file.deinit(allocator);

    // The probe uses @compileLog, so build-obj is expected to exit non-zero after
    // printing the measurements; evidence is parsed from stderr regardless of exit.
    const argv = &.{ context.tool_paths.zig, "build-obj", probe_file.path, "-target", target, "-fno-emit-bin", "--cache-dir", cache_path };
    var result = try command_runner.run(allocator, .{
        .argv = argv,
        .cwd = context.workspace.root,
        .timeout_ms = timeout_ms,
        .max_stdout_bytes = max_command_output,
        .max_stderr_bytes = max_command_output,
        .provenance = probe_provenance,
    });
    defer result.deinit(allocator);

    var measurement = try measurementFromCompileLog(allocator, declaration, target, result.stderr);
    try measurement.object.put(allocator, "probe_path", try ownedString(allocator, path));
    try measurement.object.put(allocator, "command", try commandResultValue(allocator, argv, context.workspace.root, timeout_ms, max_command_output, max_command_output, result));
    if (stringField(measurement.object, "status")) |status| {
        if (std.mem.eql(u8, status, "measured") or std.mem.eql(u8, status, "partial")) {
            try measurement.object.put(allocator, "evidence_basis", .{ .string = "zig build-obj -fno-emit-bin compile-log @sizeOf/@alignOf/@offsetOf/@bitOffsetOf evidence" });
        }
    }
    return measurement;
}

/// Builds a self-contained probe source: the copied declaration followed by
/// `comptime` blocks that `@compileLog` @sizeOf/@alignOf and, for structs,
/// per-field @offsetOf/@bitOffsetOf. Each log has a block of its own, so one
/// that fails to compile costs that value only and the compiler still reports
/// the rest. No project imports and no build.zig, so the compiler only
/// evaluates the declaration itself. Returns an allocator-owned buffer.
pub fn buildProbeSource(allocator: std.mem.Allocator, declaration: LayoutDeclaration) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "//! Generated by zigars ABI/layout probe. Standalone: no project imports and no build.zig execution.\n");
    try out.appendSlice(allocator, declaration.source);
    if (!std.mem.endsWith(u8, std.mem.trim(u8, declaration.source, " \t\r\n"), ";")) try out.append(allocator, ';');
    try out.append(allocator, '\n');
    try appendCompileLog(allocator, &out, declaration.name, "size", "@sizeOf");
    try appendCompileLog(allocator, &out, declaration.name, "align", "@alignOf");
    if (std.mem.endsWith(u8, declaration.kind, "struct")) {
        for (declaration.fields) |field| {
            try appendFieldCompileLog(allocator, &out, declaration.name, field, "offset", "@offsetOf");
            try appendFieldCompileLog(allocator, &out, declaration.name, field, "bit_offset", "@bitOffsetOf");
        }
    }
    return out.toOwnedSlice(allocator);
}

fn appendCompileLog(allocator: std.mem.Allocator, out: *std.ArrayList(u8), name: []const u8, metric: []const u8, builtin: []const u8) !void {
    const block = try std.fmt.allocPrint(allocator, "comptime {{\n    @compileLog(\"zigars:decl:{s}:{s}\", {s}({s}));\n}}\n", .{ name, metric, builtin, name });
    defer allocator.free(block);
    try out.appendSlice(allocator, block);
}

fn appendFieldCompileLog(allocator: std.mem.Allocator, out: *std.ArrayList(u8), name: []const u8, field: []const u8, metric: []const u8, builtin: []const u8) !void {
    const block = try std.fmt.allocPrint(allocator, "comptime {{\n    @compileLog(\"zigars:decl:{s}:field:{s}:{s}\", {s}({s}, \"{s}\"));\n}}\n", .{ name, field, metric, builtin, name, field });
    defer allocator.free(block);
    try out.appendSlice(allocator, block);
}

/// Turns the compiler's log output for one probe into a measurement.
///
/// `status` is `measured` only when size, alignment, and the offset and bit
/// offset of every field of the struct were logged and no member was skipped.
/// With size and alignment but an incomplete field list it is `partial`, at
/// medium confidence, with the gaps named in `unmeasured_fields` and
/// `skipped_fields`. Without size or alignment it is `unsupported`.
fn measurementFromCompileLog(
    allocator: std.mem.Allocator,
    declaration: LayoutDeclaration,
    target: []const u8,
    stderr: []const u8,
) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "declaration", try declarationValue(allocator, declaration));
    try obj.put(allocator, "target", try ownedString(allocator, target));
    try obj.put(allocator, "imports_project_modules", .{ .bool = false });
    try obj.put(allocator, "executes_build_zig", .{ .bool = false });
    try obj.put(allocator, "executes_target_binary", .{ .bool = false });
    try obj.put(allocator, "stdout_basis", .{ .string = "none" });

    const size = parseMetric(stderr, declaration.name, "size");
    const alignment = parseMetric(stderr, declaration.name, "align");
    if (size == null or alignment == null) {
        try obj.put(allocator, "status", .{ .string = "unsupported" });
        try obj.put(allocator, "reason", .{ .string = "compiler output did not contain parseable zigars layout compile logs" });
        try obj.put(allocator, "stderr_excerpt", try ownedString(allocator, bounded(stderr, 2048)));
        return .{ .object = obj };
    }

    var unmeasured = std.json.Array.init(allocator);
    const fields = try fieldsMeasurementValue(allocator, stderr, declaration, &unmeasured);
    const complete = unmeasured.items.len == 0 and declaration.skipped_fields.len == 0;
    try obj.put(allocator, "status", .{ .string = if (complete) "measured" else "partial" });
    try obj.put(allocator, "size", .{ .integer = @intCast(size.?) });
    try obj.put(allocator, "alignment", .{ .integer = @intCast(alignment.?) });
    try obj.put(allocator, "fields", fields);
    try obj.put(allocator, "unmeasured_fields", .{ .array = unmeasured });
    try obj.put(allocator, "skipped_fields", try skippedFieldsValue(allocator, declaration.skipped_fields));
    try obj.put(allocator, "confidence", .{ .string = if (complete) "high" else "medium" });
    if (!complete) {
        try obj.put(allocator, "reason", .{ .string = "size and alignment were measured, but the field list is incomplete: unmeasured_fields have no offset from the compiler and skipped_fields were not probed" });
    }
    try obj.put(allocator, "limitations", try stringArrayValue(allocator, &.{
        "Measurements come from generated standalone probes and do not prove declarations that require project imports.",
        "Compile-log probes intentionally make the compiler return a non-zero exit status after emitting measurement evidence.",
    }));
    return .{ .object = obj };
}

/// One entry per probed field with its offset and bit offset, null where the
/// compiler logged no value. The name of every field with a null is appended
/// to `unmeasured`.
fn fieldsMeasurementValue(
    allocator: std.mem.Allocator,
    stderr: []const u8,
    declaration: LayoutDeclaration,
    unmeasured: *std.json.Array,
) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var fields = std.json.Array.init(allocator);
    if (!std.mem.endsWith(u8, declaration.kind, "struct")) return .{ .array = fields };
    for (declaration.fields) |field| {
        var item = std.json.ObjectMap.empty;
        try item.put(allocator, "name", try ownedString(allocator, field));
        const offset = parseFieldMetric(stderr, declaration.name, field, "offset");
        const bit_offset = parseFieldMetric(stderr, declaration.name, field, "bit_offset");
        try item.put(allocator, "offset", if (offset) |value| .{ .integer = @intCast(value) } else .null);
        try item.put(allocator, "bit_offset", if (bit_offset) |value| .{ .integer = @intCast(value) } else .null);
        if (offset == null or bit_offset == null) try unmeasured.append(try ownedString(allocator, field));
        try fields.append(.{ .object = item });
    }
    return .{ .array = fields };
}

fn skippedFieldsValue(allocator: std.mem.Allocator, skipped_fields: []const SkippedField) !std.json.Value {
    var array = std.json.Array.init(allocator);
    for (skipped_fields) |skipped| {
        var item = std.json.ObjectMap.empty;
        try item.put(allocator, "name", try ownedString(allocator, skipped.name));
        try item.put(allocator, "reason", .{ .string = skipped.reason });
        try array.append(.{ .object = item });
    }
    return .{ .array = array };
}

/// Cross-target comparison of the measurements of each declaration.
const LayoutComparison = struct {
    /// Pairs whose size, alignment, or a field's offset or bit offset differ.
    changed: std.json.Array,
    /// Pairs measured completely on both targets with every value equal.
    unchanged: std.json.Array,
    /// Pairs with equal size and alignment where a field offset is missing on
    /// either target: nothing differs, but equality is not established.
    uncompared: std.json.Array,
};

/// What a comparison needs from one measurement. Slices borrow from it.
const MeasuredLayout = struct {
    name: []const u8,
    file: []const u8,
    line: i64,
    target: []const u8,
    size: i64,
    alignment: i64,
    fields: []const std.json.Value,
    /// Status `measured`: every field has both offsets and none was skipped.
    complete: bool,

    /// Null for anything without a size and an alignment.
    fn from(measurement: std.json.Value) ?MeasuredLayout {
        if (measurement != .object) return null;
        const declaration = measurement.object.get("declaration") orelse return null;
        if (declaration != .object) return null;
        const fields: []const std.json.Value = if (measurement.object.get("fields")) |value| switch (value) {
            .array => |array| array.items,
            else => &.{},
        } else &.{};
        return .{
            .name = stringField(declaration.object, "name") orelse return null,
            .file = stringField(declaration.object, "file") orelse "",
            .line = integerField(declaration.object, "line") orelse 0,
            .target = stringField(measurement.object, "target") orelse return null,
            .size = integerField(measurement.object, "size") orelse return null,
            .alignment = integerField(measurement.object, "alignment") orelse return null,
            .fields = fields,
            .complete = std.mem.eql(u8, stringField(measurement.object, "status") orelse "", "measured"),
        };
    }

    /// Two declarations may share a name in different files; only measurements
    /// of the same one are comparable.
    fn sameDeclaration(self: MeasuredLayout, other: MeasuredLayout) bool {
        return self.line == other.line and std.mem.eql(u8, self.name, other.name) and std.mem.eql(u8, self.file, other.file);
    }
};

/// Compares every pair of measurements of one declaration on two targets:
/// size, alignment, and the offset and bit offset of each field. A struct that
/// keeps its size while a field moves is a changed layout.
fn compareLayouts(allocator: std.mem.Allocator, measurements: []const std.json.Value) !LayoutComparison {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var comparison: LayoutComparison = .{
        .changed = std.json.Array.init(allocator),
        .unchanged = std.json.Array.init(allocator),
        .uncompared = std.json.Array.init(allocator),
    };
    for (measurements, 0..) |measurement, index| {
        const left = MeasuredLayout.from(measurement) orelse continue;
        for (measurements[index + 1 ..]) |other| {
            const right = MeasuredLayout.from(other) orelse continue;
            if (!left.sameDeclaration(right) or std.mem.eql(u8, left.target, right.target)) continue;

            var fields_complete = left.complete and right.complete;
            const field_differences = try fieldDifferences(allocator, left.fields, right.fields, &fields_complete);
            const size_differs = left.size != right.size;
            const alignment_differs = left.alignment != right.alignment;
            const fields_differ = field_differences.items.len > 0;

            var item = std.json.ObjectMap.empty;
            try item.put(allocator, "declaration", try ownedString(allocator, left.name));
            try item.put(allocator, "left_target", try ownedString(allocator, left.target));
            try item.put(allocator, "right_target", try ownedString(allocator, right.target));
            try item.put(allocator, "left_size", .{ .integer = left.size });
            try item.put(allocator, "right_size", .{ .integer = right.size });
            try item.put(allocator, "left_alignment", .{ .integer = left.alignment });
            try item.put(allocator, "right_alignment", .{ .integer = right.alignment });
            try item.put(allocator, "basis", .{ .string = "compiler-backed standalone target measurements of size, alignment, and field offsets" });
            if (size_differs or alignment_differs or fields_differ) {
                var differs_in = std.json.Array.init(allocator);
                if (size_differs) try differs_in.append(.{ .string = "size" });
                if (alignment_differs) try differs_in.append(.{ .string = "alignment" });
                if (fields_differ) try differs_in.append(.{ .string = "field_offsets" });
                try item.put(allocator, "differs_in", .{ .array = differs_in });
                try item.put(allocator, "field_differences", .{ .array = field_differences });
                try comparison.changed.append(.{ .object = item });
            } else if (!fields_complete) {
                try item.put(allocator, "reason", .{ .string = "size and alignment match, but not every field offset was measured on both targets, so the layouts are not known to be equal" });
                try comparison.uncompared.append(.{ .object = item });
            } else {
                try item.put(allocator, "fields_compared", .{ .integer = @intCast(left.fields.len) });
                try comparison.unchanged.append(.{ .object = item });
            }
        }
    }
    return comparison;
}

/// The fields whose offset or bit offset differs between two measurements of
/// one declaration, each with both sides' values. `complete` is cleared when a
/// value is missing on either side, so that "no difference found" is not read
/// as "equal".
fn fieldDifferences(allocator: std.mem.Allocator, left: []const std.json.Value, right: []const std.json.Value, complete: *bool) !std.json.Array {
    var out = std.json.Array.init(allocator);
    if (left.len != right.len) complete.* = false;
    for (left) |left_field| {
        if (left_field != .object) continue;
        const name = stringField(left_field.object, "name") orelse continue;
        const right_field = findField(right, name) orelse {
            complete.* = false;
            continue;
        };
        const left_offset = integerField(left_field.object, "offset");
        const right_offset = integerField(right_field, "offset");
        const left_bit_offset = integerField(left_field.object, "bit_offset");
        const right_bit_offset = integerField(right_field, "bit_offset");
        if (left_offset == null or right_offset == null or left_bit_offset == null or right_bit_offset == null) complete.* = false;
        if (!bothDiffer(left_offset, right_offset) and !bothDiffer(left_bit_offset, right_bit_offset)) continue;

        var item = std.json.ObjectMap.empty;
        try item.put(allocator, "name", try ownedString(allocator, name));
        try item.put(allocator, "left_offset", optionalInteger(left_offset));
        try item.put(allocator, "right_offset", optionalInteger(right_offset));
        try item.put(allocator, "left_bit_offset", optionalInteger(left_bit_offset));
        try item.put(allocator, "right_bit_offset", optionalInteger(right_bit_offset));
        try out.append(.{ .object = item });
    }
    return out;
}

fn findField(fields: []const std.json.Value, name: []const u8) ?std.json.ObjectMap {
    for (fields) |field| {
        if (field != .object) continue;
        const field_name = stringField(field.object, "name") orelse continue;
        if (std.mem.eql(u8, field_name, name)) return field.object;
    }
    return null;
}

/// True when both values are known and unequal.
fn bothDiffer(left: ?i64, right: ?i64) bool {
    return left != null and right != null and left.? != right.?;
}

fn optionalInteger(value: ?i64) std.json.Value {
    return if (value) |integer| .{ .integer = integer } else .null;
}

fn stringField(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return if (value == .string) value.string else null;
}

fn integerField(object: std.json.ObjectMap, key: []const u8) ?i64 {
    const value = object.get(key) orelse return null;
    return if (value == .integer) value.integer else null;
}

fn parseMetric(stderr: []const u8, name: []const u8, metric: []const u8) ?u64 {
    var label_buf: [160]u8 = undefined;
    const label = std.fmt.bufPrint(&label_buf, "zigars:decl:{s}:{s}", .{ name, metric }) catch return null;
    return parseCompileLogValue(stderr, label);
}

fn parseFieldMetric(stderr: []const u8, name: []const u8, field: []const u8, metric: []const u8) ?u64 {
    var label_buf: [220]u8 = undefined;
    const label = std.fmt.bufPrint(&label_buf, "zigars:decl:{s}:field:{s}:{s}", .{ name, field, metric }) catch return null;
    return parseCompileLogValue(stderr, label);
}

pub fn parseCompileLogValue(stderr: []const u8, label: []const u8) ?u64 {
    // Normalize input here so downstream paths can rely on validated shape.
    var lines = std.mem.splitScalar(u8, stderr, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, label) == null) continue;
        const marker = "@as(comptime_int, ";
        const start = std.mem.indexOf(u8, line, marker) orelse continue;
        const rest = line[start + marker.len ..];
        const end = std.mem.indexOfScalar(u8, rest, ')') orelse continue;
        return std.fmt.parseUnsigned(u64, std.mem.trim(u8, rest[0..end], " \t\r"), 10) catch null;
    }
    return null;
}

fn unsupportedReason(declaration: LayoutDeclaration, allow_project_comptime: bool) ?[]const u8 {
    if (std.mem.indexOf(u8, declaration.source, "@import(") != null) return "standalone probe refused because declaration source contains @import";
    if (std.mem.indexOf(u8, declaration.source, "usingnamespace") != null) return "standalone probe refused because declaration source contains usingnamespace";
    if (std.mem.indexOf(u8, declaration.source, "@embedFile(") != null) return "standalone probe refused because declaration source contains @embedFile workspace-boundary risk";
    if (!allow_project_comptime and std.mem.indexOf(u8, declaration.source, "comptime") != null) return "standalone probe refused because declaration source contains comptime logic; set allow_project_comptime=true only after reviewing arbitrary comptime risk";
    return null;
}

fn unsupportedValue(allocator: std.mem.Allocator, declaration: LayoutDeclaration, reason: []const u8, allow_project_comptime: bool) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "declaration", try declarationValue(allocator, declaration));
    try obj.put(allocator, "status", .{ .string = "unsupported" });
    try obj.put(allocator, "reason", .{ .string = reason });
    try obj.put(allocator, "imports_project_modules", .{ .bool = false });
    try obj.put(allocator, "executes_build_zig", .{ .bool = false });
    try obj.put(allocator, "executes_target_binary", .{ .bool = false });
    try obj.put(allocator, "allow_project_comptime", .{ .bool = allow_project_comptime });
    return .{ .object = obj };
}

fn commandFailureValue(allocator: std.mem.Allocator, declaration: LayoutDeclaration, target: []const u8, err: ports.PortError) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "declaration", try declarationValue(allocator, declaration));
    try obj.put(allocator, "target", try ownedString(allocator, target));
    try obj.put(allocator, "status", .{ .string = "command_error" });
    try obj.put(allocator, "error", .{ .string = @errorName(err) });
    try obj.put(allocator, "resolution", .{ .string = "Verify the configured Zig executable and workspace cache path, then retry with a smaller target/declaration set if needed." });
    return .{ .object = obj };
}

fn declarationValue(allocator: std.mem.Allocator, declaration: LayoutDeclaration) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "file", try ownedString(allocator, declaration.file));
    try obj.put(allocator, "line", .{ .integer = @intCast(declaration.line) });
    try obj.put(allocator, "name", try ownedString(allocator, declaration.name));
    try obj.put(allocator, "kind", .{ .string = declaration.kind });
    return .{ .object = obj };
}

fn commandResultValue(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    cwd: []const u8,
    timeout_ms: u64,
    max_stdout_bytes: usize,
    max_stderr_bytes: usize,
    result: ports.CommandResult,
) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "argv", try dynamicStringArrayValue(allocator, argv));
    try obj.put(allocator, "cwd", try ownedString(allocator, cwd));
    try obj.put(allocator, "timeout_ms", .{ .integer = @intCast(timeout_ms) });
    try obj.put(allocator, "max_stdout_bytes", .{ .integer = @intCast(max_stdout_bytes) });
    try obj.put(allocator, "max_stderr_bytes", .{ .integer = @intCast(max_stderr_bytes) });
    try obj.put(allocator, "term", .{ .string = result.effectiveTerm().name() });
    if (result.effectiveTerm().exitCode()) |exit_code| try obj.put(allocator, "exit_code", .{ .integer = exit_code });
    try obj.put(allocator, "duration_ms", .{ .integer = @intCast(result.duration_ms) });
    try obj.put(allocator, "timed_out", .{ .bool = result.timed_out });
    try obj.put(allocator, "stdout_truncated", .{ .bool = result.stdout_truncated });
    try obj.put(allocator, "stderr_truncated", .{ .bool = result.stderr_truncated });
    return .{ .object = obj };
}

fn executionRiskValue(allocator: std.mem.Allocator, allow_project_comptime: bool) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "executes_backend", .{ .bool = true });
    try obj.put(allocator, "imports_project_modules", .{ .bool = false });
    try obj.put(allocator, "executes_build_zig", .{ .bool = false });
    try obj.put(allocator, "executes_target_binary", .{ .bool = false });
    try obj.put(allocator, "allow_project_comptime", .{ .bool = allow_project_comptime });
    try obj.put(allocator, "project_comptime_risk", .{ .string = if (allow_project_comptime) "opt-in: compiler may evaluate comptime code copied into the standalone declaration probe" else "default: declarations containing explicit comptime logic are skipped" });
    return .{ .object = obj };
}

fn parseTargets(allocator: std.mem.Allocator, raw: []const u8) !TargetList {
    // Normalize input here so downstream paths can rely on validated shape.
    var values: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (values.items) |value| allocator.free(value);
        values.deinit(allocator);
    }
    var parts = std.mem.tokenizeAny(u8, raw, ", \t\r\n");
    while (parts.next()) |part| {
        if (values.items.len >= max_targets) break;
        if (!validTargetToken(part)) continue;
        try values.append(allocator, try allocator.dupe(u8, part));
    }
    if (values.items.len == 0) try values.append(allocator, try allocator.dupe(u8, default_memory_targets));
    return .{ .values = try values.toOwnedSlice(allocator) };
}

fn validTargetToken(target: []const u8) bool {
    if (target.len == 0 or target.len > 96) return false;
    for (target) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-' or ch == '.') continue;
        return false;
    }
    return true;
}

fn probePath(allocator: std.mem.Allocator, declaration: LayoutDeclaration, target: []const u8, probe_source: []const u8) ![]u8 {
    // Normalize and constrain path handling here before any downstream filesystem action.
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(declaration.file);
    hasher.update(declaration.name);
    hasher.update(target);
    hasher.update(probe_source);
    const digest = hasher.final();
    const safe_name = try sanitizePathToken(allocator, declaration.name);
    defer allocator.free(safe_name);
    const safe_target = try sanitizePathToken(allocator, target);
    defer allocator.free(safe_target);
    return std.fmt.allocPrint(allocator, ".zigars-cache/abi-layout/{x}-{s}-{s}.zig", .{ digest, safe_name, safe_target });
}

fn sanitizePathToken(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    var out = try allocator.alloc(u8, value.len);
    for (value, 0..) |ch, index| {
        out[index] = if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-') ch else '_';
    }
    return out;
}

/// Settles where the compiler may write its cache: returns the absolute,
/// canonical path of `relative` (the directory `cacheDir` names), creating it
/// when it is missing. Returned slice is allocator-owned.
///
/// The compiler follows whatever is at the path it is given, so the path is
/// resolved through the workspace sandbox first. A symlink in it that leaves
/// the workspace, or that cannot be resolved, fails there; one that lands
/// inside the workspace but outside the zigars cache is refused here, before
/// anything is created. The compiler then receives the resolved location and
/// never the relative name.
fn prepareCacheDir(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, relative: []const u8) ports.PortError![]u8 {
    const resolved = try context.workspace_store.resolve(allocator, .{
        .path = relative,
        .for_output = true,
        .provenance = probe_provenance,
    });
    defer resolved.deinit(allocator);
    const cache_root = context.workspace.cache_root;
    if (cache_root.len > 0 and artifact_paths.workspaceRelative(cache_root, resolved.path) == null) return error.PathOutsideWorkspace;
    _ = try context.workspace_store.ensureDir(.{ .path = relative, .provenance = probe_provenance });
    return allocator.dupe(u8, resolved.path);
}

/// Workspace-relative name of the compiler cache directory for layout probes,
/// below the configured cache root. `prepareCacheDir` turns it into the path
/// the compiler is given.
fn cacheDir(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext) ![]u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (context.workspace.cache_root.len == 0) return allocator.dupe(u8, ".zigars-cache/abi-layout/cache");
    if (context.workspace.root.len > 0 and std.mem.startsWith(u8, context.workspace.cache_root, context.workspace.root)) {
        var relative = context.workspace.cache_root[context.workspace.root.len..];
        relative = std.mem.trimStart(u8, relative, "/\\");
        if (relative.len > 0) {
            // Workspace-relative names use `/` on every host, like
            // `probePath`, so the result and the sandbox request agree.
            const joined = try std.fmt.allocPrint(allocator, "{s}/abi-layout/cache", .{relative});
            if (std.fs.path.sep == '\\') std.mem.replaceScalar(u8, joined, '\\', '/');
            return joined;
        }
    }
    return allocator.dupe(u8, ".zigars-cache/abi-layout/cache");
}

/// True when `zig version` reports a release in the supported window. The
/// compile-log probe output (`@as(comptime_int, N)`) is identical on Zig 0.16
/// and 0.17, so any supported major.minor release can measure layouts.
pub fn layoutProbeVersionSupported(version: ?[]const u8) bool {
    const minor = parser_toolchain.parseMajorMinor(version orelse return false) orelse return false;
    return parser_toolchain.inSupportedWindow(minor);
}

fn versionStringFromValue(value: std.json.Value) ?[]const u8 {
    if (value != .object) return null;
    const version = value.object.get("version") orelse return null;
    if (version != .string) return null;
    return version.string;
}

fn extractDeclarationSource(bytes: []const u8, start: usize) ?[]const u8 {
    // Start from the first body brace so signatures with nested type expressions still resolve.
    const first_brace = std.mem.indexOfScalarPos(u8, bytes, start, '{') orelse return null;
    var depth: usize = 0;
    var index = first_brace;
    while (index < bytes.len) : (index += 1) {
        switch (bytes[index]) {
            '{' => depth += 1,
            '}' => {
                if (depth == 0) return null;
                depth -= 1;
                if (depth == 0) {
                    // Probe generation expects a semicolon-terminated declaration slice.
                    const semi = std.mem.indexOfScalarPos(u8, bytes, index, ';') orelse return null;
                    return bytes[start .. semi + 1];
                }
            },
            else => {},
        }
    }
    return null;
}

/// The members of one struct body, as `scanStructMembers` sorts them.
const StructMembers = struct {
    fields: []const []const u8,
    skipped: []const SkippedField,

    fn deinit(self: StructMembers, allocator: std.mem.Allocator) void {
        for (self.fields) |field| allocator.free(field);
        allocator.free(self.fields);
        for (self.skipped) |skipped| allocator.free(skipped.name);
        allocator.free(self.skipped);
    }
};

const MemberList = struct {
    allocator: std.mem.Allocator,
    fields: std.ArrayList([]const u8) = .empty,
    skipped: std.ArrayList(SkippedField) = .empty,

    fn deinit(self: *MemberList) void {
        for (self.fields.items) |field| self.allocator.free(field);
        self.fields.deinit(self.allocator);
        for (self.skipped.items) |skipped| self.allocator.free(skipped.name);
        self.skipped.deinit(self.allocator);
    }

    fn addField(self: *MemberList, name: []const u8) !void {
        const owned = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned);
        try self.fields.append(self.allocator, owned);
    }

    fn skip(self: *MemberList, text: []const u8, reason: []const u8) !void {
        const owned = try self.allocator.dupe(u8, bounded(text, 96));
        errdefer self.allocator.free(owned);
        try self.skipped.append(self.allocator, .{ .name = owned, .reason = reason });
    }

    fn finish(self: *MemberList) !StructMembers {
        const fields = try self.fields.toOwnedSlice(self.allocator);
        errdefer {
            for (fields) |field| self.allocator.free(field);
            self.allocator.free(fields);
        }
        return .{ .fields = fields, .skipped = try self.skipped.toOwnedSlice(self.allocator) };
    }
};

const skipped_unnamed = "not a named field (a tuple element, or syntax the probe does not read)";
const skipped_comptime = "comptime field: it has no runtime offset";
const skipped_quoted = "quoted field name: the probe measures plain identifiers only";

/// Lists the members of the struct body in `declaration` (the source of one
/// `const Name = struct { ... };`): the fields to probe, and the members left
/// out with the reason. Returns empty lists unless `include_fields` is set.
///
/// The body is read as Zig tokens, not as lines, and only its own members
/// count: whatever sits inside nested braces, parentheses, or brackets belongs
/// to something else. So `struct { a: u8, b: u32 }` on one line has two
/// fields, and the fields of a nested `inner: struct { ... }` are not fields
/// of this struct. Declarations in the body (`const`, `var`, `fn`, `test`,
/// `comptime` blocks) are not fields. The scan is a single loop over the
/// tokens, so nesting depth costs no stack.
fn scanStructMembers(allocator: std.mem.Allocator, declaration: []const u8, include_fields: bool) !StructMembers {
    var members: MemberList = .{ .allocator = allocator };
    errdefer members.deinit();
    if (!include_fields) return members.finish();

    const source = try allocator.dupeSentinel(u8, declaration, 0);
    defer allocator.free(source);
    var tokenizer = std.zig.Tokenizer.init(source);
    // The body opens at the first brace: `extern struct {`, `packed struct(u32) {`.
    while (true) {
        switch (tokenizer.next().tag) {
            .l_brace => break,
            .eof => return members.finish(),
            else => {},
        }
    }

    // What the scan is inside of, at the body's own nesting level.
    const State = enum {
        /// Between members: the next token says what the member is.
        member_start,
        /// A field; ends at the next comma.
        field,
        /// A `const` or `var`; ends at the next semicolon.
        declaration,
        /// A `fn`; ends at a semicolon or after its body.
        function,
        /// A `test` or `comptime` block; ends with the block.
        block,
    };
    var state: State = .member_start;
    var depth: usize = 0;
    var lookahead: ?std.zig.Token = null;
    while (true) {
        const token = lookahead orelse tokenizer.next();
        lookahead = null;
        const text = source[token.loc.start..token.loc.end];
        switch (token.tag) {
            .eof => break,
            .l_brace, .l_paren, .l_bracket => {
                if (depth == 0 and state == .member_start) {
                    // No name in front of it: a tuple element such as `[4]u8`.
                    try members.skip(text, skipped_unnamed);
                    state = .field;
                }
                depth += 1;
                continue;
            },
            .r_brace, .r_paren, .r_bracket => {
                if (depth == 0) break; // The end of the body.
                depth -= 1;
                if (depth != 0 or token.tag != .r_brace) continue;
                switch (state) {
                    .block => state = .member_start,
                    .function => {
                        // This brace closed the function body unless the
                        // prototype goes on: `error{A}!void {`, or a struct
                        // return type in front of the body.
                        const next = tokenizer.next();
                        lookahead = next;
                        if (startsMember(next.tag)) state = .member_start;
                    },
                    .member_start, .field, .declaration => {},
                }
                continue;
            },
            else => {},
        }
        if (depth != 0) continue;
        switch (state) {
            .field => if (token.tag == .comma) {
                state = .member_start;
            },
            .declaration, .function => if (token.tag == .semicolon) {
                state = .member_start;
            },
            .block => {},
            .member_start => switch (token.tag) {
                .doc_comment, .container_doc_comment, .comma, .semicolon => {},
                // Modifiers; the keyword after them says what is declared.
                .keyword_pub, .keyword_export, .keyword_extern, .keyword_inline, .keyword_noinline, .keyword_threadlocal, .string_literal => {},
                .keyword_const, .keyword_var => state = .declaration,
                .keyword_fn => state = .function,
                .keyword_test => state = .block,
                .keyword_comptime => {
                    const next = tokenizer.next();
                    if (next.tag == .identifier) {
                        try members.skip(source[next.loc.start..next.loc.end], skipped_comptime);
                        state = .field;
                    } else {
                        lookahead = next;
                        if (next.tag == .l_brace) {
                            state = .block;
                        } else {
                            try members.skip(text, skipped_unnamed);
                            state = .field;
                        }
                    }
                },
                .identifier => {
                    const next = tokenizer.next();
                    lookahead = next;
                    if (next.tag != .colon) {
                        try members.skip(text, skipped_unnamed);
                    } else if (validIdentifier(text)) {
                        try members.addField(text);
                    } else {
                        try members.skip(text, skipped_quoted);
                    }
                    state = .field;
                },
                else => {
                    try members.skip(text, skipped_unnamed);
                    state = .field;
                },
            },
        }
    }
    return members.finish();
}

/// True for a token that can follow a complete member of a container body:
/// the start of the next member, or the end of the body.
fn startsMember(tag: std.zig.Token.Tag) bool {
    return switch (tag) {
        .r_brace,
        .eof,
        .identifier,
        .doc_comment,
        .container_doc_comment,
        .keyword_pub,
        .keyword_export,
        .keyword_extern,
        .keyword_inline,
        .keyword_noinline,
        .keyword_threadlocal,
        .keyword_const,
        .keyword_var,
        .keyword_fn,
        .keyword_test,
        .keyword_comptime,
        => true,
        else => false,
    };
}

fn declarationName(line: []const u8) ?[]const u8 {
    const const_pos = std.mem.indexOf(u8, line, "const ") orelse return null;
    const after_const = line[const_pos + "const ".len ..];
    const equals = std.mem.indexOfScalar(u8, after_const, '=') orelse return null;
    const name = std.mem.trim(u8, after_const[0..equals], " \t\r");
    if (!validIdentifier(name)) return null;
    return name;
}

fn validIdentifier(value: []const u8) bool {
    if (value.len == 0) return false;
    if (!(std.ascii.isAlphabetic(value[0]) or value[0] == '_')) return false;
    for (value[1..]) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '_') continue;
        return false;
    }
    return true;
}

fn sanitizeCodeLine(allocator: std.mem.Allocator, line: []const u8) ![]u8 {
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

fn layoutKind(line: []const u8) ?[]const u8 {
    if (std.mem.indexOf(u8, line, "extern struct") != null) return "extern_struct";
    if (std.mem.indexOf(u8, line, "packed struct") != null) return "packed_struct";
    if (std.mem.indexOf(u8, line, "extern union") != null) return "extern_union";
    if (std.mem.indexOf(u8, line, "packed union") != null) return "packed_union";
    if (std.mem.indexOf(u8, line, "extern enum") != null) return "extern_enum";
    if (std.mem.indexOf(u8, line, "packed enum") != null) return "packed_enum";
    if (std.mem.indexOf(u8, line, "struct") != null) return "struct";
    if (std.mem.indexOf(u8, line, "union") != null) return "union";
    if (std.mem.indexOf(u8, line, "enum") != null) return "enum";
    if (std.mem.indexOf(u8, line, "opaque") != null) return "opaque";
    return null;
}

fn abiLayoutKind(kind: []const u8) bool {
    return std.mem.startsWith(u8, kind, "extern") or std.mem.startsWith(u8, kind, "packed");
}

fn dynamicStringArrayValue(allocator: std.mem.Allocator, values: []const []const u8) !std.json.Value {
    var array = std.json.Array.init(allocator);
    for (values) |value| try array.append(try ownedString(allocator, value));
    return .{ .array = array };
}

fn stringArrayValue(allocator: std.mem.Allocator, values: []const []const u8) !std.json.Value {
    var array = std.json.Array.init(allocator);
    for (values) |value| try array.append(.{ .string = value });
    return .{ .array = array };
}

fn ownedString(allocator: std.mem.Allocator, value: []const u8) !std.json.Value {
    return .{ .string = try allocator.dupe(u8, value) };
}

fn bounded(value: []const u8, limit: usize) []const u8 {
    return value[0..@min(value.len, limit)];
}

test "compile-log parser extracts layout numbers" {
    const stderr =
        \\Compile Log Output:
        \\@as(*const [20:0]u8, "zigars:decl:Foo:size"), @as(comptime_int, 16)
        \\@as(*const [21:0]u8, "zigars:decl:Foo:align"), @as(comptime_int, 8)
    ;
    try std.testing.expectEqual(@as(?u64, 16), parseCompileLogValue(stderr, "zigars:decl:Foo:size"));
    try std.testing.expectEqual(@as(?u64, 8), parseCompileLogValue(stderr, "zigars:decl:Foo:align"));
}

test "declaration extraction captures fields and skips imports" {
    var declarations: std.ArrayList(LayoutDeclaration) = .empty;
    defer {
        for (declarations.items) |declaration| declaration.deinit(std.testing.allocator);
        declarations.deinit(std.testing.allocator);
    }
    try appendDeclarations(std.testing.allocator, &declarations, "src/layout.zig",
        \\pub const Header = extern struct {
        \\    tag: u8,
        \\    payload: u64,
        \\};
        \\pub const Imported = extern struct { dep: @import("dep.zig").T };
    , 10, true);
    try std.testing.expectEqual(@as(usize, 2), declarations.items.len);
    try std.testing.expectEqualStrings("Header", declarations.items[0].name);
    try std.testing.expectEqual(@as(usize, 2), declarations.items[0].fields.len);
    try std.testing.expect(unsupportedReason(declarations.items[1], false) != null);
}

test "probe source is standalone and records offset measurements" {
    const fields = try std.testing.allocator.alloc([]const u8, 2);
    fields[0] = try std.testing.allocator.dupe(u8, "tag");
    fields[1] = try std.testing.allocator.dupe(u8, "payload");
    const declaration = LayoutDeclaration{
        .file = try std.testing.allocator.dupe(u8, "src/layout.zig"),
        .line = 1,
        .name = try std.testing.allocator.dupe(u8, "Header"),
        .kind = "extern_struct",
        .source = try std.testing.allocator.dupe(u8,
            \\pub const Header = extern struct {
            \\    tag: u8,
            \\    payload: u64,
            \\};
        ),
        .fields = fields,
    };
    defer declaration.deinit(std.testing.allocator);
    const probe = try buildProbeSource(std.testing.allocator, declaration);
    defer std.testing.allocator.free(probe);
    try std.testing.expect(std.mem.indexOf(u8, probe, "@import(") == null);
    try std.testing.expect(std.mem.indexOf(u8, probe, "pub fn build") == null);
    try std.testing.expect(std.mem.indexOf(u8, probe, "@offsetOf(Header, \"payload\")") != null);
    try std.testing.expect(std.mem.indexOf(u8, probe, "@bitOffsetOf(Header, \"payload\")") != null);
}

test "layout probes run on every supported Zig release and refuse others" {
    try std.testing.expect(layoutProbeVersionSupported("0.17.1"));
    try std.testing.expect(layoutProbeVersionSupported("0.17.0"));
    try std.testing.expect(layoutProbeVersionSupported("0.16.0"));
    try std.testing.expect(layoutProbeVersionSupported("0.16.1-dev.5+abc"));
    try std.testing.expect(!layoutProbeVersionSupported("0.15.2"));
    try std.testing.expect(!layoutProbeVersionSupported("0.18.0"));
    try std.testing.expect(!layoutProbeVersionSupported("unknown"));
    try std.testing.expect(!layoutProbeVersionSupported(null));
}

const fakes = @import("../../../testing/fakes/root.zig");

/// Parses `source` into declarations owned by the testing allocator.
fn testDeclarations(source: []const u8, abi_only: bool) !DeclarationSet {
    var declarations: std.ArrayList(LayoutDeclaration) = .empty;
    errdefer {
        for (declarations.items) |declaration| declaration.deinit(std.testing.allocator);
        declarations.deinit(std.testing.allocator);
    }
    try appendDeclarations(std.testing.allocator, &declarations, "src/layout.zig", source, 16, abi_only);
    return .{ .declarations = try declarations.toOwnedSlice(std.testing.allocator) };
}

fn expectFieldNames(expected: []const []const u8, declaration: LayoutDeclaration) !void {
    try std.testing.expectEqual(expected.len, declaration.fields.len);
    for (expected, declaration.fields) |want, got| try std.testing.expectEqualStrings(want, got);
}

/// A field name and its byte offset.
const TestFieldOffset = struct { []const u8, u64 };

/// Compiler stderr for a probe of `name`: size, alignment, then the offset and
/// bit offset of each listed field, in the format `@compileLog` prints.
fn testCompileLog(allocator: std.mem.Allocator, name: []const u8, size: u64, alignment: u64, fields: []const TestFieldOffset) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.writeAll("Compile Log Output:\n");
    try out.writer.print("@as(*const [9:0]u8, \"zigars:decl:{s}:size\"), @as(comptime_int, {d})\n", .{ name, size });
    try out.writer.print("@as(*const [9:0]u8, \"zigars:decl:{s}:align\"), @as(comptime_int, {d})\n", .{ name, alignment });
    for (fields) |field| {
        try out.writer.print("@as(*const [9:0]u8, \"zigars:decl:{s}:field:{s}:offset\"), @as(comptime_int, {d})\n", .{ name, field[0], field[1] });
        try out.writer.print("@as(*const [9:0]u8, \"zigars:decl:{s}:field:{s}:bit_offset\"), @as(comptime_int, {d})\n", .{ name, field[0], field[1] * 8 });
    }
    return out.toOwnedSlice();
}

test "struct fields are read from the body's own members, on one line or many" {
    const set = try testDeclarations(
        \\pub const OneLine = extern struct { a: u8, b: u32, c: u16 };
        \\pub const WithNested = extern struct {
        \\    head: u8,
        \\    inner: extern struct {
        \\        p: u8,
        \\        q: u32,
        \\    },
        \\    tail: u16,
        \\};
        \\pub const WithMethod = extern struct {
        \\    pub const magic: u32 = 0x7a696721; // not a field: a: u8,
        \\    const Pair = struct { left: u8, right: u8 };
        \\    /// first: u8, is only a comment
        \\    first: u8 align(4) = 0,
        \\    second: [2]u16 = .{ 1, 2 },
        \\    third: ?*const fn (value: u8, other: u16) callconv(.c) void,
        \\
        \\    pub fn size(self: @This()) error{ Bad, Worse }!usize {
        \\        const local: u8 = self.first;
        \\        return local;
        \\    }
        \\    extern fn helper(value: u8) void;
        \\    test "inside" {
        \\        const scratch: u8 = 1;
        \\        _ = scratch;
        \\    }
        \\};
    , true);
    defer set.deinit(std.testing.allocator);
    const declarations = set.declarations;
    try std.testing.expectEqualStrings("OneLine", declarations[0].name);
    try expectFieldNames(&.{ "a", "b", "c" }, declarations[0]);
    try std.testing.expectEqualStrings("WithNested", declarations[1].name);
    try expectFieldNames(&.{ "head", "inner", "tail" }, declarations[1]);
    try std.testing.expectEqualStrings("WithMethod", declarations[2].name);
    try expectFieldNames(&.{ "first", "second", "third" }, declarations[2]);
    for (declarations[0..3]) |declaration| try std.testing.expectEqual(@as(usize, 0), declaration.skipped_fields.len);

    // Every field gets its own offset and bit-offset probe.
    const probe = try buildProbeSource(std.testing.allocator, declarations[0]);
    defer std.testing.allocator.free(probe);
    for ([_][]const u8{ "a", "b", "c" }) |field| {
        const offset_probe = try std.fmt.allocPrint(std.testing.allocator, "@offsetOf(OneLine, \"{s}\")", .{field});
        defer std.testing.allocator.free(offset_probe);
        try std.testing.expect(std.mem.indexOf(u8, probe, offset_probe) != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, probe, "\"p\"") == null);
}

test "struct members the probe cannot measure are listed as skipped" {
    const set = try testDeclarations(
        \\const Odd = struct {
        \\    plain: u8,
        \\    comptime version: u8 = 3,
        \\    @"quoted name": u16,
        \\    last: u32,
        \\};
        \\const Tuple = struct { u8, [4]u16, last: u32 };
    , false);
    defer set.deinit(std.testing.allocator);
    const odd = set.declarations[0];
    try expectFieldNames(&.{ "plain", "last" }, odd);
    try std.testing.expectEqual(@as(usize, 2), odd.skipped_fields.len);
    try std.testing.expectEqualStrings("version", odd.skipped_fields[0].name);
    try std.testing.expectEqualStrings(skipped_comptime, odd.skipped_fields[0].reason);
    try std.testing.expectEqualStrings("@\"quoted name\"", odd.skipped_fields[1].name);
    try std.testing.expectEqualStrings(skipped_quoted, odd.skipped_fields[1].reason);

    const tuple = set.declarations[1];
    try expectFieldNames(&.{"last"}, tuple);
    try std.testing.expectEqual(@as(usize, 2), tuple.skipped_fields.len);
    try std.testing.expectEqualStrings(skipped_unnamed, tuple.skipped_fields[0].reason);

    // A skipped member keeps the measurement from being reported as complete,
    // even when every probed field has its offsets.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const stderr = try testCompileLog(arena.allocator(), "Odd", 8, 4, &.{ .{ "plain", 0 }, .{ "last", 4 } });
    const measurement = try measurementFromCompileLog(arena.allocator(), odd, "x86_64-linux", stderr);
    try std.testing.expectEqualStrings("partial", measurement.object.get("status").?.string);
    try std.testing.expectEqualStrings("medium", measurement.object.get("confidence").?.string);
    try std.testing.expectEqual(@as(usize, 0), measurement.object.get("unmeasured_fields").?.array.items.len);
    const skipped = measurement.object.get("skipped_fields").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), skipped.len);
    try std.testing.expectEqualStrings("version", skipped[0].object.get("name").?.string);
}

test "a measurement with a field the compiler did not log is partial, not measured" {
    const set = try testDeclarations("pub const Header = extern struct { tag: u8, payload: u64 };\n", true);
    defer set.deinit(std.testing.allocator);
    const header = set.declarations[0];
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const full = try measurementFromCompileLog(allocator, header, "x86_64-linux", try testCompileLog(allocator, "Header", 16, 8, &.{ .{ "tag", 0 }, .{ "payload", 8 } }));
    try std.testing.expectEqualStrings("measured", full.object.get("status").?.string);
    try std.testing.expectEqualStrings("high", full.object.get("confidence").?.string);
    try std.testing.expectEqual(@as(usize, 0), full.object.get("unmeasured_fields").?.array.items.len);
    try std.testing.expect(full.object.get("reason") == null);

    const gap = try measurementFromCompileLog(allocator, header, "x86_64-linux", try testCompileLog(allocator, "Header", 16, 8, &.{.{ "tag", 0 }}));
    try std.testing.expectEqualStrings("partial", gap.object.get("status").?.string);
    try std.testing.expectEqualStrings("medium", gap.object.get("confidence").?.string);
    try std.testing.expectEqual(@as(i64, 16), gap.object.get("size").?.integer);
    const unmeasured = gap.object.get("unmeasured_fields").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), unmeasured.len);
    try std.testing.expectEqualStrings("payload", unmeasured[0].string);
    try std.testing.expect(gap.object.get("fields").?.array.items[1].object.get("offset").? == .null);
    try std.testing.expect(gap.object.get("reason") != null);

    try std.testing.expectEqualStrings("partial", probeStatus(.{ .label = "compiler_probe_executed", .measured = 0, .partial = 1, .unsupported = 0, .failed = 0 }));
    try std.testing.expectEqualStrings("partial", probeStatus(.{ .label = "compiler_probe_executed", .measured = 2, .partial = 1, .unsupported = 0, .failed = 0 }));
    try std.testing.expectEqualStrings("compiler_probe_executed", probeStatus(.{ .label = "compiler_probe_executed", .measured = 2, .partial = 0, .unsupported = 0, .failed = 0 }));
    try std.testing.expectEqualStrings("unsupported", probeStatus(.{ .label = "compiler_probe_executed", .measured = 0, .partial = 0, .unsupported = 1, .failed = 0 }));
}

test "layout comparison reports a field that moves while size and alignment stay equal" {
    const set = try testDeclarations(
        \\pub const Moved = extern struct {
        \\    x: u64 align(8),
        \\    a: u8,
        \\    b: u64,
        \\};
        \\pub const Same = extern struct { a: u8, b: u8 };
        \\pub const Gap = extern struct { a: u8, b: u8 };
    , true);
    defer set.deinit(std.testing.allocator);
    const moved = set.declarations[0];
    const same = set.declarations[1];
    const gap = set.declarations[2];
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const measurements = [_]std.json.Value{
        // The compiler's numbers for `Moved`: 24 bytes and 8-byte alignment on
        // both targets, with `b` at 16 on x86_64 and at 12 on x86.
        try measurementFromCompileLog(allocator, moved, "x86_64-linux", try testCompileLog(allocator, "Moved", 24, 8, &.{ .{ "x", 0 }, .{ "a", 8 }, .{ "b", 16 } })),
        try measurementFromCompileLog(allocator, moved, "x86-linux", try testCompileLog(allocator, "Moved", 24, 8, &.{ .{ "x", 0 }, .{ "a", 8 }, .{ "b", 12 } })),
        try measurementFromCompileLog(allocator, same, "x86_64-linux", try testCompileLog(allocator, "Same", 2, 1, &.{ .{ "a", 0 }, .{ "b", 1 } })),
        try measurementFromCompileLog(allocator, same, "x86-linux", try testCompileLog(allocator, "Same", 2, 1, &.{ .{ "a", 0 }, .{ "b", 1 } })),
        // `b` was not measured on one target: nothing differs, nothing is proven.
        try measurementFromCompileLog(allocator, gap, "x86_64-linux", try testCompileLog(allocator, "Gap", 2, 1, &.{ .{ "a", 0 }, .{ "b", 1 } })),
        try measurementFromCompileLog(allocator, gap, "x86-linux", try testCompileLog(allocator, "Gap", 2, 1, &.{.{ "a", 0 }})),
    };
    const comparison = try compareLayouts(allocator, &measurements);

    try std.testing.expectEqual(@as(usize, 1), comparison.changed.items.len);
    const changed = comparison.changed.items[0].object;
    try std.testing.expectEqualStrings("Moved", changed.get("declaration").?.string);
    try std.testing.expectEqualStrings("x86_64-linux", changed.get("left_target").?.string);
    try std.testing.expectEqualStrings("x86-linux", changed.get("right_target").?.string);
    try std.testing.expectEqual(@as(i64, 24), changed.get("left_size").?.integer);
    try std.testing.expectEqual(@as(i64, 24), changed.get("right_size").?.integer);
    const differs_in = changed.get("differs_in").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), differs_in.len);
    try std.testing.expectEqualStrings("field_offsets", differs_in[0].string);
    const field_differences = changed.get("field_differences").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), field_differences.len);
    const field = field_differences[0].object;
    try std.testing.expectEqualStrings("b", field.get("name").?.string);
    try std.testing.expectEqual(@as(i64, 16), field.get("left_offset").?.integer);
    try std.testing.expectEqual(@as(i64, 12), field.get("right_offset").?.integer);
    try std.testing.expectEqual(@as(i64, 128), field.get("left_bit_offset").?.integer);
    try std.testing.expectEqual(@as(i64, 96), field.get("right_bit_offset").?.integer);

    try std.testing.expectEqual(@as(usize, 1), comparison.unchanged.items.len);
    try std.testing.expectEqualStrings("Same", comparison.unchanged.items[0].object.get("declaration").?.string);
    try std.testing.expectEqual(@as(i64, 2), comparison.unchanged.items[0].object.get("fields_compared").?.integer);
    try std.testing.expectEqual(@as(usize, 1), comparison.uncompared.items.len);
    try std.testing.expectEqualStrings("Gap", comparison.uncompared.items[0].object.get("declaration").?.string);
}

test "layout probes hand the compiler absolute sandbox-resolved paths" {
    const set = try testDeclarations(
        \\pub const Moved = extern struct {
        \\    x: u64 align(8),
        \\    a: u8,
        \\    b: u64,
        \\};
    , true);
    defer set.deinit(std.testing.allocator);
    const moved = set.declarations[0];
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var fake_workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer fake_workspace.deinit();
    var fake_scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer fake_scanner.deinit();
    var fake_runner = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer fake_runner.deinit();

    const cache_relative = ".zigars-cache/abi-layout/cache";
    const cache_absolute = "/workspace/.zigars-cache/abi-layout/cache";
    try fake_workspace.expectResolve(.{ .path = cache_relative, .for_output = true, .provenance = probe_provenance }, cache_absolute);
    try fake_workspace.expectEnsureDir(.{ .path = cache_relative, .provenance = probe_provenance }, .{});
    try fake_runner.expectRun(.{ .argv = &.{ "zig", "version" }, .cwd = "/workspace", .timeout_ms = 5000, .max_stdout_bytes = 128, .max_stderr_bytes = 2048, .provenance = probe_provenance }, .{ .stdout = "0.17.1\n" });
    const targets = [_][]const u8{ "x86_64-linux", "x86-linux" };
    for (targets) |target| {
        try fake_runner.expectRun(.{ .argv = &.{ "zig", "build-exe", "--show-builtin", "-target", target }, .cwd = "/workspace", .timeout_ms = 5000, .max_stdout_bytes = target_metadata_output, .max_stderr_bytes = 2048, .provenance = probe_provenance }, .{ .stdout = "pub const zig_backend = .stage2_llvm;\n" });
    }
    const probe_source = try buildProbeSource(allocator, moved);
    for (targets, [_]u64{ 16, 12 }) |target, b_offset| {
        const relative = try probePath(allocator, moved, target, probe_source);
        const absolute = try std.fmt.allocPrint(allocator, "/workspace/{s}", .{relative});
        try fake_workspace.expectWrite(.{ .path = relative, .bytes = probe_source, .provenance = probe_provenance }, .{ .bytes_written = probe_source.len });
        try fake_workspace.expectResolve(.{ .path = relative, .for_output = true, .provenance = probe_provenance }, absolute);
        try fake_runner.expectRun(.{
            .argv = &.{ "zig", "build-obj", absolute, "-target", target, "-fno-emit-bin", "--cache-dir", cache_absolute },
            .cwd = "/workspace",
            .timeout_ms = 5000,
            .max_stdout_bytes = max_command_output,
            .max_stderr_bytes = max_command_output,
            .provenance = probe_provenance,
        }, .{ .exit_code = 1, .stderr = try testCompileLog(allocator, "Moved", 24, 8, &.{ .{ "x", 0 }, .{ "a", 8 }, .{ "b", b_offset } }) });
    }

    const context = app_context.StaticAnalysisContext{
        .workspace = .{ .root = "/workspace", .cache_root = "/workspace/.zigars-cache" },
        .workspace_store = fake_workspace.port(),
        .workspace_scanner = fake_scanner.port(),
        .command_runner = fake_runner.port(),
    };
    const evidence = try compilerEvidenceValue(allocator, context, set.declarations, .{
        .tool_name = "zig_abi_layout_diff",
        .targets = "x86_64-linux x86-linux",
        .timeout_ms = 5000,
        .compare_targets = true,
    });
    try fake_workspace.verify();
    try fake_runner.verify();

    // The relative names stay in the result; the compiler saw neither.
    try std.testing.expectEqualStrings(cache_relative, evidence.object.get("cache_dir").?.string);
    for (fake_runner.calls()) |call| {
        if (!std.mem.eql(u8, call.argv[1], "build-obj")) continue;
        try std.testing.expect(std.fs.path.isAbsolute(call.argv[2]));
        try std.testing.expect(std.mem.startsWith(u8, call.argv[2], "/workspace/.zigars-cache/abi-layout/"));
        try std.testing.expectEqualStrings(cache_absolute, call.argv[7]);
    }
    try std.testing.expectEqualStrings("compiler_probe_executed", evidence.object.get("backend_status").?.string);
    try std.testing.expectEqual(@as(i64, 2), evidence.object.get("measurement_count").?.integer);
    try std.testing.expectEqual(@as(i64, 0), evidence.object.get("partial_measurement_count").?.integer);
    // The run that used to end with `Moved` under unchanged_layouts.
    try std.testing.expectEqual(@as(usize, 0), evidence.object.get("unchanged_layouts").?.array.items.len);
    const differences = evidence.object.get("layout_differences").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), differences.len);
    try std.testing.expectEqualStrings("b", differences[0].object.get("field_differences").?.array.items[0].object.get("name").?.string);
}

test "layout probes run no command when the cache directory resolves outside the zigars cache" {
    const set = try testDeclarations("pub const Header = extern struct { tag: u8, payload: u64 };\n", true);
    defer set.deinit(std.testing.allocator);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const cache_relative = ".zigars-cache/abi-layout/cache";
    const request: ports.WorkspaceResolveRequest = .{ .path = cache_relative, .for_output = true, .provenance = probe_provenance };

    // Two ways the sandbox answers for a symlinked cache directory: the link
    // leaves the workspace (or dangles) and resolution fails, or it lands
    // elsewhere inside the workspace, here on the source tree.
    for ([_]?[]const u8{ null, "/workspace/src", "/workspace/.zigars-cache-other/abi-layout/cache", "/workspace/.zigars-cache" }) |landed| {
        var fake_workspace = fakes.FakeWorkspaceStore.init(std.testing.allocator);
        defer fake_workspace.deinit();
        var fake_scanner = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
        defer fake_scanner.deinit();
        var fake_runner = fakes.FakeCommandRunner.init(std.testing.allocator);
        defer fake_runner.deinit();
        if (landed) |path| {
            try fake_workspace.expectResolve(request, path);
        } else {
            try fake_workspace.expectResolveError(request, error.PathOutsideWorkspace);
        }

        const context = app_context.StaticAnalysisContext{
            .workspace = .{ .root = "/workspace", .cache_root = "/workspace/.zigars-cache" },
            .workspace_store = fake_workspace.port(),
            .workspace_scanner = fake_scanner.port(),
            .command_runner = fake_runner.port(),
        };
        const evidence = try compilerEvidenceValue(allocator, context, set.declarations, .{
            .tool_name = "zig_memory_layout",
            .timeout_ms = 5000,
        });
        try fake_workspace.verify();
        try std.testing.expectEqualStrings("cache_dir_rejected", evidence.object.get("backend_status").?.string);
        try std.testing.expectEqualStrings("PathOutsideWorkspace", evidence.object.get("error").?.string);
        try std.testing.expectEqual(@as(usize, 0), evidence.object.get("measurements").?.array.items.len);
        // No compiler ran, no directory was created, no probe was written.
        try std.testing.expectEqual(@as(usize, 0), fake_runner.calls().len);
        try std.testing.expectEqual(@as(usize, 0), fake_workspace.ensureDirCalls().len);
        try std.testing.expectEqual(@as(usize, 0), fake_workspace.writeCalls().len);
    }
}
