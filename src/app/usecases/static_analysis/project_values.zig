//! Project-level static-analysis value builders for dependencies, build health, and metadata.
const std = @import("std");
const shell_words = @import("../../../domain/shell_words.zig");

const app_context = @import("../../context.zig");
const ports = @import("../../ports.zig");
const support = @import("../usecase_support.zig");
const toolchain_awareness = @import("toolchain_awareness.zig");
const build_flags = @import("../../../domain/zig/build_flags.zig");
const test_output = @import("../../../domain/zig/test_output.zig");
const zon_dependencies = @import("../../../domain/zig/zon_dependencies.zig");
const zig_analysis = @import("../../../domain/zig/analysis.zig");
const workspace_scans = @import("workspace_scans.zig");

/// Default build read limit used when the caller omits an explicit value.
pub const default_build_read_limit: usize = 1024 * 1024;
/// Default source read limit used when the caller omits an explicit value.
pub const default_source_read_limit: usize = 512 * 1024;

// Compiler-output evidence extracted to project_values/compiler_insights.zig.
const compiler_insights = @import("project_values/compiler_insights.zig");
const ownedString = compiler_insights.ownedString;
pub const compilerErrorIndexValue = compiler_insights.compilerErrorIndexValue;
pub const CompilerLine = compiler_insights.CompilerLine;
pub const compilerInsightsValue = compiler_insights.compilerInsightsValue;
pub const collectCompilerLines = compiler_insights.collectCompilerLines;
pub const compilerLineValue = compiler_insights.compilerLineValue;
pub const compilerNextCommand = compiler_insights.compilerNextCommand;
pub const compilerNarrowCommand = compiler_insights.compilerNarrowCommand;
pub const compilerNextActions = compiler_insights.compilerNextActions;
pub const appendLineRecord = compiler_insights.appendLineRecord;
const appendUniqueCommand = compiler_insights.appendUniqueCommand;
pub const commandString = compiler_insights.commandString;
pub const argvContains = compiler_insights.argvContains;

/// Carries dependency record data across use case and port boundaries.
pub const DependencyRecord = struct {
    name: []const u8,
    url: ?[]const u8 = null,
    hash: ?[]const u8 = null,
    path: ?[]const u8 = null,
    line: usize,
};

/// Error set returned by static project workflow failures.
pub const StaticProjectError = std.mem.Allocator.Error || ports.PortError || error{ InvalidArguments, MissingCommandRunner, UnsafeBuildFlag, FilterNeedsTestFile };

/// Carries test failure triage request data across use case and port boundaries.
pub const TestFailureTriageRequest = struct {
    text: ?[]const u8 = null,
    file: ?[]const u8 = null,
    filter: ?[]const u8 = null,
    args: []const u8 = "",
    timeout_ms: ?u64 = null,
};

/// Carries public api diff request data across use case and port boundaries.
pub const PublicApiDiffRequest = struct {
    file: ?[]const u8 = null,
    before: ?[]const u8 = null,
    after: ?[]const u8 = null,
    baseline_ref: []const u8 = "HEAD",
};

/// Summarizes the workspace build files: reads build.zig and build.zig.zon through
/// the port and attaches their parsed summaries (null when a file is absent or
/// unreadable). Returns an allocator-owned result object.
pub fn buildWorkspaceValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext) ports.PortError!std.json.Value {
    // Construct this value in a single path so required fields cannot drift.
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "workspace", .{ .string = context.workspace.root });

    if (context.workspace_store.read(allocator, .{
        .path = "build.zig",
        .max_bytes = default_build_read_limit,
        .provenance = "static_analysis.build_graph",
    }) catch null) |build_bytes| {
        defer build_bytes.deinit(allocator);
        try obj.put(allocator, "build_zig", try buildZigSummaryValue(allocator, build_bytes.bytes));
    } else {
        try obj.put(allocator, "build_zig", .null);
    }

    if (context.workspace_store.read(allocator, .{
        .path = "build.zig.zon",
        .max_bytes = default_build_read_limit,
        .provenance = "static_analysis.build_graph",
    }) catch null) |zon_bytes| {
        defer zon_bytes.deinit(allocator);
        try obj.put(allocator, "build_zig_zon", try zonSummaryValue(allocator, zon_bytes.bytes));
    } else {
        try obj.put(allocator, "build_zig_zon", .null);
    }

    return .{ .object = obj };
}

/// Extracts build.zig structure (modules, artifacts, tests, steps, imports,
/// source files, suggested commands) by line-scanning for known builder calls.
/// Heuristic, not a parse, so it tracks only a single current owner/kind at a
/// time and misses anything spanning lines. Returns an allocator-owned object.
pub fn buildZigSummaryValue(allocator: std.mem.Allocator, bytes: []const u8) !std.json.Value {
    // Construct this value in a single path so required fields cannot drift.
    var modules = std.json.Array.init(allocator);
    var artifacts = std.json.Array.init(allocator);
    var named_artifacts = std.json.Array.init(allocator);
    var tests = std.json.Array.init(allocator);
    var steps = std.json.Array.init(allocator);
    var imports = std.json.Array.init(allocator);
    var source_files = std.json.Array.init(allocator);
    var commands = std.json.Array.init(allocator);
    try commands.append(try commandSuggestionValue(allocator, "build", "zig build"));
    try commands.append(try commandSuggestionValue(allocator, "test", "zig build test"));

    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var line_no: usize = 1;
    var current_owner: ?[]const u8 = null;
    var current_kind: ?[]const u8 = null;
    while (lines.next()) |line| : (line_no += 1) {
        const trimmed = std.mem.trim(u8, line, " \t");
        if (std.mem.indexOf(u8, trimmed, "addModule(") != null or std.mem.indexOf(u8, trimmed, "createModule(") != null) {
            const owner = ownerVarName(trimmed);
            current_owner = owner;
            current_kind = "module";
            try modules.append(try buildEntityValue(allocator, "module", owner, buildNameFromCall(trimmed), line_no, trimmed));
        }
        if (std.mem.indexOf(u8, trimmed, "addExecutable(") != null or std.mem.indexOf(u8, trimmed, "addLibrary(") != null) {
            const owner = ownerVarName(trimmed);
            current_owner = owner;
            current_kind = "artifact";
            try artifacts.append(try buildEntityValue(allocator, "artifact", owner, buildNameFromLine(trimmed), line_no, trimmed));
        }
        if (std.mem.indexOf(u8, trimmed, "addTest(") != null) {
            const owner = ownerVarName(trimmed);
            current_owner = owner;
            current_kind = "test";
            try tests.append(try buildEntityValue(allocator, "test", owner, null, line_no, trimmed));
        }
        if (std.mem.indexOf(u8, trimmed, ".step(") != null) {
            try steps.append(try buildStepValue(allocator, line_no, trimmed));
            if (buildNameFromCall(trimmed)) |step_name| {
                // A step name that starts with `-` cannot be run from the command line.
                if (try shell_words.zigBuildStepCommand(allocator, step_name, &.{})) |command| {
                    var cmd = std.json.ObjectMap.empty;
                    try cmd.put(allocator, "kind", .{ .string = "step" });
                    try cmd.put(allocator, "name", try ownedString(allocator, step_name));
                    try cmd.put(allocator, "command", .{ .string = command });
                    try commands.append(.{ .object = cmd });
                }
            }
        }
        if (current_kind != null and std.mem.eql(u8, current_kind.?, "artifact") and std.mem.startsWith(u8, trimmed, ".name")) {
            if (quotedString(trimmed)) |name| try named_artifacts.append(try buildEntityValue(allocator, "artifact", current_owner, name, line_no, trimmed));
        }
        if (std.mem.indexOf(u8, trimmed, "addImport(") != null) {
            try imports.append(try buildImportValue(allocator, current_owner, line_no, trimmed));
        }
        if (std.mem.indexOf(u8, trimmed, "root_source_file") != null) {
            if (buildPathFromLine(trimmed)) |path| try source_files.append(try sourceFileOwnerValue(allocator, current_owner, current_kind, path, line_no));
        }
    }

    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "modules", .{ .array = modules });
    try obj.put(allocator, "artifacts", .{ .array = artifacts });
    try obj.put(allocator, "named_artifacts", .{ .array = named_artifacts });
    try obj.put(allocator, "tests", .{ .array = tests });
    try obj.put(allocator, "steps", .{ .array = steps });
    try obj.put(allocator, "imports", .{ .array = imports });
    try obj.put(allocator, "source_files", .{ .array = source_files });
    try obj.put(allocator, "commands", .{ .array = commands });
    return .{ .object = obj };
}

/// Extracts dependency names and path entries from build.zig.zon by tracking
/// `.dependencies`/`.paths` block boundaries line by line (heuristic, not a ZON
/// parse). Returns an allocator-owned result object.
pub fn zonSummaryValue(allocator: std.mem.Allocator, bytes: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var deps = std.json.Array.init(allocator);
    var paths = std.json.Array.init(allocator);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var in_deps = false;
    var in_paths = false;
    var line_no: usize = 1;
    while (lines.next()) |line| : (line_no += 1) {
        const trimmed = std.mem.trim(u8, line, " \t");
        if (std.mem.startsWith(u8, trimmed, ".dependencies")) in_deps = true;
        if (std.mem.startsWith(u8, trimmed, ".paths")) in_paths = true;
        if (in_deps and std.mem.startsWith(u8, trimmed, ".")) {
            if (dependencyNameFromLine(trimmed)) |name| {
                var dep = std.json.ObjectMap.empty;
                try dep.put(allocator, "name", try ownedString(allocator, name));
                try dep.put(allocator, "line", .{ .integer = @intCast(line_no) });
                try dep.put(allocator, "text", try ownedString(allocator, trimmed));
                try deps.append(.{ .object = dep });
            }
        }
        if (in_paths and std.mem.startsWith(u8, trimmed, "\"")) {
            if (quotedString(trimmed)) |path| try paths.append(try ownedString(allocator, path));
        }
        if (in_deps and std.mem.eql(u8, trimmed, "},")) in_deps = false;
        if (in_paths and std.mem.eql(u8, trimmed, "},")) in_paths = false;
    }
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "dependencies", .{ .array = deps });
    try obj.put(allocator, "paths", .{ .array = paths });
    return .{ .object = obj };
}

/// Serializes build entity fields into an allocator-owned JSON value; allocation failures propagate.
pub fn buildEntityValue(allocator: std.mem.Allocator, kind: []const u8, owner: ?[]const u8, name: ?[]const u8, line_no: usize, text_value: []const u8) !std.json.Value {
    // Construct this value in a single path so required fields cannot drift.
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = kind });
    if (owner) |value| try obj.put(allocator, "var", try ownedString(allocator, value)) else try obj.put(allocator, "var", .null);
    if (name) |value| try obj.put(allocator, "name", try ownedString(allocator, value)) else try obj.put(allocator, "name", .null);
    try obj.put(allocator, "line", .{ .integer = @intCast(line_no) });
    try obj.put(allocator, "text", try ownedString(allocator, text_value));
    return .{ .object = obj };
}

/// Serializes build step fields into an allocator-owned JSON value; allocation failures propagate.
pub fn buildStepValue(allocator: std.mem.Allocator, line_no: usize, text_value: []const u8) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    if (buildNameFromCall(text_value)) |name| try obj.put(allocator, "name", try ownedString(allocator, name)) else try obj.put(allocator, "name", .null);
    try obj.put(allocator, "line", .{ .integer = @intCast(line_no) });
    const command = if (buildNameFromCall(text_value)) |name| try shell_words.zigBuildStepCommand(allocator, name, &.{}) else null;
    try obj.put(allocator, "command", if (command) |value| .{ .string = value } else .null);
    try obj.put(allocator, "text", try ownedString(allocator, text_value));
    return .{ .object = obj };
}

/// Serializes build import fields into an allocator-owned JSON value; allocation failures propagate.
pub fn buildImportValue(allocator: std.mem.Allocator, owner: ?[]const u8, line_no: usize, text_value: []const u8) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    if (owner) |value| try obj.put(allocator, "owner", try ownedString(allocator, value)) else try obj.put(allocator, "owner", .null);
    if (buildNameFromCall(text_value)) |name| try obj.put(allocator, "import", try ownedString(allocator, name)) else try obj.put(allocator, "import", .null);
    try obj.put(allocator, "line", .{ .integer = @intCast(line_no) });
    try obj.put(allocator, "text", try ownedString(allocator, text_value));
    return .{ .object = obj };
}

/// Serializes source file owner fields into an allocator-owned JSON value; allocation failures propagate.
pub fn sourceFileOwnerValue(allocator: std.mem.Allocator, owner: ?[]const u8, kind: ?[]const u8, path: []const u8, line_no: usize) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "path", try ownedString(allocator, path));
    if (owner) |value| try obj.put(allocator, "owner", try ownedString(allocator, value)) else try obj.put(allocator, "owner", .null);
    if (kind) |value| try obj.put(allocator, "kind", .{ .string = value }) else try obj.put(allocator, "kind", .null);
    try obj.put(allocator, "line", .{ .integer = @intCast(line_no) });
    return .{ .object = obj };
}

/// Serializes command suggestion fields into an allocator-owned JSON value; allocation failures propagate.
pub fn commandSuggestionValue(allocator: std.mem.Allocator, kind: []const u8, command_text: []const u8) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = kind });
    try obj.put(allocator, "command", .{ .string = command_text });
    return .{ .object = obj };
}

/// Implements owner var name workflow logic using caller-owned inputs.
pub fn ownerVarName(line: []const u8) ?[]const u8 {
    const eq = std.mem.indexOf(u8, line, " = ") orelse return null;
    const before = std.mem.trim(u8, line[0..eq], " \t");
    if (std.mem.startsWith(u8, before, "const ")) return std.mem.trim(u8, before["const ".len..], " \t");
    if (std.mem.startsWith(u8, before, "var ")) return std.mem.trim(u8, before["var ".len..], " \t");
    return null;
}

/// Constructs name from call data from caller-owned inputs, propagating allocation failures.
pub fn buildNameFromCall(line: []const u8) ?[]const u8 {
    const open = std.mem.indexOfScalar(u8, line, '(') orelse return null;
    const first_quote = std.mem.indexOfScalarPos(u8, line, open, '"') orelse return null;
    const second_quote = std.mem.indexOfScalarPos(u8, line, first_quote + 1, '"') orelse return null;
    return line[first_quote + 1 .. second_quote];
}

/// Constructs name from line data from caller-owned inputs, propagating allocation failures.
pub fn buildNameFromLine(line: []const u8) ?[]const u8 {
    if (std.mem.indexOf(u8, line, ".name")) |_| {
        if (quotedString(line)) |name| return name;
    }
    return buildNameFromCall(line);
}

/// Constructs path from line data from caller-owned inputs, propagating allocation failures.
pub fn buildPathFromLine(line: []const u8) ?[]const u8 {
    if (std.mem.indexOf(u8, line, "b.path(")) |pos| {
        const first_quote = std.mem.indexOfScalarPos(u8, line, pos, '"') orelse return null;
        const second_quote = std.mem.indexOfScalarPos(u8, line, first_quote + 1, '"') orelse return null;
        return line[first_quote + 1 .. second_quote];
    }
    return quotedString(line);
}

/// Implements dependency name from line workflow logic using caller-owned inputs.
pub fn dependencyNameFromLine(line: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, ".")) return null;
    const rest = line[1..];
    // `.@"test" = ...`: a keyword or other non-identifier name, read as
    // zon_dependencies.parse reads it (the text between the quotes).
    if (std.mem.startsWith(u8, rest, "@\"")) {
        const close = std.mem.indexOfScalarPos(u8, rest, 2, '"') orelse return null;
        if (close == 2) return null;
        return rest[2..close];
    }
    const end = std.mem.indexOfAny(u8, rest, " \t=") orelse return null;
    if (end == 0) return null;
    return rest[0..end];
}

/// Extracts declaration identity data from Zig source text.
/// Heuristic name hint, not a compiler-backed symbol; see `zig_analysis.declName`.
pub fn declName(line: []const u8, kind: []const u8) ?[]const u8 {
    return zig_analysis.declName(line, kind);
}

/// Implements quoted string workflow logic using caller-owned inputs.
pub fn quotedString(line: []const u8) ?[]const u8 {
    const first_quote = std.mem.indexOfScalar(u8, line, '"') orelse return null;
    const second_quote = std.mem.indexOfScalarPos(u8, line, first_quote + 1, '"') orelse return null;
    return line[first_quote + 1 .. second_quote];
}

/// Constructs zig object data from caller-owned inputs, propagating allocation failures.
pub fn buildZigObject(graph: std.json.Value) ?std.json.ObjectMap {
    // Construct this value in a single path so required fields cannot drift.
    const graph_obj = switch (graph) {
        .object => |o| o,
        else => return null,
    };
    const build_zig = graph_obj.get("build_zig") orelse return null;
    return switch (build_zig) {
        .object => |o| o,
        else => null,
    };
}

/// Serializes build targets fields into an allocator-owned JSON value; allocation failures propagate.
pub fn buildTargetsValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext) ports.PortError!std.json.Value {
    // Construct this value in a single path so required fields cannot drift.
    const graph = try buildWorkspaceValue(allocator, context);
    const graph_obj = switch (graph) {
        .object => |o| o,
        else => return error.InvalidRequest,
    };
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "workspace", .{ .string = context.workspace.root });
    if (graph_obj.get("build_zig")) |build_zig| {
        const build_obj = switch (build_zig) {
            .object => |o| o,
            else => return error.InvalidRequest,
        };
        try obj.put(allocator, "modules", build_obj.get("modules") orelse .null);
        try obj.put(allocator, "artifacts", build_obj.get("artifacts") orelse .null);
        try obj.put(allocator, "named_artifacts", build_obj.get("named_artifacts") orelse .null);
        try obj.put(allocator, "tests", build_obj.get("tests") orelse .null);
        try obj.put(allocator, "steps", build_obj.get("steps") orelse .null);
        try obj.put(allocator, "commands", build_obj.get("commands") orelse .null);
    }
    return .{ .object = obj };
}

/// Serializes build options fields into an allocator-owned JSON value; allocation failures propagate.
pub fn buildOptionsValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext) ports.PortError!std.json.Value {
    // Construct this value in a single path so required fields cannot drift.
    const read = try context.workspace_store.read(allocator, .{
        .path = "build.zig",
        .max_bytes = default_build_read_limit,
        .provenance = "static_analysis.build_options",
    });
    defer read.deinit(allocator);

    var options = std.json.Array.init(allocator);
    var commands = std.json.Array.init(allocator);
    var lines = std.mem.splitScalar(u8, read.bytes, '\n');
    var line_no: usize = 1;
    var has_target = false;
    var has_optimize = false;
    while (lines.next()) |line| : (line_no += 1) {
        const trimmed = std.mem.trim(u8, line, " \t");
        if (std.mem.indexOf(u8, trimmed, "standardTargetOptions") != null) {
            has_target = true;
            try options.append(try buildOptionValue(allocator, "target", "std.Build.ResolvedTarget", "standardTargetOptions", line_no, trimmed));
        }
        if (std.mem.indexOf(u8, trimmed, "standardOptimizeOption") != null) {
            has_optimize = true;
            try options.append(try buildOptionValue(allocator, "optimize", "std.builtin.OptimizeMode", "standardOptimizeOption", line_no, trimmed));
        }
        if (std.mem.indexOf(u8, trimmed, "b.option(")) |_| {
            const name = optionNameFromLine(trimmed) orelse continue;
            const type_name = optionTypeFromLine(trimmed) orelse "unknown";
            try options.append(try buildOptionValue(allocator, name, type_name, "b.option", line_no, trimmed));
        }
    }
    try commands.append(try ownedString(allocator, "zig build --help"));
    if (has_target) try commands.append(try ownedString(allocator, "zig build -Dtarget=<triple>"));
    // Zig 0.17 renamed the optimize values (debug|safe|fast|small); spell
    // them for the project's Zig release.
    if (has_optimize) try commands.append(.{ .string = try std.fmt.allocPrint(allocator, "zig build -Doptimize={s}", .{try toolchain_awareness.projectOptimizeModeChoices(allocator, context)}) });

    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zig_build_options" });
    try obj.put(allocator, "options", .{ .array = options });
    try obj.put(allocator, "commands", .{ .array = commands });
    return .{ .object = obj };
}

/// Serializes build option fields into an allocator-owned JSON value; allocation failures propagate.
pub fn buildOptionValue(allocator: std.mem.Allocator, name: []const u8, type_name: []const u8, source: []const u8, line_no: usize, text_value: []const u8) !std.json.Value {
    // Construct this value in a single path so required fields cannot drift.
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "name", try ownedString(allocator, name));
    try obj.put(allocator, "flag", .{ .string = try std.fmt.allocPrint(allocator, "-D{s}=<value>", .{name}) });
    try obj.put(allocator, "type", try ownedString(allocator, type_name));
    try obj.put(allocator, "source", try ownedString(allocator, source));
    try obj.put(allocator, "line", .{ .integer = @intCast(line_no) });
    try obj.put(allocator, "text", try ownedString(allocator, text_value));
    return .{ .object = obj };
}

/// Implements option name from line workflow logic using caller-owned inputs.
pub fn optionNameFromLine(line: []const u8) ?[]const u8 {
    const pos = std.mem.indexOf(u8, line, "b.option(") orelse return null;
    const first_quote = std.mem.indexOfScalarPos(u8, line, pos, '"') orelse return null;
    const second_quote = std.mem.indexOfScalarPos(u8, line, first_quote + 1, '"') orelse return null;
    return line[first_quote + 1 .. second_quote];
}

/// Implements option type from line workflow logic using caller-owned inputs.
pub fn optionTypeFromLine(line: []const u8) ?[]const u8 {
    const start = (std.mem.indexOf(u8, line, "b.option(") orelse return null) + "b.option(".len;
    const comma = std.mem.indexOfScalarPos(u8, line, start, ',') orelse return null;
    return std.mem.trim(u8, line[start..comma], " \t");
}

/// Serializes file owner fields into an allocator-owned JSON value; allocation failures propagate.
pub fn fileOwnerValue(allocator: std.mem.Allocator, graph: std.json.Value, rel: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var owners = std.json.Array.init(allocator);
    if (buildZigObject(graph)) |build_obj| {
        if (build_obj.get("source_files")) |source_files| {
            if (source_files == .array) {
                for (source_files.array.items) |item| {
                    const item_obj = switch (item) {
                        .object => |o| o,
                        else => continue,
                    };
                    const path = switch (item_obj.get("path") orelse .null) {
                        .string => |s| s,
                        else => continue,
                    };
                    if (std.mem.eql(u8, path, rel)) try owners.append(item);
                }
            }
        }
    }

    var commands = std.json.Array.init(allocator);
    try commands.append(.{ .string = try shell_words.pathCommand(allocator, "zig ast-check", rel) });
    try commands.append(.{ .string = try shell_words.pathCommand(allocator, "zig test", rel) });
    try commands.append(try ownedString(allocator, "zig build test"));

    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "file", try ownedString(allocator, rel));
    try obj.put(allocator, "owners", .{ .array = owners });
    try obj.put(allocator, "owner_count", .{ .integer = @intCast(owners.items.len) });
    try obj.put(allocator, "likely_commands", .{ .array = commands });
    if (owners.items.len == 0) {
        try obj.put(allocator, "owner_match_confidence", .{ .string = "low" });
        try obj.put(allocator, "reason", try ownedString(allocator, "No exact root_source_file match found in build.zig; commands are file-focused fallbacks."));
    } else {
        try obj.put(allocator, "owner_match_confidence", .{ .string = "high" });
        try obj.put(allocator, "reason", try ownedString(allocator, "File is referenced directly by build.zig root_source_file metadata."));
    }
    return .{ .object = obj };
}

/// Serializes file owner for path fields into an allocator-owned JSON value; allocation failures propagate.
pub fn fileOwnerForPathValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, file: []const u8) StaticProjectError!std.json.Value {
    // Normalize and constrain path handling here before any downstream filesystem action.
    const resolved = try context.workspace_store.resolve(allocator, .{
        .path = file,
        .provenance = "static_analysis.file_owner",
    });
    defer resolved.deinit(allocator);
    const rel = workspaceRelative(context.workspace.root, resolved.path);
    const graph = try buildWorkspaceValue(allocator, context);
    return fileOwnerValue(allocator, graph, rel);
}

/// Classifies an `@import` name against the build graph: stdlib (`std`),
/// compiler builtin (`builtin`/`root`), a build.zig module or build.zig.zon
/// dependency, a workspace-relative `.zig` file that exists, or unresolved — each
/// with a next-action hint. Returns an allocator-owned result object.
pub fn importResolveValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, graph: std.json.Value, import_name: []const u8, from: ?[]const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "import", try ownedString(allocator, import_name));
    if (from) |from_file| try obj.put(allocator, "from", try ownedString(allocator, from_file)) else try obj.put(allocator, "from", .null);

    if (std.mem.eql(u8, import_name, "std")) {
        try obj.put(allocator, "kind", .{ .string = "stdlib" });
        try obj.put(allocator, "resolved", .{ .bool = true });
        try obj.put(allocator, "next_action", try ownedString(allocator, "Use zig_std_search or zig_std_item for stdlib details."));
        return .{ .object = obj };
    }
    if (std.mem.eql(u8, import_name, "builtin") or std.mem.eql(u8, import_name, "root")) {
        try obj.put(allocator, "kind", .{ .string = "compiler_builtin" });
        try obj.put(allocator, "resolved", .{ .bool = true });
        try obj.put(allocator, "next_action", try ownedString(allocator, "This import is supplied by Zig or by the current root module."));
        return .{ .object = obj };
    }

    if (findModuleOrDependency(allocator, &obj, graph, import_name)) return .{ .object = obj };

    if (std.mem.endsWith(u8, import_name, ".zig")) {
        const candidate = try relativeImportCandidate(allocator, from, import_name);
        defer allocator.free(candidate);
        const exists = context.workspace_store.exists(allocator, .{
            .path = candidate,
            .provenance = "static_analysis.import_resolve",
        }) catch ports.WorkspaceExistsResult{ .exists = false };
        if (exists.exists) {
            try obj.put(allocator, "kind", .{ .string = "workspace_file" });
            try obj.put(allocator, "resolved", .{ .bool = true });
            try obj.put(allocator, "path", try ownedString(allocator, candidate));
            try obj.put(allocator, "next_action", .{ .string = try shell_words.pathCommand(allocator, "Run zig ast-check", candidate) });
            return .{ .object = obj };
        }
    }

    try obj.put(allocator, "kind", .{ .string = "unresolved" });
    try obj.put(allocator, "resolved", .{ .bool = false });
    try obj.put(allocator, "next_action", try ownedString(allocator, "Check build.zig addImport calls and build.zig.zon dependencies for this import name."));
    return .{ .object = obj };
}

/// Finds module or dependency data in the provided collection without taking ownership.
pub fn findModuleOrDependency(allocator: std.mem.Allocator, obj: *std.json.ObjectMap, graph: std.json.Value, import_name: []const u8) bool {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (buildZigObject(graph)) |build_obj| {
        if (build_obj.get("modules")) |modules| {
            if (modules == .array) {
                for (modules.array.items) |item| {
                    const item_obj = switch (item) {
                        .object => |o| o,
                        else => continue,
                    };
                    const name = switch (item_obj.get("name") orelse item_obj.get("var") orelse .null) {
                        .string => |s| s,
                        else => continue,
                    };
                    if (std.mem.eql(u8, name, import_name)) {
                        obj.put(allocator, "kind", .{ .string = "build_module" }) catch return false;
                        obj.put(allocator, "resolved", .{ .bool = true }) catch return false;
                        obj.put(allocator, "module", item) catch return false;
                        obj.put(allocator, "next_action", .{ .string = "Inspect build.zig module addImport wiring for this module." }) catch return false;
                        return true;
                    }
                }
            }
        }
    }
    const graph_obj = switch (graph) {
        .object => |o| o,
        else => return false,
    };
    const zon = graph_obj.get("build_zig_zon") orelse return false;
    const zon_obj = switch (zon) {
        .object => |o| o,
        else => return false,
    };
    const deps = zon_obj.get("dependencies") orelse return false;
    if (deps == .array) {
        for (deps.array.items) |item| {
            const item_obj = switch (item) {
                .object => |o| o,
                else => continue,
            };
            const name = switch (item_obj.get("name") orelse .null) {
                .string => |s| s,
                else => continue,
            };
            if (std.mem.eql(u8, name, import_name)) {
                obj.put(allocator, "kind", .{ .string = "package_dependency" }) catch return false;
                obj.put(allocator, "resolved", .{ .bool = true }) catch return false;
                obj.put(allocator, "dependency", item) catch return false;
                obj.put(allocator, "next_action", .{ .string = "Check b.dependency(...) and module addImport(...) wiring for this dependency." }) catch return false;
                return true;
            }
        }
    }
    return false;
}

/// Implements relative import candidate workflow logic using caller-owned inputs.
pub fn relativeImportCandidate(allocator: std.mem.Allocator, from: ?[]const u8, import_name: []const u8) ![]u8 {
    if (from) |from_file| {
        // Workspace-relative logical paths stay `/`-separated on every
        // platform; std.fs.path.join would insert `\` on Windows.
        if (std.fs.path.dirname(from_file)) |dir| return std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, import_name });
    }
    return allocator.dupe(u8, import_name);
}

/// Parses the build.zig.zon `.dependencies` block with the manifest parser
/// the dependency edit tools use (src/domain/zig/zon_dependencies.zig), so an
/// entry written on one line (`.foo = .{ .url = "...", .hash = "..." },`)
/// reads the same as a multi-line one. Reports each dependency plus hygiene
/// issues (url without hash, both url and path) and the parser's diagnostics,
/// and surfaces the zig-pkg cache path status. Returns an allocator-owned
/// result object.
pub fn dependencyInspectionValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, bytes: []const u8) ports.PortError!std.json.Value {
    var deps = std.json.Array.init(allocator);
    var issues = std.json.Array.init(allocator);
    var manifest_diagnostics = std.json.Array.init(allocator);
    var model = try zon_dependencies.parse(allocator, bytes);
    defer model.deinit(allocator);
    for (model.entries) |entry| {
        try appendDependencyRecord(allocator, &deps, &issues, .{
            .name = entry.name,
            .url = if (entry.url) |field| field.value else null,
            .hash = if (entry.hash) |field| field.value else null,
            .path = if (entry.path) |field| field.value else null,
            .line = entry.line,
        });
    }
    for (model.diagnostics) |diagnostic| {
        var item = std.json.ObjectMap.empty;
        try item.put(allocator, "code", try ownedString(allocator, diagnostic.code));
        try item.put(allocator, "message", try ownedString(allocator, diagnostic.message));
        try item.put(allocator, "line", .{ .integer = @intCast(diagnostic.line) });
        try manifest_diagnostics.append(.{ .object = item });
    }

    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zig_dependency_inspect" });
    try obj.put(allocator, "workspace", .{ .string = context.workspace.root });
    try obj.put(allocator, "dependencies", .{ .array = deps });
    try obj.put(allocator, "dependency_count", .{ .integer = @intCast(deps.items.len) });
    try obj.put(allocator, "issues", .{ .array = issues });
    try obj.put(allocator, "manifest_diagnostics", .{ .array = manifest_diagnostics });
    try obj.put(allocator, "zig_pkg_cache", try cachePathStatusValue(allocator, context, "zig-pkg"));
    return .{ .object = obj };
}

/// Serializes dependency inspection from workspace fields into an allocator-owned JSON value; allocation failures propagate.
pub fn dependencyInspectionFromWorkspaceValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext) StaticProjectError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const read = try context.workspace_store.read(allocator, .{
        .path = "build.zig.zon",
        .max_bytes = default_build_read_limit,
        .provenance = "static_analysis.dependency_inspect",
    });
    defer read.deinit(allocator);
    return dependencyInspectionValue(allocator, context, read.bytes);
}

/// Reports whether a cache path exists under the workspace (abs path, kind, entry
/// count). Generated cache dirs are write targets, so a plain resolve may refuse
/// them; this retries with `for_output` before giving up. OOM propagates, other
/// resolve errors fall back to "absent". Returns an allocator-owned result object.
pub fn cachePathStatusValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, path: []const u8) ports.PortError!std.json.Value {
    var resolved_for_output = false;
    const resolved: ?ports.WorkspaceResolveResult = context.workspace_store.resolve(allocator, .{
        .path = path,
        .provenance = "static_analysis.cache_path_status",
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => blk: {
            // A read-style resolve can reject generated cache dirs; retry as an
            // output path so existing cache directories are still reported.
            resolved_for_output = true;
            break :blk context.workspace_store.resolve(allocator, .{
                .path = path,
                .for_output = true,
                .provenance = "static_analysis.cache_path_status",
            }) catch |output_err| switch (output_err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
        },
    };
    defer if (resolved) |value| value.deinit(allocator);

    const exists = if (resolved != null)
        context.workspace_store.exists(allocator, .{
            .path = path,
            .for_output = resolved_for_output,
            .provenance = "static_analysis.cache_path_status",
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => ports.WorkspaceExistsResult{ .exists = false },
        }
    else
        ports.WorkspaceExistsResult{ .exists = false };

    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "path", try ownedString(allocator, path));
    if (resolved) |value| {
        try obj.put(allocator, "abs", try ownedString(allocator, value.path));
    } else {
        try obj.put(allocator, "abs", .null);
    }
    try obj.put(allocator, "exists", .{ .bool = exists.exists });
    if (exists.exists) {
        try obj.put(allocator, "kind", .{ .string = switch (exists.kind orelse .file) {
            .file => "file",
            .directory => "directory",
        } });
    } else {
        try obj.put(allocator, "kind", .null);
    }
    if (exists.entry_count) |count| try obj.put(allocator, "entry_count", .{ .integer = @intCast(count) }) else try obj.put(allocator, "entry_count", .null);
    return .{ .object = obj };
}

/// Implements dependency block name from line workflow logic using caller-owned inputs.
pub fn dependencyBlockNameFromLine(line: []const u8) ?[]const u8 {
    // Only treat object-literal assignments as dependency blocks; scalar assignments are metadata.
    if (std.mem.indexOf(u8, line, "= .{") == null) return null;
    const name = dependencyNameFromLine(line) orelse return null;
    if (std.mem.eql(u8, name, "dependencies") or
        std.mem.eql(u8, name, "paths") or
        std.mem.eql(u8, name, "url") or
        std.mem.eql(u8, name, "hash") or
        std.mem.eql(u8, name, "path")) return null;
    return name;
}

/// Appends dependency record data into caller-provided storage, propagating allocation failures.
pub fn appendDependencyRecord(allocator: std.mem.Allocator, deps: *std.json.Array, issues: *std.json.Array, record: DependencyRecord) !void {
    // Append in deterministic order so completion and snapshot output remain stable.
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "name", try ownedString(allocator, record.name));
    try obj.put(allocator, "line", .{ .integer = @intCast(record.line) });
    if (record.url) |url| try obj.put(allocator, "url", try ownedString(allocator, url)) else try obj.put(allocator, "url", .null);
    if (record.hash) |hash| try obj.put(allocator, "hash", try ownedString(allocator, hash)) else try obj.put(allocator, "hash", .null);
    if (record.path) |path| try obj.put(allocator, "path", try ownedString(allocator, path)) else try obj.put(allocator, "path", .null);
    try deps.append(.{ .object = obj });
    if (record.url != null and record.hash == null) {
        try issues.append(.{ .string = try std.fmt.allocPrint(allocator, "dependency `{s}` has a URL but no hash", .{record.name}) });
    }
    if (record.url != null and record.path != null) {
        try issues.append(.{ .string = try std.fmt.allocPrint(allocator, "dependency `{s}` declares both url and path", .{record.name}) });
    }
}

/// `zig_test_discover` engine=heuristic body: maps workspace test
/// declarations to their file, name, likely symbols, and command, up to
/// `limit` tests. The scan covers `workspace_scans.recordScanLimit(limit)`
/// files in path order, and the scan coverage fields (`scan_truncated`,
/// `unreadable_dir_count`, `partial_result`) say whether files were left
/// out. Returns an allocator-owned value; allocation failures propagate.
pub fn testMapValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, limit: usize) ports.PortError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var tests = std.json.Array.init(allocator);
    var files = std.json.Array.init(allocator);
    var commands = std.json.Array.init(allocator);

    const scan_limit = workspace_scans.recordScanLimit(limit);
    var scan = try context.workspace_scanner.scanZigFiles(allocator, .{
        .max_files = scan_limit,
        .provenance = "static_analysis.test_map",
    });
    defer scan.deinit(allocator);

    var count: usize = 0;
    var skipped_files: usize = 0;
    for (scan.files) |file| {
        if (count >= limit) break;
        const read = context.workspace_store.read(allocator, .{
            .path = file.path,
            .max_bytes = default_source_read_limit,
            .provenance = "static_analysis.test_map",
        }) catch {
            skipped_files += 1;
            continue;
        };
        defer read.deinit(allocator);

        var file_test_count: usize = 0;
        var lines = std.mem.splitScalar(u8, read.bytes, '\n');
        var line_no: usize = 1;
        while (lines.next()) |line| : (line_no += 1) {
            if (count >= limit) break;
            const trimmed = std.mem.trim(u8, line, " \t");
            if (!std.mem.startsWith(u8, trimmed, "test ")) continue;
            count += 1;
            file_test_count += 1;
            var item = std.json.ObjectMap.empty;
            try item.put(allocator, "file", try ownedString(allocator, file.path));
            try item.put(allocator, "line", .{ .integer = @intCast(line_no) });
            try item.put(allocator, "name", if (testNameFromLine(trimmed)) |name| try ownedString(allocator, name) else .null);
            try item.put(allocator, "declaration", try ownedString(allocator, trimmed));
            try item.put(allocator, "likely_symbols", try likelySymbolsFromTestNameValue(allocator, testNameFromLine(trimmed) orelse trimmed));
            try item.put(allocator, "command", .{ .string = try shell_words.pathCommand(allocator, "zig test", file.path) });
            try tests.append(.{ .object = item });
        }
        if (file_test_count > 0) {
            try files.append(try ownedString(allocator, file.path));
            try appendUniqueCommand(allocator, &commands, try shell_words.pathCommand(allocator, "zig test", file.path));
        }
    }
    try appendUniqueCommand(allocator, &commands, "zig build test");

    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zig_test_discover" });
    try obj.put(allocator, "engine", .{ .string = "heuristic" });
    try obj.put(allocator, "tests", .{ .array = tests });
    try obj.put(allocator, "test_files", .{ .array = files });
    try obj.put(allocator, "commands", .{ .array = commands });
    try obj.put(allocator, "count", .{ .integer = @intCast(count) });
    try obj.put(allocator, "skipped_files", .{ .integer = @intCast(skipped_files) });
    try putScanResultCoverage(allocator, &obj, workspace_scans.ScanCoverage.fromScan(scan_limit, scan), skipped_files);
    return .{ .object = obj };
}

/// Triages captured test output with the Zig test-runner grammar
/// (src/domain/zig/test_output.zig): one `failures` record per test that
/// failed, crashed, or timed out, `leaks` for tests that leaked, panic and
/// expected/found lines, and a `summary` whose counts come from the runner's
/// own summary line when it printed one. It also folds in the compiler
/// diagnostic index and the rerun command (`argv`; empty for captured text,
/// which then has no rerun command). Pure over the supplied text.
/// Returns an allocator-owned result object.
pub fn testFailureTriageValue(allocator: std.mem.Allocator, stderr: []const u8, stdout: []const u8, argv: []const []const u8, ok: bool) !std.json.Value {
    var records: TestOutputRecords = .init(allocator);
    var scanner: test_output.Scanner = .{};
    try collectTestOutput(allocator, &scanner, &records, stderr);
    try collectTestOutput(allocator, &scanner, &records, stdout);
    const report = scanner.report();
    // Only real commands go here: each entry is safe to paste into a shell.
    // Captured text has no command (`argv` is empty), so it has no rerun.
    var commands = std.json.Array.init(allocator);
    if (argv.len > 0) try commands.append(.{ .string = try commandString(allocator, argv) });

    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zig_test_failure_triage" });
    try obj.put(allocator, "ok", .{ .bool = ok });
    try obj.put(allocator, "failures", .{ .array = records.failures });
    try obj.put(allocator, "leaks", .{ .array = records.leaks });
    try obj.put(allocator, "panic_clues", .{ .array = records.panics });
    try obj.put(allocator, "expected_actual", .{ .array = records.expected_actual });
    try obj.put(allocator, "summary", try testReportValue(allocator, report));
    try obj.put(allocator, "grammar_matched", .{ .bool = report.source != .none });
    try obj.put(allocator, "compile_diagnostics", try compilerErrorIndexValue(allocator, stderr, stdout, argv));
    try obj.put(allocator, "rerun_commands", .{ .array = commands });
    // Captured test output keeps the hint: it says how to build the command.
    if (argv.len == 0 or argvContains(argv, "test")) {
        try obj.put(allocator, "rerun_hint", .{ .string = "To rerun one test, add --test-filter <test name> to a zig test command, or the project's own filter option to zig build test." });
    }
    return .{ .object = obj };
}

/// The record arrays one scan of test output fills.
pub const TestOutputRecords = struct {
    failures: std.json.Array,
    leaks: std.json.Array,
    panics: std.json.Array,
    expected_actual: std.json.Array,

    /// Empty arrays that allocate from `allocator`.
    pub fn init(allocator: std.mem.Allocator) TestOutputRecords {
        return .{
            .failures = std.json.Array.init(allocator),
            .leaks = std.json.Array.init(allocator),
            .panics = std.json.Array.init(allocator),
            .expected_actual = std.json.Array.init(allocator),
        };
    }
};

/// Feeds one stream to `scanner` and appends a record for every failed,
/// crashed, timed-out, or leaking test, every panic line, and every
/// expected/found line. Call once per stream with the same scanner.
pub fn collectTestOutput(allocator: std.mem.Allocator, scanner: *test_output.Scanner, records: *TestOutputRecords, text_value: []const u8) !void {
    var lines = std.mem.splitScalar(u8, text_value, '\n');
    var line_no: usize = 1;
    while (lines.next()) |raw| : (line_no += 1) {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const info = scanner.feed(line);
        const shown = std.mem.trim(u8, line, " \t");
        if (info.outcome) |outcome| {
            if (outcome.status == .fail or outcome.status == .crash or outcome.status == .timeout) {
                var record = std.json.ObjectMap.empty;
                try record.put(allocator, "line", .{ .integer = @intCast(line_no) });
                try record.put(allocator, "text", try ownedString(allocator, shown));
                try record.put(allocator, "name", if (outcome.name) |name| try ownedString(allocator, name) else .null);
                try record.put(allocator, "status", .{ .string = @tagName(outcome.status) });
                try record.put(allocator, "error", if (outcome.error_name) |name| try ownedString(allocator, name) else .null);
                try records.failures.append(.{ .object = record });
            }
        }
        if (info.leak) |leak| {
            var record = std.json.ObjectMap.empty;
            try record.put(allocator, "line", .{ .integer = @intCast(line_no) });
            try record.put(allocator, "text", try ownedString(allocator, shown));
            try record.put(allocator, "name", try ownedString(allocator, leak.name));
            try record.put(allocator, "allocations", countValue(leak.allocations));
            try records.leaks.append(.{ .object = record });
        }
        if (info.panic != null) try appendLineRecord(allocator, &records.panics, line_no, shown);
        if (info.expectation) try appendLineRecord(allocator, &records.expected_actual, line_no, shown);
    }
    scanner.endStream();
}

/// Serializes test totals. `source` says where the counts come from:
/// `runner_summary` or `build_summary` (the runner's own line), `result_lines`
/// (the run ended without a summary, for example after a panic), or `none`
/// (no test-runner output was recognised, so the counts say nothing).
pub fn testReportValue(allocator: std.mem.Allocator, report: test_output.Report) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "source", .{ .string = @tagName(report.source) });
    try obj.put(allocator, "passed", countValue(report.counts.passed));
    try obj.put(allocator, "skipped", countValue(report.counts.skipped));
    try obj.put(allocator, "failed", countValue(report.counts.failed));
    try obj.put(allocator, "crashed", countValue(report.counts.crashed));
    try obj.put(allocator, "timed_out", countValue(report.counts.timed_out));
    try obj.put(allocator, "total", if (report.counts.total) |total| countValue(total) else .null);
    try obj.put(allocator, "leaked", countValue(report.leaked));
    try obj.put(allocator, "logged_errors", countValue(report.logged_errors));
    try obj.put(allocator, "unfinished", countValue(report.unfinished));
    return .{ .object = obj };
}

/// A count parsed from test output as a JSON integer. The text is untrusted
/// (a test may print `All 9223372036854775808 tests passed.`), so a count past
/// `maxInt(i64)` saturates instead of failing the narrowing cast.
pub fn countValue(count: usize) std.json.Value {
    return .{ .integer = std.math.cast(i64, count) orelse std.math.maxInt(i64) };
}

/// Returns the first `request.args` token that the shared build-flag policy
/// rejects when triage runs a command, or null. `zig test <file>` is checked in
/// compiler mode, `zig build test` in build mode. The split tokens are
/// allocated from `allocator` and not freed, so pass an arena; the returned
/// rejection borrows them.
pub fn testFailureTriageArgsRejection(allocator: std.mem.Allocator, request: TestFailureTriageRequest) StaticProjectError!?build_flags.Rejection {
    if (request.text != null) return null;
    const extra = try splitArgs(allocator, request.args);
    return build_flags.check(if (request.file != null) .compiler else .build, extra);
}

/// Triages a test failure either from pre-captured `request.text` or by running
/// `zig test` (per-file when `request.file` is given, else `zig build test`)
/// through the command port. A requested file is sandbox-resolved before it
/// reaches the argv. Returns an allocator-owned result object.
pub fn testFailureTriageFromWorkspaceValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: TestFailureTriageRequest) StaticProjectError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (request.text) |raw_text| {
        // No command produced this text, so none is offered for a rerun.
        return testFailureTriageValue(allocator, raw_text, "", &.{}, false);
    }

    // `--test-filter` belongs to `zig test <file>`. `zig build test` has no
    // standard filter option, so a filter without a file is refused instead of
    // being dropped: the unfiltered run would report on tests nobody asked for.
    if (request.filter != null and request.file == null) return error.FilterNeedsTestFile;

    const runner = context.command_runner orelse return error.MissingCommandRunner;
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, context.tool_paths.zig);
    var resolved_file: ?ports.WorkspaceResolveResult = null;
    defer if (resolved_file) |resolved| resolved.deinit(allocator);
    if (request.file) |file| {
        resolved_file = try context.workspace_store.resolve(allocator, .{
            .path = file,
            .provenance = "static_analysis.test_failure_triage",
        });
        try argv.append(allocator, "test");
        try argv.append(allocator, resolved_file.?.path);
        if (request.filter) |filter| {
            try argv.append(allocator, "--test-filter");
            try argv.append(allocator, filter);
        }
    } else {
        try argv.append(allocator, "build");
        try argv.append(allocator, "test");
    }
    const extra = try splitArgs(allocator, request.args);
    defer freeStringList(allocator, extra);
    if (build_flags.check(if (request.file != null) .compiler else .build, extra) != null) return error.UnsafeBuildFlag;
    try argv.appendSlice(allocator, extra);
    const run = try runner.run(allocator, .{
        .argv = argv.items,
        .cwd = context.workspace.root,
        .timeout_ms = request.timeout_ms,
        .provenance = "static_analysis.test_failure_triage",
    });
    defer run.deinit(allocator);
    return testFailureTriageValue(allocator, run.stderr, run.stdout, argv.items, !run.effectiveTerm().failed());
}

/// Plans focused checks from `git status --porcelain`: per changed/existing Zig
/// file it suggests fmt/ast-check/test commands, escalating to build-level checks
/// when build.zig(.zon) changed. Generated paths are skipped and only
/// workspace-present paths drive commands. Returns an allocator-owned result object.
pub fn changedFilesPlanValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, timeout_ms: ?u64) StaticProjectError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const runner = context.command_runner orelse return error.MissingCommandRunner;
    const result = try runner.run(allocator, .{
        .argv = &.{ "git", "status", "--porcelain" },
        .cwd = context.workspace.root,
        .timeout_ms = timeout_ms,
        .provenance = "static_analysis.changed_files_plan",
    });
    defer result.deinit(allocator);

    var files = std.json.Array.init(allocator);
    var commands = std.json.Array.init(allocator);
    var saw_zig = false;
    var saw_build = false;
    var lines = std.mem.splitScalar(u8, result.stdout, '\n');
    while (lines.next()) |line| {
        if (line.len < 4) continue;
        const path = statusLinePath(line);
        if (path.len == 0 or zig_analysis.skipWorkspacePath(path)) continue;
        var item = std.json.ObjectMap.empty;
        try item.put(allocator, "status", try ownedString(allocator, std.mem.trim(u8, line[0..2], " ")));
        try item.put(allocator, "path", try ownedString(allocator, path));
        try files.append(.{ .object = item });
        if (std.mem.endsWith(u8, path, ".zig") and workspacePathExists(allocator, context, path)) {
            saw_zig = true;
            try appendUniqueCommand(allocator, &commands, try shell_words.pathCommand(allocator, "zig fmt --check", path));
            try appendUniqueCommand(allocator, &commands, try shell_words.pathCommand(allocator, "zig ast-check", path));
            try appendUniqueCommand(allocator, &commands, try shell_words.pathCommand(allocator, "zig test", path));
        }
        if ((std.mem.eql(u8, path, "build.zig") or std.mem.eql(u8, path, "build.zig.zon")) and workspacePathExists(allocator, context, path)) saw_build = true;
    }
    if (saw_build) {
        try appendUniqueCommand(allocator, &commands, "zig build --help");
        try appendUniqueCommand(allocator, &commands, "zig build test");
    } else if (saw_zig) {
        try appendUniqueCommand(allocator, &commands, "zig build test");
    }
    try appendWorkspaceFormatCheckCommand(allocator, context, &commands);

    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zig_changed_files_plan" });
    try obj.put(allocator, "ok", .{ .bool = !result.effectiveTerm().failed() });
    try obj.put(allocator, "files", .{ .array = files });
    try obj.put(allocator, "commands", .{ .array = commands });
    try obj.put(allocator, "raw_status", try ownedString(allocator, result.stdout));
    return .{ .object = obj };
}

/// Plans a target x step build-command matrix from whitespace/comma-separated
/// target and step lists, with a per-target portability note. Plan-only: it
/// never executes anything (see `zig_matrix_check`). Returns an allocator-owned object.
pub fn targetMatrixPlanValue(allocator: std.mem.Allocator, targets_text: []const u8, steps_text: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var targets = std.mem.tokenizeAny(u8, targets_text, ", \t\r\n");
    var matrix = std.json.Array.init(allocator);
    while (targets.next()) |target| {
        var commands = std.json.Array.init(allocator);
        var steps = std.mem.tokenizeAny(u8, steps_text, ", \t\r\n");
        while (steps.next()) |step| {
            // A step name that starts with `-` would be read as a `zig build` option.
            const target_flag = if (std.mem.eql(u8, target, "native")) null else try std.fmt.allocPrint(allocator, "-Dtarget={s}", .{target});
            defer if (target_flag) |flag| allocator.free(flag);
            var extra_buf: [1][]const u8 = undefined;
            const extra: []const []const u8 = if (target_flag) |flag| extra: {
                extra_buf[0] = flag;
                break :extra extra_buf[0..1];
            } else &.{};
            if (try shell_words.zigBuildStepCommand(allocator, step, extra)) |command| try commands.append(.{ .string = command });
        }
        var item = std.json.ObjectMap.empty;
        try item.put(allocator, "target", try ownedString(allocator, target));
        try item.put(allocator, "commands", .{ .array = commands });
        try item.put(allocator, "note", .{ .string = targetMatrixNote(target) });
        try matrix.append(.{ .object = item });
    }
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zig_target_matrix_plan" });
    try obj.put(allocator, "matrix", .{ .array = matrix });
    try obj.put(allocator, "resolution", .{ .string = "Use zig_matrix_check when you have concrete Zig binaries to execute; this tool only plans commands." });
    return .{ .object = obj };
}

/// Implements target matrix note workflow logic using caller-owned inputs.
pub fn targetMatrixNote(target: []const u8) []const u8 {
    if (std.mem.eql(u8, target, "native")) return "uses the active host target";
    if (std.mem.indexOf(u8, target, "windows") != null) return "may require avoiding host-only libc/system-library assumptions";
    if (std.mem.indexOf(u8, target, "wasm") != null) return "freestanding/web targets commonly need custom entrypoints and no OS APIs";
    if (std.mem.indexOf(u8, target, "linux") != null) return "Linux cross-target checks catch many libc and target-feature issues";
    if (std.mem.indexOf(u8, target, "macos") != null) return "macOS targets may require SDK availability for linked artifacts";
    return "generic cross-target check";
}

/// Builds the workspace symbol index and attaches cache status; when `query` is
/// given it also appends substring matches over indexed declaration names.
/// Returns an allocator-owned result object.
pub fn workspaceSymbolCacheValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, query: ?[]const u8, limit: usize) StaticProjectError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const index = try workspaceSymbolIndexValue(allocator, context, limit);
    const cache = if (context.analysis_cache) |analysis_cache|
        (analysis_cache.status() catch ports.StaticCacheStatus{})
    else
        ports.StaticCacheStatus{};

    var obj = switch (index) {
        .object => |o| o,
        else => return error.InvalidRequest,
    };
    try obj.put(allocator, "cache", try staticCacheStatusValue(allocator, cache));
    if (query) |text| try obj.put(allocator, "matches", try symbolCacheMatchesValue(allocator, .{ .object = obj }, text));
    return .{ .object = obj };
}

/// Scan coverage, `walk_errors` (directories the walk skipped), and
/// `partial_result`/`result_complete` for a result built from one scan.
fn putScanResultCoverage(allocator: std.mem.Allocator, obj: *std.json.ObjectMap, coverage: workspace_scans.ScanCoverage, skipped_files: usize) !void {
    try workspace_scans.putScanCoverage(allocator, obj, coverage);
    try obj.put(allocator, "walk_errors", .{ .integer = @intCast(coverage.unreadable_dir_count) });
    const partial = coverage.incomplete() or skipped_files > 0;
    try obj.put(allocator, "partial_result", .{ .bool = partial });
    try obj.put(allocator, "result_complete", .{ .bool = !partial });
}

/// Heuristic line-scan symbol index over up to `limit` workspace files in
/// path order; the scan coverage fields say whether the cap or an
/// unreadable directory left files out. Serializes into an allocator-owned
/// JSON value; allocation failures propagate.
pub fn workspaceSymbolIndexValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, limit: usize) ports.PortError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var files = std.json.Array.init(allocator);
    var total_decls: usize = 0;
    var total_imports: usize = 0;
    var scan = try context.workspace_scanner.scanZigFiles(allocator, .{
        .max_files = limit,
        .provenance = "static_analysis.workspace_symbol_cache",
    });
    defer scan.deinit(allocator);

    var seen: usize = 0;
    var skipped_files: usize = 0;
    for (scan.files) |file| {
        if (seen >= limit) break;
        const read = context.workspace_store.read(allocator, .{
            .path = file.path,
            .max_bytes = default_source_read_limit,
            .provenance = "static_analysis.workspace_symbol_cache",
        }) catch {
            skipped_files += 1;
            continue;
        };
        defer read.deinit(allocator);
        seen += 1;

        var decls = std.json.Array.init(allocator);
        var imports = std.json.Array.init(allocator);
        var lines = std.mem.splitScalar(u8, read.bytes, '\n');
        var line_no: usize = 1;
        while (lines.next()) |line| : (line_no += 1) {
            const trimmed = std.mem.trim(u8, line, " \t");
            if (zig_analysis.declKind(trimmed)) |kind| {
                total_decls += 1;
                var decl = std.json.ObjectMap.empty;
                try decl.put(allocator, "kind", .{ .string = kind });
                try decl.put(allocator, "name", if (declName(trimmed, kind)) |name| try ownedString(allocator, name) else .null);
                try decl.put(allocator, "line", .{ .integer = @intCast(line_no) });
                try decl.put(allocator, "public", .{ .bool = std.mem.startsWith(u8, trimmed, "pub ") });
                try decls.append(.{ .object = decl });
            }
            var pos: usize = 0;
            while (std.mem.indexOfPos(u8, line, pos, "@import(\"")) |hit| {
                const start = hit + "@import(\"".len;
                const end = std.mem.indexOfScalarPos(u8, line, start, '"') orelse break;
                total_imports += 1;
                try imports.append(try ownedString(allocator, line[start..end]));
                pos = end + 1;
            }
        }
        var file_obj = std.json.ObjectMap.empty;
        try file_obj.put(allocator, "file", try ownedString(allocator, file.path));
        try file_obj.put(allocator, "declarations", .{ .array = decls });
        try file_obj.put(allocator, "imports", .{ .array = imports });
        try files.append(.{ .object = file_obj });
    }
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zig_semantic_index_build" });
    try obj.put(allocator, "engine", .{ .string = "heuristic" });
    try obj.put(allocator, "files", .{ .array = files });
    try obj.put(allocator, "file_count", .{ .integer = @intCast(seen) });
    try obj.put(allocator, "declaration_count", .{ .integer = @intCast(total_decls) });
    try obj.put(allocator, "import_count", .{ .integer = @intCast(total_imports) });
    try obj.put(allocator, "skipped_files", .{ .integer = @intCast(skipped_files) });
    try putScanResultCoverage(allocator, &obj, workspace_scans.ScanCoverage.fromScan(limit, scan), skipped_files);
    return .{ .object = obj };
}

/// Serializes symbol cache matches fields into an allocator-owned JSON value; allocation failures propagate.
pub fn symbolCacheMatchesValue(allocator: std.mem.Allocator, index: std.json.Value, query: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const lower_query = try asciiLowerAllocLocal(allocator, query);
    defer allocator.free(lower_query);
    var matches = std.json.Array.init(allocator);
    const root = switch (index) {
        .object => |o| o,
        else => return .{ .array = matches },
    };
    const files = switch (root.get("files") orelse .null) {
        .array => |a| a,
        else => return .{ .array = matches },
    };
    for (files.items) |file_value| {
        const file_obj = switch (file_value) {
            .object => |o| o,
            else => continue,
        };
        const file = switch (file_obj.get("file") orelse .null) {
            .string => |s| s,
            else => continue,
        };
        const decls = switch (file_obj.get("declarations") orelse .null) {
            .array => |a| a,
            else => continue,
        };
        for (decls.items) |decl_value| {
            const decl_obj = switch (decl_value) {
                .object => |o| o,
                else => continue,
            };
            const name = switch (decl_obj.get("name") orelse .null) {
                .string => |s| s,
                else => continue,
            };
            const lower_name = try asciiLowerAllocLocal(allocator, name);
            defer allocator.free(lower_name);
            if (std.mem.indexOf(u8, lower_name, lower_query) == null) continue;
            var match = std.json.ObjectMap.empty;
            try match.put(allocator, "file", try ownedString(allocator, file));
            try match.put(allocator, "declaration", decl_value);
            try matches.append(.{ .object = match });
        }
    }
    return .{ .array = matches };
}

/// Serializes package cache doctor fields into an allocator-owned JSON value; allocation failures propagate.
pub fn packageCacheDoctorValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, timeout_ms: ?u64) StaticProjectError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var paths = std.json.Array.init(allocator);
    const names = [_][]const u8{ ".zig-cache", "zig-out", ".zigars-cache", "zig-pkg", "coverage" };
    for (names) |name| try paths.append(try cachePathStatusValue(allocator, context, name));

    var issues = std.json.Array.init(allocator);
    for (names) |name| {
        const tracked = gitTracksPath(allocator, context, name, timeout_ms) catch false;
        if (tracked) try issues.append(.{ .string = try std.fmt.allocPrint(allocator, "generated artifact path `{s}` is tracked by git", .{name}) });
    }
    if (context.workspace_store.read(allocator, .{
        .path = "build.zig.zon",
        .max_bytes = default_build_read_limit,
        .provenance = "static_analysis.package_cache_doctor",
    }) catch null) |read| {
        defer read.deinit(allocator);
        const deps = try dependencyInspectionValue(allocator, context, read.bytes);
        try issues.appendSlice(deps.object.get("issues").?.array.items);
    }
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zig_package_cache_doctor" });
    try obj.put(allocator, "paths", .{ .array = paths });
    try obj.put(allocator, "issues", .{ .array = issues });
    try obj.put(allocator, "resolution", .{ .string = "Cache directories should be workspace-local, ignored by git, and safe to delete/recreate when Zig package state becomes stale." });
    return .{ .object = obj };
}

/// Serializes test select fields into an allocator-owned JSON value; allocation failures propagate.
pub fn testSelectValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, files_text: ?[]const u8, symbols_text: ?[]const u8, limit: usize) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var files = std.ArrayList([]const u8).empty;
    defer {
        for (files.items) |value| allocator.free(value);
        files.deinit(allocator);
    }
    try appendPathTokens(allocator, &files, files_text);
    var symbols = std.ArrayList([]const u8).empty;
    defer {
        for (symbols.items) |value| allocator.free(value);
        symbols.deinit(allocator);
    }
    try appendPathTokens(allocator, &symbols, symbols_text);

    var commands = std.json.Array.init(allocator);
    var reasons = std.json.Array.init(allocator);
    for (files.items) |file| {
        if (std.mem.endsWith(u8, file, ".zig") and workspacePathExists(allocator, context, file)) {
            try appendUniqueCommand(allocator, &commands, try shell_words.pathCommand(allocator, "zig test", file));
            try reasons.append(.{ .string = try std.fmt.allocPrint(allocator, "{s}: touched Zig file", .{file}) });
        }
    }

    const map = try testMapValue(allocator, context, limit);
    const tests = map.object.get("tests") orelse .null;
    if (tests == .array) {
        for (tests.array.items) |test_value| {
            const test_obj = switch (test_value) {
                .object => |o| o,
                else => continue,
            };
            const test_file = switch (test_obj.get("file") orelse .null) {
                .string => |s| s,
                else => continue,
            };
            const name = switch (test_obj.get("name") orelse .null) {
                .string => |s| s,
                else => "",
            };
            for (symbols.items) |symbol| {
                if (std.mem.indexOf(u8, name, symbol) != null or std.mem.indexOf(u8, test_file, symbol) != null) {
                    var line: shell_words.CommandLine = try .init(allocator, "zig test");
                    errdefer line.deinit();
                    try line.path(test_file);
                    try line.raw("--test-filter");
                    try line.word(symbol);
                    try appendUniqueCommand(allocator, &commands, try line.toOwnedSlice());
                    try reasons.append(.{ .string = try std.fmt.allocPrint(allocator, "{s}: matched test name/file", .{symbol}) });
                }
            }
        }
    }
    try appendUniqueCommand(allocator, &commands, "zig build test");
    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zig_test_select" });
    try obj.put(allocator, "mode", .{ .string = "heuristic" });
    try obj.put(allocator, "commands", .{ .array = commands });
    try obj.put(allocator, "reasons", .{ .array = reasons });
    try obj.put(allocator, "fallback", .{ .string = "zig build test" });
    return .{ .object = obj };
}

/// `zig_api_check` mode=git body: diffs the `pub` declaration surface of two
/// source snapshots into added,
/// removed, and signature-changed sets, flagging `breaking_change_risk` when
/// anything was removed or changed. Returns an allocator-owned result object.
pub fn publicApiDiffValue(allocator: std.mem.Allocator, file: ?[]const u8, before: []const u8, after: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const before_decls = try publicDeclSnapshotValue(allocator, file, before);
    const after_decls = try publicDeclSnapshotValue(allocator, file, after);
    var added = std.json.Array.init(allocator);
    var removed = std.json.Array.init(allocator);
    var changed = std.json.Array.init(allocator);
    try comparePublicDecls(allocator, before_decls.array, after_decls.array, &added, &removed, &changed);

    var obj = std.json.ObjectMap.empty;
    errdefer obj.deinit(allocator);
    try obj.put(allocator, "kind", .{ .string = "zig_api_check" });
    try obj.put(allocator, "mode", .{ .string = "git" });
    if (file) |path| try obj.put(allocator, "file", try ownedString(allocator, path)) else try obj.put(allocator, "file", .null);
    try obj.put(allocator, "before", before_decls);
    try obj.put(allocator, "after", after_decls);
    try obj.put(allocator, "added", .{ .array = added });
    try obj.put(allocator, "removed", .{ .array = removed });
    try obj.put(allocator, "changed", .{ .array = changed });
    try obj.put(allocator, "breaking_change_risk", .{ .bool = removed.items.len > 0 or changed.items.len > 0 });
    return .{ .object = obj };
}

/// Diffs a file's public surface against a baseline. The "before" side defaults to
/// the git baseline ref (sandbox-resolved before `git show`) and the "after" side
/// to current workspace contents, unless the caller passes explicit text. Returns
/// an allocator-owned result object.
pub fn publicApiDiffFromWorkspaceValue(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: PublicApiDiffRequest) StaticProjectError!std.json.Value {
    const before_text = if (request.before) |text| text else try publicApiBaseline(allocator, context, request.file, request.baseline_ref);
    const after_text = if (request.after) |text| text else try publicApiCurrent(allocator, context, request.file);
    return publicApiDiffValue(allocator, request.file, before_text, after_text);
}

/// Serializes public decl snapshot fields into an allocator-owned JSON value; allocation failures propagate.
pub fn publicDeclSnapshotValue(allocator: std.mem.Allocator, file: ?[]const u8, contents: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var decls = std.json.Array.init(allocator);
    var lines = std.mem.splitScalar(u8, contents, '\n');
    var line_no: usize = 1;
    while (lines.next()) |line| : (line_no += 1) {
        const trimmed = std.mem.trim(u8, line, " \t");
        if (!std.mem.startsWith(u8, trimmed, "pub ")) continue;
        const kind = zig_analysis.declKind(trimmed) orelse continue;
        var obj = std.json.ObjectMap.empty;
        if (file) |path| try obj.put(allocator, "file", try ownedString(allocator, path)) else try obj.put(allocator, "file", .null);
        try obj.put(allocator, "line", .{ .integer = @intCast(line_no) });
        try obj.put(allocator, "kind", .{ .string = kind });
        try obj.put(allocator, "name", if (declName(trimmed, kind)) |name| try ownedString(allocator, name) else .null);
        try obj.put(allocator, "signature", try ownedString(allocator, trimmed));
        try decls.append(.{ .object = obj });
    }
    return .{ .array = decls };
}

/// Implements compare public decls workflow logic using caller-owned inputs.
pub fn comparePublicDecls(allocator: std.mem.Allocator, before: std.json.Array, after: std.json.Array, added: *std.json.Array, removed: *std.json.Array, changed: *std.json.Array) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    for (after.items) |after_decl| {
        const key = declKey(after_decl) orelse continue;
        const match = findDeclByKey(before, key);
        if (match) |before_decl| {
            if (!std.mem.eql(u8, declSignature(before_decl) orelse "", declSignature(after_decl) orelse "")) {
                var item = std.json.ObjectMap.empty;
                try item.put(allocator, "before", before_decl);
                try item.put(allocator, "after", after_decl);
                try changed.append(.{ .object = item });
            }
        } else {
            try added.append(after_decl);
        }
    }
    for (before.items) |before_decl| {
        const key = declKey(before_decl) orelse continue;
        if (findDeclByKey(after, key) == null) try removed.append(before_decl);
    }
}

/// Reports whether the requested workspace path exists.
pub fn workspacePathExists(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, path: []const u8) bool {
    const result = context.workspace_store.exists(allocator, .{
        .path = path,
        .provenance = "static_analysis.workspace_path_exists",
    }) catch return false;
    return result.exists;
}

/// Implements ascii lower alloc local workflow logic using caller-owned inputs.
pub fn asciiLowerAllocLocal(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    return std.ascii.allocLowerString(allocator, input);
}

/// Implements test name from line workflow logic using caller-owned inputs.
pub fn testNameFromLine(line: []const u8) ?[]const u8 {
    const rest = std.mem.trim(u8, line["test ".len..], " \t");
    if (rest.len == 0) return null;
    if (rest[0] == '"') return quotedString(rest);
    const end = std.mem.indexOfAny(u8, rest, " {(") orelse rest.len;
    return rest[0..end];
}

/// Serializes likely symbols from test name fields into an allocator-owned JSON value; allocation failures propagate.
pub fn likelySymbolsFromTestNameValue(allocator: std.mem.Allocator, name: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var symbols = std.json.Array.init(allocator);
    var tokens = std.mem.tokenizeAny(u8, name, " .:_-/\t\r\n\"");
    while (tokens.next()) |token| {
        if (token.len < 3) continue;
        if (std.ascii.isUpper(token[0])) try symbols.append(try ownedString(allocator, token));
    }
    return .{ .array = symbols };
}

/// Identity key for a declaration snapshot entry: its `name` field, or null.
pub fn declKey(value: std.json.Value) ?[]const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const obj = switch (value) {
        .object => |o| o,
        else => return null,
    };
    return switch (obj.get("name") orelse .null) {
        .string => |s| s,
        else => null,
    };
}

/// Signature string of a declaration snapshot entry: its `signature` field, or null.
pub fn declSignature(value: std.json.Value) ?[]const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const obj = switch (value) {
        .object => |o| o,
        else => return null,
    };
    return switch (obj.get("signature") orelse .null) {
        .string => |s| s,
        else => null,
    };
}

/// Finds decl by key data in the provided collection without taking ownership.
pub fn findDeclByKey(array: std.json.Array, key: []const u8) ?std.json.Value {
    for (array.items) |item| {
        if (declKey(item)) |candidate| {
            if (std.mem.eql(u8, candidate, key)) return item;
        }
    }
    return null;
}

/// Extracts the path portion from a porcelain status line.
pub fn statusLinePath(line: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, if (line.len > 3) line[3..] else "", " \t");
    if (std.mem.indexOf(u8, trimmed, " -> ")) |arrow| return trimmed[arrow + " -> ".len ..];
    return trimmed;
}

/// Appends path tokens data into caller-provided storage, propagating allocation failures.
pub fn appendPathTokens(allocator: std.mem.Allocator, list: *std.ArrayList([]const u8), text: ?[]const u8) !void {
    const raw = text orelse return;
    var tokens = std.mem.tokenizeAny(u8, raw, ", \t\r\n");
    while (tokens.next()) |token| try list.append(allocator, try allocator.dupe(u8, token));
}

/// Appends workspace format check command data into caller-provided storage, propagating allocation failures.
pub fn appendWorkspaceFormatCheckCommand(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, commands: *std.json.Array) !void {
    // Append in deterministic order so completion and snapshot output remain stable.
    const candidates = [_][]const u8{ "build.zig", "build.zig.zon", "src" };
    var command_text: std.ArrayList(u8) = .empty;
    defer command_text.deinit(allocator);
    try command_text.appendSlice(allocator, "zig fmt --check");
    var appended_path = false;
    for (candidates) |candidate| {
        if (!workspacePathExists(allocator, context, candidate)) continue;
        try command_text.print(allocator, " {s}", .{candidate});
        appended_path = true;
    }
    if (appended_path) try appendUniqueCommand(allocator, commands, command_text.items);
}

/// Implements git tracks path workflow logic using caller-owned inputs.
pub fn gitTracksPath(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, path: []const u8, timeout_ms: ?u64) StaticProjectError!bool {
    // Normalize and constrain path handling here before any downstream filesystem action.
    const runner = context.command_runner orelse return error.MissingCommandRunner;
    const result = runner.run(allocator, .{
        .argv = &.{ "git", "ls-files", "--error-unmatch", path },
        .cwd = context.workspace.root,
        .timeout_ms = timeout_ms,
        .provenance = "static_analysis.git_tracks_path",
    }) catch return false;
    defer result.deinit(allocator);
    return !result.effectiveTerm().failed();
}

/// Serializes static cache status fields into an allocator-owned JSON value; allocation failures propagate.
pub fn staticCacheStatusValue(allocator: std.mem.Allocator, cache: ports.StaticCacheStatus) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "cached", .{ .bool = cache.cached });
    try obj.put(allocator, "hits", .{ .integer = @intCast(cache.hits) });
    try obj.put(allocator, "refreshes", .{ .integer = @intCast(cache.refreshes) });
    try obj.put(allocator, "signature", .{ .integer = @intCast(cache.signature & @as(u64, std.math.maxInt(i64))) });
    try obj.put(allocator, "bytes_len", .{ .integer = @intCast(cache.bytes_len) });
    return .{ .object = obj };
}

/// Implements workspace relative workflow logic using caller-owned inputs.
fn workspaceRelative(root: []const u8, path: []const u8) []const u8 {
    if (std.mem.startsWith(u8, path, root)) {
        var rel = path[root.len..];
        while (std.mem.startsWith(u8, rel, "/")) rel = rel[1..];
        if (rel.len > 0) return rel;
    }
    return path;
}

/// Returns true when `ref` only contains characters valid in a git revision spec.
///
/// Rejecting other bytes keeps the caller-supplied ref from smuggling a second
/// `:` path component (or whitespace/control bytes) into the `<ref>:<path>`
/// argv token handed to `git show`.
fn validBaselineRef(ref: []const u8) bool {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (ref.len == 0) return false;
    for (ref) |c| {
        const ok = std.ascii.isAlphanumeric(c) or switch (c) {
            '_', '-', '.', '/', '~', '^', '@', '{', '}' => true,
            else => false,
        };
        if (!ok) return false;
    }
    return true;
}

/// Implements public api baseline workflow logic using caller-owned inputs.
///
/// `file` is a caller-controlled tool argument that becomes part of the
/// `<ref>:<path>` token passed to `git show`. Unlike `git show`'s own path
/// resolution (which would expose any blob tracked anywhere in an enclosing
/// repo), the path is first resolved through the workspace sandbox and reduced
/// to a workspace-relative path, matching the sandboxed `publicApiCurrent`
/// sibling. Any escape (`..`, absolute, symlink) or invalid ref fails closed to
/// an empty baseline rather than disclosing out-of-workspace content.
fn publicApiBaseline(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, file: ?[]const u8, baseline_ref: []const u8) StaticProjectError![]const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const requested = file orelse return "";
    const runner = context.command_runner orelse return "";
    if (!validBaselineRef(baseline_ref)) return "";
    const resolved = context.workspace_store.resolve(allocator, .{
        .path = requested,
        .provenance = "static_analysis.public_api_diff.baseline",
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return "",
    };
    defer resolved.deinit(allocator);
    const rel = workspaceRelative(context.workspace.root, resolved.path);
    const spec = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ baseline_ref, rel });
    const result = runner.run(allocator, .{
        .argv = &.{ "git", "show", spec },
        .cwd = context.workspace.root,
        .timeout_ms = 5000,
        .provenance = "static_analysis.public_api_diff.baseline",
    }) catch return "";
    defer result.deinit(allocator);
    if (result.effectiveTerm().failed()) return "";
    return allocator.dupe(u8, result.stdout);
}

/// Implements public api current workflow logic using caller-owned inputs.
fn publicApiCurrent(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, file: ?[]const u8) StaticProjectError![]const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const rel = file orelse return "";
    const read = context.workspace_store.read(allocator, .{
        .path = rel,
        .max_bytes = default_source_read_limit,
        .provenance = "static_analysis.public_api_diff.current",
    }) catch return "";
    defer read.deinit(allocator);
    return allocator.dupe(u8, read.bytes);
}

/// Splits shell-like argument text into owned tokens, honoring single/double
/// quotes and backslash escapes. A dangling escape or unterminated quote returns
/// InvalidArguments. The caller frees the slice and each element.
pub fn splitArgs(allocator: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var list: std.ArrayList([]const u8) = .empty;
    var current: std.ArrayList(u8) = .empty;
    errdefer {
        for (list.items) |arg| allocator.free(arg);
        list.deinit(allocator);
        current.deinit(allocator);
    }

    var quote: ?u8 = null;
    var escaping = false;
    var in_token = false;
    for (text) |c| {
        if (escaping) {
            try current.append(allocator, c);
            in_token = true;
            escaping = false;
            continue;
        }
        if (c == '\\') {
            escaping = true;
            in_token = true;
            continue;
        }
        if (quote) |q| {
            if (c == q) {
                quote = null;
            } else {
                try current.append(allocator, c);
            }
            in_token = true;
            continue;
        }
        switch (c) {
            '\'', '"' => {
                quote = c;
                in_token = true;
            },
            ' ', '\t', '\r', '\n' => {
                if (in_token) {
                    try finishArg(allocator, &list, &current);
                    in_token = false;
                }
            },
            else => {
                try current.append(allocator, c);
                in_token = true;
            },
        }
    }
    if (escaping or quote != null) return error.InvalidArguments;
    if (in_token) try finishArg(allocator, &list, &current);
    return list.toOwnedSlice(allocator);
}

/// Flushes the in-progress token buffer as the next owned argument in `list`.
fn finishArg(allocator: std.mem.Allocator, list: *std.ArrayList([]const u8), current: *std.ArrayList(u8)) !void {
    try list.ensureUnusedCapacity(allocator, 1);
    const arg = try current.toOwnedSlice(allocator);
    list.appendAssumeCapacity(arg);
}

/// Releases string list allocations; callers must not reuse freed items.
fn freeStringList(allocator: std.mem.Allocator, values: []const []const u8) void {
    for (values) |value| allocator.free(value);
    allocator.free(values);
}
