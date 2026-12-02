//! Zig release migration tables for `zig_io_migration_scan`.
//!
//! Each table maps source patterns of one Zig release to their replacement in
//! the next, with a confidence label (`exact` for mechanical renames,
//! `likely` where the shape usually changes, `manual_review` where the call
//! site must decide) and a verification command. The 0.16 -> 0.17 entries
//! were derived from the Zig 0.16.0 and 0.17.1 toolchain sources (BuiltinFn,
//! std.meta, std.lang.Type, std.mem.Allocator, std.zig.Ast, std.Build, the
//! `zig build` usage text, and the 0.17 `zig fmt` renderer, which rewrites
//! `@intFromEnum` and `@enumFromInt` by itself).
//!
//! Matching is line-based and pure: comments are masked everywhere, string
//! and character literal contents are masked for code patterns (quoted
//! identifiers such as `@"struct"` stay visible), multiline string lines
//! (`\\`) count as string content, and command-line flags are matched
//! anywhere outside comments because they live in string literals.
const std = @import("std");

const shell_words = @import("../shell_words.zig");
const parser_toolchain = @import("parser_toolchain.zig");

/// A supported migration between two adjacent Zig releases.
pub const Migration = enum {
    @"0.15-0.16",
    @"0.16-0.17",

    /// Serialized migration token.
    pub fn text(self: Migration) []const u8 {
        return @tagName(self);
    }

    /// The release the migration starts from.
    pub fn fromVersion(self: Migration) []const u8 {
        return switch (self) {
            .@"0.15-0.16" => "0.15",
            .@"0.16-0.17" => "0.16",
        };
    }

    /// The release the migration ends at.
    pub fn toVersion(self: Migration) []const u8 {
        return switch (self) {
            .@"0.15-0.16" => "0.16",
            .@"0.16-0.17" => "0.17",
        };
    }

    /// Parses a serialized migration token.
    pub fn parse(value: []const u8) ?Migration {
        return std.meta.stringToEnum(Migration, std.mem.trim(u8, value, " \t\r\n"));
    }

    /// The rule table of this migration.
    pub fn rules(self: Migration) []const Rule {
        return switch (self) {
            .@"0.15-0.16" => &rules_0_15_0_16,
            .@"0.16-0.17" => &rules_0_16_0_17,
        };
    }
};

/// Every migration token, oldest first (the `migration` argument enum).
pub const migration_names = [_][]const u8{ "0.15-0.16", "0.16-0.17" };

/// The default migration for a project and why it was chosen.
pub const Selection = struct {
    migration: Migration,
    /// `project_toolchain` (the migration ends at the project's release),
    /// `nearest_to_project_toolchain` (the project is outside the supported
    /// window), or `project_version_unknown` (the newest migration).
    reason: []const u8,
};

/// Chooses the migration that ends at the project's Zig release: 0.15-0.16
/// for a 0.16 project (and older), 0.16-0.17 for a 0.17 project (and newer
/// or unknown).
pub fn defaultFor(project_version: ?[]const u8) Selection {
    const unknown: Selection = .{ .migration = .@"0.16-0.17", .reason = "project_version_unknown" };
    const minor = parser_toolchain.parseMajorMinor(project_version orelse return unknown) orelse return unknown;
    if (minor[0] == 0 and minor[1] == 16) return .{ .migration = .@"0.15-0.16", .reason = "project_toolchain" };
    if (minor[0] == 0 and minor[1] == 17) return .{ .migration = .@"0.16-0.17", .reason = "project_toolchain" };
    if (minor[0] == 0 and minor[1] < 16) return .{ .migration = .@"0.15-0.16", .reason = "nearest_to_project_toolchain" };
    return .{ .migration = .@"0.16-0.17", .reason = "nearest_to_project_toolchain" };
}

/// How mechanical a replacement is.
pub const Confidence = enum {
    exact,
    likely,
    manual_review,

    /// Serialized confidence token.
    pub fn text(self: Confidence) []const u8 {
        return @tagName(self);
    }
};

/// What kind of change a rule describes.
pub const Kind = enum {
    renamed,
    removed,
    reshaped,
    deprecated,
    build_cli,

    /// Serialized kind token.
    pub fn text(self: Kind) []const u8 {
        return @tagName(self);
    }
};

/// Needles matched in comment- and string-masked code at identifier boundaries.
pub const CodeMatch = struct {
    needles: []const []const u8,
    /// Skip the line when the masked code also contains this text (already migrated).
    unless: ?[]const u8 = null,
};

/// How a rule finds sites on one line.
pub const Matcher = union(enum) {
    code: CodeMatch,
    /// Needles matched anywhere outside comments, string literals included.
    text: []const []const u8,
    /// The binary `**` array/string repetition operator.
    repetition_operator,
};

/// One migration rule.
pub const Rule = struct {
    id: []const u8,
    /// Human-readable pattern reported with each finding.
    pattern: []const u8,
    matcher: Matcher,
    replacement: []const u8,
    confidence: Confidence,
    kind: Kind,
    note: []const u8,
    /// Verification command; `{file}` stands for the finding's file.
    verify_with: []const u8,
    /// Whether the target release's `zig fmt` rewrites the site by itself.
    fmt_auto_migrates: bool = false,
};

/// Zig 0.15 -> 0.16 std.io/std.Io migration table.
pub const rules_0_15_0_16 = [_]Rule{
    ioRule("io_stdout_writer", "std.io.getStdOut().writer()", "std.fs.File.stdout().writer(&buffer)", .likely, "Zig 0.16 writer construction generally requires caller-owned buffers; verify the exact buffer lifetime."),
    ioRule("io_stderr_writer", "std.io.getStdErr().writer()", "std.fs.File.stderr().writer(&buffer)", .likely, "stderr writer APIs moved toward std.Io/file-backed writers with explicit buffers."),
    ioRule("io_stdin_reader", "std.io.getStdIn().reader()", "std.fs.File.stdin().reader(&buffer)", .likely, "stdin reader APIs moved toward std.Io/file-backed readers with explicit buffers."),
    ioRule("io_buffered_writer", "std.io.bufferedWriter", "std.Io.Writer buffered/file writer APIs", .manual_review, "Buffered IO changed shape; migrate with the compiler and tests because buffer ownership is call-site specific."),
    ioRule("io_buffered_reader", "std.io.bufferedReader", "std.Io.Reader buffered/file reader APIs", .manual_review, "Buffered reader migration depends on source lifetime and read strategy."),
    ioRule("io_fixed_buffer_stream", "std.io.fixedBufferStream", "std.Io.Reader/Writer fixed-buffer helpers", .manual_review, "Fixed-buffer stream replacements depend on whether the call site reads, writes, or seeks."),
    ioRule("io_any_writer", "std.io.AnyWriter", "std.Io.Writer", .exact, "The public type moved into the std.Io namespace."),
    ioRule("io_any_reader", "std.io.AnyReader", "std.Io.Reader", .exact, "The public type moved into the std.Io namespace."),
    ioRule("io_writer", "std.io.Writer", "std.Io.Writer", .likely, "Generic writer APIs changed; verify concrete aliases and buffer requirements."),
    ioRule("io_reader", "std.io.Reader", "std.Io.Reader", .likely, "Generic reader APIs changed; verify concrete aliases and buffer requirements."),
};

/// Builds one std.io rule: a single code needle verified by the test suite.
fn ioRule(comptime id: []const u8, comptime pattern: []const u8, replacement: []const u8, confidence: Confidence, note: []const u8) Rule {
    return .{
        .id = id,
        .pattern = pattern,
        .matcher = .{ .code = .{ .needles = &.{pattern} } },
        .replacement = replacement,
        .confidence = confidence,
        .kind = .reshaped,
        .note = note,
        .verify_with = "zig build test",
    };
}

/// Zig 0.16 -> 0.17 migration table.
pub const rules_0_16_0_17 = [_]Rule{
    .{
        .id = "repetition_operator",
        .pattern = "**",
        .matcher = .repetition_operator,
        .replacement = "@splat(value) with an array result type, e.g. `const a: [N]T = @splat(x);`",
        .confidence = .likely,
        .kind = .removed,
        .note = "Zig 0.17 removed the ** array/string repetition operator and rejects it at parse time. A one-element array becomes @splat; repeated strings or multi-element arrays must be spelled out or built in a comptime block.",
        .verify_with = "zig ast-check {file}",
    },
    .{
        .id = "int_from_enum",
        .pattern = "@intFromEnum(",
        .matcher = .{ .code = .{ .needles = &.{"@intFromEnum("} } },
        .replacement = "@backingInt(",
        .confidence = .exact,
        .kind = .renamed,
        .note = "Zig 0.17 keeps @intFromEnum only as a deprecated alias (to be removed before 0.18); @backingInt also accepts packed structs. Zig 0.17 `zig fmt` rewrites it automatically.",
        .verify_with = "zig fmt --check {file}",
        .fmt_auto_migrates = true,
    },
    .{
        .id = "enum_from_int",
        .pattern = "@enumFromInt(",
        .matcher = .{ .code = .{ .needles = &.{"@enumFromInt("} } },
        .replacement = "@fromBackingInt(@intCast(x))",
        .confidence = .exact,
        .kind = .renamed,
        .note = "Zig 0.17 keeps @enumFromInt only as a deprecated alias. @fromBackingInt needs an operand of the backing integer type, so Zig 0.17 `zig fmt` rewrites @enumFromInt(x) to @fromBackingInt(@intCast(x)); drop the @intCast where the operand already has that type.",
        .verify_with = "zig fmt --check {file}",
        .fmt_auto_migrates = true,
    },
    .{
        .id = "std_meta_fields",
        .pattern = "std.meta.fields(",
        .matcher = .{ .code = .{ .needles = &.{"std.meta.fields("} } },
        .replacement = "std.meta.fieldNames(T) for names, or @typeInfo(T).<kind>.field_names with field_types and field_attrs",
        .confidence = .manual_review,
        .kind = .removed,
        .note = "Zig 0.17 removed std.meta.fields: type info stores parallel arrays instead of field structs, so loops over f.name and f.type become loops over field_names and field_types.",
        .verify_with = "zig build test",
    },
    .{
        .id = "type_info_fields",
        .pattern = ".@\"struct\".fields / .@\"union\".fields / .@\"enum\".fields",
        .matcher = .{ .code = .{ .needles = &.{ ".@\"struct\".fields", ".@\"union\".fields", ".@\"enum\".fields" } } },
        .replacement = ".field_names, .field_types, and .field_attrs (enums: .field_names and .field_values)",
        .confidence = .manual_review,
        .kind = .reshaped,
        .note = "Zig 0.17 type info for containers holds parallel arrays; per-field structs no longer exist.",
        .verify_with = "zig build test",
    },
    .{
        .id = "type_info_decls",
        .pattern = ".@\"struct\".decls / .@\"union\".decls / .@\"enum\".decls / .@\"opaque\".decls",
        .matcher = .{ .code = .{ .needles = &.{ ".@\"struct\".decls", ".@\"union\".decls", ".@\"enum\".decls", ".@\"opaque\".decls" } } },
        .replacement = ".decl_names (a slice of names)",
        .confidence = .likely,
        .kind = .reshaped,
        .note = "Zig 0.17 replaced the decls slice of Declaration structs with decl_names; use the name directly instead of decl.name.",
        .verify_with = "zig build test",
    },
    .{
        .id = "std_meta_declarations",
        .pattern = "std.meta.declarations(",
        .matcher = .{ .code = .{ .needles = &.{"std.meta.declarations("} } },
        .replacement = "std.meta.declarations(T) now yields names: use `decl` where the code used `decl.name`",
        .confidence = .likely,
        .kind = .reshaped,
        .note = "Zig 0.17 std.meta.declarations returns []const [:0]const u8 instead of Declaration structs.",
        .verify_with = "zig build test",
    },
    .{
        .id = "fn_type_info_params",
        .pattern = ".@\"fn\".params",
        .matcher = .{ .code = .{ .needles = &.{".@\"fn\".params"} } },
        .replacement = ".@\"fn\".param_types (null for generic parameters) and .@\"fn\".param_attrs",
        .confidence = .likely,
        .kind = .reshaped,
        .note = "Zig 0.17 function type info holds param_types[i] (was params[i].type) and param_attrs[i].@\"noalias\" (was params[i].is_noalias); calling_convention and is_var_args moved to .attrs.@\"callconv\" and .attrs.varargs.",
        .verify_with = "zig build test",
    },
    .{
        .id = "removed_type_info_types",
        .pattern = "Type.StructField / Type.UnionField / Type.EnumField / Type.Declaration / Type.Fn.Param",
        .matcher = .{ .code = .{ .needles = &.{ "Type.StructField", "Type.UnionField", "Type.EnumField", "Type.Declaration", "Type.Fn.Param" } } },
        .replacement = "parallel type-info arrays; @Struct, @Union, and @Fn take std.lang.Type.Struct.FieldAttributes, Union.FieldAttributes, and Fn.ParamAttributes",
        .confidence = .manual_review,
        .kind = .removed,
        .note = "Zig 0.17 removed std.builtin.Type.StructField, UnionField, EnumField, Declaration, and Fn.Param.",
        .verify_with = "zig build test",
    },
    .{
        .id = "allocator_dupe_z",
        .pattern = ".dupeZ(",
        .matcher = .{ .code = .{ .needles = &.{".dupeZ("} } },
        .replacement = ".dupeSentinel(u8, s, 0)",
        .confidence = .exact,
        .kind = .removed,
        .note = "Zig 0.17 removed Allocator.dupeZ; allocator.dupeZ(u8, s) becomes allocator.dupeSentinel(u8, s, 0).",
        .verify_with = "zig build test",
    },
    .{
        .id = "ast_parse_mode",
        .pattern = "Ast.parse(gpa, source, .zig)",
        .matcher = .{ .code = .{ .needles = &.{"Ast.parse("}, .unless = ".mode" } },
        .replacement = "std.zig.Ast.parse(gpa, source, .{ .mode = .zig })",
        .confidence = .likely,
        .kind = .reshaped,
        .note = "Zig 0.17 std.zig.Ast.parse takes ParseOptions instead of a bare Mode.",
        .verify_with = "zig build test",
    },
    .{
        .id = "build_args_passthru",
        .pattern = "if (b.args) |args| run.addArgs(args)",
        .matcher = .{ .code = .{ .needles = &.{"b.args"} } },
        .replacement = "run.addPassthruArgs();",
        .confidence = .likely,
        .kind = .removed,
        .note = "Zig 0.17 removed std.Build.args; run.addPassthruArgs() forwards the arguments after `zig build <step> --`.",
        .verify_with = "zig build --help",
    },
    .{
        .id = "c_import",
        .pattern = "@cImport(",
        .matcher = .{ .code = .{ .needles = &.{"@cImport("} } },
        .replacement = "a build.zig translate-c module: b.addTranslateC(...).createModule(), then @import it",
        .confidence = .manual_review,
        .kind = .removed,
        .note = "Zig 0.17 removed @cImport, @cInclude, @cDefine, and @cUndef (absent from its std/zig/BuiltinFn.zig).",
        .verify_with = "zig ast-check {file}",
    },
    .{
        .id = "std_builtin_namespace",
        .pattern = "std.builtin.",
        .matcher = .{ .code = .{ .needles = &.{"std.builtin."} } },
        .replacement = "std.lang.",
        .confidence = .exact,
        .kind = .deprecated,
        .note = "Zig 0.17 renamed std.builtin to std.lang and keeps std.builtin only as a deprecated alias to be removed after 0.17.0.",
        .verify_with = "zig build test",
    },
    .{
        .id = "zig_lib_dir_flag",
        .pattern = "--zig-lib-dir",
        .matcher = .{ .text = &.{"--zig-lib-dir"} },
        .replacement = "--zig-lib=<path> (or the ZIG_LIB_DIR environment variable)",
        .confidence = .exact,
        .kind = .build_cli,
        .note = "Zig 0.17 `zig build` rejects --zig-lib-dir.",
        .verify_with = "zig build --help",
    },
    .{
        .id = "global_cache_dir_flag",
        .pattern = "--global-cache-dir",
        .matcher = .{ .text = &.{"--global-cache-dir"} },
        .replacement = "the ZIG_GLOBAL_CACHE_DIR environment variable",
        .confidence = .likely,
        .kind = .build_cli,
        .note = "Zig 0.17 `zig build` no longer accepts --global-cache-dir; `zig env` lists ZIG_GLOBAL_CACHE_DIR.",
        .verify_with = "zig build --help",
    },
    .{
        .id = "build_runner_flag",
        .pattern = "--build-runner",
        .matcher = .{ .text = &.{"--build-runner"} },
        .replacement = "remove the flag",
        .confidence = .manual_review,
        .kind = .build_cli,
        .note = "Zig 0.17 `zig build` no longer accepts --build-runner.",
        .verify_with = "zig build --help",
    },
};

/// Notes reported with every scan of a migration.
pub fn migrationNotes(migration: Migration) []const []const u8 {
    return switch (migration) {
        .@"0.15-0.16" => &.{},
        .@"0.16-0.17" => &.{
            "Zig 0.17 `zig fmt` rewrites @intFromEnum(x) to @backingInt(x) and @enumFromInt(x) to @fromBackingInt(@intCast(x)) by itself: run `zig fmt .` with Zig 0.17 before editing those sites by hand.",
            "Command-line flag rules only see .zig sources; also check CI scripts, Makefiles, and docs for --zig-lib-dir, --global-cache-dir, and --build-runner.",
        },
    };
}

/// Operand kind left of a `**` operator.
pub const RepetitionOperand = enum {
    array_literal,
    string_literal,
    other,
};

/// One `**` site; slices borrow the scanned line.
pub const RepetitionSite = struct {
    /// Zero-based byte offset of the operator.
    offset: usize,
    operand: RepetitionOperand,
    /// For array literals: whether the literal has exactly one element.
    single_element: bool = false,
    /// `T` of a `[_]T{...}` literal, when simple.
    element_type: ?[]const u8 = null,
    /// The single element's source text.
    element: ?[]const u8 = null,
    /// The repeat count's source text, when a simple token.
    count: ?[]const u8 = null,
};

/// One rule hit on one line.
pub const LineMatch = struct {
    rule: *const Rule,
    /// One-based column of the matched text.
    column: usize,
    /// The needle or operator that matched.
    matched: []const u8,
    replacement: []const u8,
    confidence: Confidence,
    /// Owned by the caller's allocator when true.
    owns_replacement: bool = false,

    /// Frees an owned replacement.
    pub fn deinit(self: LineMatch, allocator: std.mem.Allocator) void {
        if (self.owns_replacement) allocator.free(self.replacement);
    }
};

/// Appends every rule of `rules` that matches `line` (each at most once, in
/// rule order) to `out`. Matches own synthesized replacements; on error the
/// matches appended by this call are freed and removed.
pub fn matchLine(allocator: std.mem.Allocator, rules: []const Rule, line: []const u8, out: *std.ArrayList(LineMatch)) !void {
    const code = try allocator.alloc(u8, line.len);
    defer allocator.free(code);
    maskLine(code, line, .code);
    const text = try allocator.alloc(u8, line.len);
    defer allocator.free(text);
    maskLine(text, line, .comments);

    const start_len = out.items.len;
    errdefer {
        for (out.items[start_len..]) |match| match.deinit(allocator);
        out.shrinkRetainingCapacity(start_len);
    }
    for (rules) |*rule| {
        switch (rule.matcher) {
            .code => |code_match| {
                if (code_match.unless) |unless| if (std.mem.indexOf(u8, code, unless) != null) continue;
                const hit = findNeedle(code, code_match.needles) orelse continue;
                try out.append(allocator, .{ .rule = rule, .column = hit.offset + 1, .matched = hit.needle, .replacement = rule.replacement, .confidence = rule.confidence });
            },
            .text => |needles| {
                const hit = findNeedle(text, needles) orelse continue;
                try out.append(allocator, .{ .rule = rule, .column = hit.offset + 1, .matched = hit.needle, .replacement = rule.replacement, .confidence = rule.confidence });
            },
            .repetition_operator => {
                const site = findRepetitionOperator(code, line) orelse continue;
                const suggestion = try repetitionSuggestion(allocator, rule.*, site);
                errdefer if (suggestion.owned) allocator.free(suggestion.replacement);
                try out.append(allocator, .{
                    .rule = rule,
                    .column = site.offset + 1,
                    .matched = "**",
                    .replacement = suggestion.replacement,
                    .confidence = suggestion.confidence,
                    .owns_replacement = suggestion.owned,
                });
            },
        }
    }
}

/// Builds the caller-owned verification command for a rule and file. The
/// file name comes from the scanned checkout, so it is substituted as one
/// quoted shell word (see shell_words.quotePathOperand): a file named
/// `x$(touch pwned).zig` yields `zig fmt --check 'x$(touch pwned).zig'`.
pub fn verificationCommand(allocator: std.mem.Allocator, rule: Rule, file: []const u8) ![]u8 {
    const operand = try shell_words.quotePathOperand(allocator, file);
    defer allocator.free(operand);
    return std.mem.replaceOwned(u8, allocator, rule.verify_with, "{file}", operand);
}

const Hit = struct { offset: usize, needle: []const u8 };

/// Finds the first needle occurrence that sits on identifier boundaries.
fn findNeedle(haystack: []const u8, needles: []const []const u8) ?Hit {
    var best: ?Hit = null;
    for (needles) |needle| {
        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, haystack, pos, needle)) |index| : (pos = index + 1) {
            if (!onBoundary(haystack, index, needle)) continue;
            if (best == null or index < best.?.offset) best = .{ .offset = index, .needle = needle };
            break;
        }
    }
    return best;
}

/// True when a needle that starts or ends with an identifier character is
/// not glued to a neighboring identifier character.
fn onBoundary(haystack: []const u8, index: usize, needle: []const u8) bool {
    if (needle.len == 0) return false;
    if (isIdentChar(needle[0]) and index > 0 and isIdentChar(haystack[index - 1])) return false;
    const end = index + needle.len;
    if (isIdentChar(needle[needle.len - 1]) and end < haystack.len and isIdentChar(haystack[end])) return false;
    return true;
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// What `maskLine` keeps.
pub const MaskMode = enum {
    /// Blank comments, string and character literal contents, and multiline
    /// string lines; keep quote delimiters and quoted identifiers.
    code,
    /// Blank comments only.
    comments,
};

/// Writes a same-length masked copy of `line` into `out`.
pub fn maskLine(out: []u8, line: []const u8, mode: MaskMode) void {
    std.debug.assert(out.len == line.len);
    @memcpy(out, line);
    const trimmed = std.mem.trimStart(u8, line, " \t");
    if (std.mem.startsWith(u8, trimmed, "\\\\")) {
        if (mode == .code) @memset(out[line.len - trimmed.len ..], ' ');
        return;
    }
    var i: usize = 0;
    while (i < line.len) {
        const c = line[i];
        if (c == '/' and i + 1 < line.len and line[i + 1] == '/') {
            @memset(out[i..], ' ');
            return;
        }
        if (c == '\\' and i + 1 < line.len and line[i + 1] == '\\') {
            // A multiline string literal runs to the end of the line.
            if (mode == .code) @memset(out[i..], ' ');
            return;
        }
        if (c == '"' or c == '\'') {
            const quoted_identifier = c == '"' and i > 0 and line[i - 1] == '@';
            const end = literalEnd(line, i);
            if (mode == .code and !quoted_identifier and end > i + 1) {
                const content_end = if (end <= line.len and line[end - 1] == c and end - 1 > i) end - 1 else end;
                @memset(out[i + 1 .. content_end], ' ');
            }
            i = end;
            continue;
        }
        i += 1;
    }
}

/// Returns the index just past the literal that opens at `start` (or the
/// line end when it is unterminated), honoring backslash escapes.
fn literalEnd(line: []const u8, start: usize) usize {
    const quote = line[start];
    var i = start + 1;
    while (i < line.len) : (i += 1) {
        if (line[i] == '\\') {
            i += 1;
            continue;
        }
        if (line[i] == quote) return i + 1;
    }
    return line.len;
}

/// Finds the first binary `**` operator in a code-masked line, telling it
/// apart from pointer-to-pointer types (`**T`, `[]**T`, `fn f() **T`).
/// `raw` is the unmasked line, used for operand text.
pub fn findRepetitionOperator(code: []const u8, raw: []const u8) ?RepetitionSite {
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, code, pos, "**")) |index| {
        pos = index + 2;
        if (index > 0 and code[index - 1] == '*') continue;
        if (index + 2 < code.len and code[index + 2] == '*') continue;
        var left = index;
        while (left > 0 and (code[left - 1] == ' ' or code[left - 1] == '\t')) left -= 1;
        if (left == 0) continue;
        const prev = code[left - 1];
        const space_before = left < index;
        const space_after = index + 2 >= code.len or code[index + 2] == ' ' or code[index + 2] == '\t';
        const deref = (prev == '*' or prev == '?') and left >= 2 and code[left - 2] == '.';
        const operand_end = isIdentChar(prev) or prev == ')' or prev == ']' or prev == '}' or prev == '"' or prev == '\'' or deref;
        if (!operand_end) continue;
        // `fn f() **T` and `= **T`-style prefixes: the operator hugs its right operand only.
        if (space_before and !space_after) continue;
        // `[]**T` and `[*]**T`: a pointer prefix glued to a slice or pointer type.
        if (!space_before and !space_after and prev == ']') continue;

        var site: RepetitionSite = .{ .offset = index, .operand = .other, .count = countToken(raw, index + 2) };
        if (prev == '"') {
            site.operand = .string_literal;
        } else if (prev == '}') {
            site.operand = .array_literal;
            describeArrayLiteral(code, raw, left - 1, &site);
        }
        return site;
    }
    return null;
}

/// Reads a simple count token (identifier, number, or dotted name) after `start`.
fn countToken(raw: []const u8, start: usize) ?[]const u8 {
    var i = start;
    while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t')) i += 1;
    const token_start = i;
    while (i < raw.len and (isIdentChar(raw[i]) or raw[i] == '.')) i += 1;
    if (i == token_start) return null;
    return raw[token_start..i];
}

/// Fills element-count, element, and element-type details of the array
/// literal whose closing brace is at `close`.
fn describeArrayLiteral(code: []const u8, raw: []const u8, close: usize, site: *RepetitionSite) void {
    var depth: usize = 0;
    var top_level_commas: usize = 0;
    var i = close;
    const open = while (i > 0) {
        i -= 1;
        switch (code[i]) {
            '}', ')', ']' => depth += 1,
            '{', '(', '[' => {
                if (depth == 0) {
                    if (code[i] == '{') break i;
                    return;
                }
                depth -= 1;
            },
            ',' => if (depth == 0) {
                top_level_commas += 1;
            },
            else => {},
        }
    } else return;
    const element = std.mem.trim(u8, raw[open + 1 .. close], " \t,");
    const trailing_comma = std.mem.endsWith(u8, std.mem.trimEnd(u8, raw[open + 1 .. close], " \t"), ",");
    const element_count = if (element.len == 0) 0 else top_level_commas + 1 - @intFromBool(trailing_comma);
    site.single_element = element_count == 1;
    if (site.single_element) site.element = element;

    // Element type of a `[_]T{...}` literal: the text between `[_]` and `{`.
    const prefix = std.mem.trimEnd(u8, raw[0..open], " \t");
    var type_start = prefix.len;
    while (type_start > 0 and (isIdentChar(prefix[type_start - 1]) or prefix[type_start - 1] == '.')) type_start -= 1;
    if (type_start >= 3 and std.mem.eql(u8, prefix[type_start - 3 .. type_start], "[_]") and type_start < prefix.len) {
        site.element_type = prefix[type_start..];
    }
}

const Suggestion = struct {
    replacement: []const u8,
    confidence: Confidence,
    owned: bool = false,
};

/// Picks the `**` replacement for one site: a concrete `@as([N]T, @splat(x))`
/// when the literal is a simple one-element `[_]T{x} ** N`.
fn repetitionSuggestion(allocator: std.mem.Allocator, rule: Rule, site: RepetitionSite) !Suggestion {
    return switch (site.operand) {
        .array_literal => if (site.single_element) single: {
            if (site.element_type != null and site.count != null and site.element != null) {
                break :single .{
                    .replacement = try std.fmt.allocPrint(allocator, "@as([{s}]{s}, @splat({s}))", .{ site.count.?, site.element_type.?, site.element.? }),
                    .confidence = .likely,
                    .owned = true,
                };
            }
            break :single .{ .replacement = rule.replacement, .confidence = .likely };
        } else .{
            .replacement = "spell the repeated elements out, or build the array in a comptime block (@splat repeats only one element)",
            .confidence = .manual_review,
        },
        .string_literal => .{
            .replacement = "spell the repeated string out in full, or build it in a comptime block",
            .confidence = .manual_review,
        },
        .other => .{
            .replacement = "@splat(x) for a repeated one-element array; otherwise spell the array out or build it in a comptime block",
            .confidence = .manual_review,
        },
    };
}
