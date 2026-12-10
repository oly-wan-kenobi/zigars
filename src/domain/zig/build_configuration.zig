//! Parser for the build configuration that Zig 0.17+ prints with
//! `zig build --print-configuration`.
//!
//! Zig 0.17 split `zig build` into a configure phase (the project's build.zig
//! runs and records a binary `std.Build.Configuration`) and a make phase.
//! `--print-configuration` renders that configuration as ZON and exits before
//! the make phase, so it reports the real step graph the compiler resolved:
//! every step with its owner package, dependency edges, top-level step
//! descriptions, compile-step kinds and root names, and the project's `-D`
//! options. It does not print module tables (compile steps only carry a
//! `root_module` index).
//!
//! The ZON is walked through `std.zig.Ast` (zon mode) and `std.zig.ZonGen`
//! rather than `std.zon.parse` into a fixed type: per-tag `extended` payloads
//! vary between steps and are expected to grow between Zig releases, so only
//! the fields zigars reports are read and everything else is ignored. Pure:
//! no IO. Results are allocated with the caller's allocator and are meant for
//! an arena; the intermediate AST and ZOIR are freed before returning.
const std = @import("std");
const parser_toolchain = @import("parser_toolchain.zig");
const syntax_nesting = @import("syntax_nesting.zig");

const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Zoir = std.zig.Zoir;
const ZonGen = std.zig.ZonGen;

/// Flag that prints the configuration as ZON (Zig 0.17 and newer).
pub const print_flag = "--print-configuration";

/// Most steps read from one configuration; the rest are dropped and the
/// result is flagged `steps_truncated`.
pub const max_steps: usize = 20_000;

/// Options added by `standardTargetOptions` and `standardOptimizeOption`.
pub const standard_option_names = [_][]const u8{ "target", "cpu", "ofmt", "dynamic-linker", "optimize" };

/// Errors returned by `parse`.
pub const ParseError = Allocator.Error || error{
    /// The text is not valid ZON.
    InvalidZon,
    /// The ZON parsed but is not shaped like a build configuration.
    UnexpectedShape,
    /// The text nests too deeply to hand to the recursive in-process parser.
    NestingTooDeep,
};

/// Package that declared a step: the root project or a dependency.
pub const Owner = union(enum) {
    root,
    /// Package index inside the configuration (dependencies are not named in
    /// the printed configuration).
    dependency: u32,

    /// Serialized owner kind (`root` or `dependency`).
    pub fn kindName(self: Owner) []const u8 {
        return @tagName(self);
    }
};

/// Compile-step payload.
pub const Compile = struct {
    /// `exe`, `lib`, `obj`, `test`, or `test_obj` (the compiler's tag name).
    kind: []const u8,
    root_name: []const u8,
    root_module: ?u32 = null,
};

/// One configured step.
pub const Step = struct {
    index: u32,
    name: []const u8,
    /// Step tag such as `top_level`, `compile`, `run`, `install_artifact`.
    tag: []const u8,
    owner: Owner,
    deps: []const u32,
    /// Top-level step description.
    description: ?[]const u8 = null,
    compile: ?Compile = null,
    /// Compile step whose artifact a run step executes.
    producer: ?u32 = null,

    /// True for `b.step(...)` steps that `zig build <name>` can select.
    pub fn isTopLevel(self: Step) bool {
        return std.mem.eql(u8, self.tag, "top_level");
    }
};

/// A named top-level step (`zig build <name>`).
pub const TopLevelStep = struct {
    name: []const u8,
    step: u32,
};

/// One `-D` option declared by the build script or the standard options.
pub const Option = struct {
    name: []const u8,
    description: []const u8,
    /// `bool`, `int`, `float`, `enum`, `enum_list`, `string`, `list`,
    /// `build_id`, `lazy_path`, or `lazy_path_list`.
    type_name: []const u8,

    /// True for the options `standardTargetOptions`/`standardOptimizeOption` add.
    pub fn isStandard(self: Option) bool {
        for (standard_option_names) |name| {
            if (std.mem.eql(u8, name, self.name)) return true;
        }
        return false;
    }
};

/// A file dependency the configure phase observed.
pub const PathDep = struct {
    base: []const u8,
    sub: []const u8,
};

/// A system integration (`-fsys=`) and whether it is enabled.
pub const SystemIntegration = struct {
    name: []const u8,
    status: []const u8,
};

/// The resolved build configuration.
pub const Configuration = struct {
    default_step: ?u32 = null,
    top_level_steps: []const TopLevelStep = &.{},
    steps: []const Step = &.{},
    /// Steps in the printed configuration, including any dropped past `max_steps`.
    step_count: usize = 0,
    steps_truncated: bool = false,
    options: []const Option = &.{},
    search_prefixes: []const []const u8 = &.{},
    path_deps: []const PathDep = &.{},
    unlazy_deps: []const []const u8 = &.{},
    system_integrations: []const SystemIntegration = &.{},

    /// Returns the step at `index`, or null when it is out of range.
    pub fn step(self: Configuration, index: u32) ?Step {
        if (index >= self.steps.len) return null;
        return self.steps[index];
    }

    /// Name of the step at `index`, or null when it is out of range.
    pub fn stepName(self: Configuration, index: u32) ?[]const u8 {
        const found = self.step(index) orelse return null;
        return found.name;
    }

    /// Name of the default top-level step (`zig build` with no step).
    pub fn defaultStepName(self: Configuration) ?[]const u8 {
        return self.stepName(self.default_step orelse return null);
    }

    /// Marks every step reachable from `start` (inclusive) through
    /// dependency edges in `seen`, which must have one slot per step.
    /// Out-of-range edges are skipped; `allocator` holds the work stack.
    pub fn markReachable(self: Configuration, allocator: Allocator, start: u32, seen: []bool) Allocator.Error!void {
        std.debug.assert(seen.len == self.steps.len);
        if (start >= self.steps.len) return;
        var stack: std.ArrayList(u32) = .empty;
        defer stack.deinit(allocator);
        try stack.append(allocator, start);
        while (stack.pop()) |current| {
            if (seen[current]) continue;
            seen[current] = true;
            for (self.steps[current].deps) |dep| {
                if (dep < self.steps.len and !seen[dep]) try stack.append(allocator, dep);
            }
        }
    }

    /// Index of the install-artifact step that installs the compile step
    /// `compile_index`, or null when the artifact is never installed. The
    /// first dependency of an install-artifact step is the compile step.
    pub fn installStepFor(self: Configuration, compile_index: u32) ?u32 {
        for (self.steps) |candidate| {
            if (!std.mem.eql(u8, candidate.tag, "install_artifact")) continue;
            if (candidate.deps.len > 0 and candidate.deps[0] == compile_index) return candidate.index;
        }
        return null;
    }
};

/// Whether a project Zig release can print its build configuration.
pub const Support = enum {
    /// Zig 0.17 or newer.
    supported,
    /// Zig 0.16 or older: `zig build` has no configure/make split.
    too_old,
    /// The version is unknown or unparsable.
    unknown,

    /// Serialized token.
    pub fn text(self: Support) []const u8 {
        return @tagName(self);
    }
};

/// Classifies a project `zig version` string for `--print-configuration`.
pub fn support(version: ?[]const u8) Support {
    const minor = parser_toolchain.parseMajorMinor(version orelse return .unknown) orelse return .unknown;
    if (minor[0] > 0 or minor[1] >= 17) return .supported;
    return .too_old;
}

/// Parses `zig build --print-configuration` output.
pub fn parse(allocator: Allocator, text: []const u8) ParseError!Configuration {
    const source = try allocator.dupeSentinel(u8, text, 0);
    defer allocator.free(source);
    try syntax_nesting.check(source);
    var tree = try Ast.parse(allocator, source, .{ .mode = .zon });
    defer tree.deinit(allocator);
    if (tree.errors.len > 0) return error.InvalidZon;
    const zoir = try ZonGen.generate(allocator, tree, .{});
    defer zoir.deinit(allocator);
    if (zoir.hasCompileErrors()) return error.InvalidZon;

    const walker: Walker = .{ .zoir = &zoir, .allocator = allocator };
    const root: Zoir.Node.Index = .root;
    if (walker.fieldCount(root) == null) return error.UnexpectedShape;
    // A configuration always lists its steps; anything else is not one.
    const steps_node = walker.field(root, "steps") orelse return error.UnexpectedShape;

    var config: Configuration = .{};
    const step_count = walker.elementCount(steps_node) orelse return error.UnexpectedShape;
    config.step_count = step_count;
    config.steps_truncated = step_count > max_steps;
    config.steps = try walker.parseSteps(steps_node, @min(step_count, max_steps));
    if (walker.field(root, "default_step")) |node| config.default_step = walker.index(node);
    if (walker.field(root, "top_level_steps")) |node| config.top_level_steps = try walker.parseTopLevelSteps(node);
    if (walker.field(root, "available_options")) |node| config.options = try walker.parseOptions(node);
    if (walker.field(root, "search_prefixes")) |node| config.search_prefixes = try walker.parseStrings(node);
    if (walker.field(root, "path_deps")) |node| config.path_deps = try walker.parsePathDeps(node);
    if (walker.field(root, "unlazy_deps")) |node| config.unlazy_deps = try walker.parseStrings(node);
    if (walker.field(root, "system_integrations")) |node| config.system_integrations = try walker.parseSystemIntegrations(node);
    return config;
}

/// Read-only ZOIR accessors that copy strings into the result allocator.
const Walker = struct {
    zoir: *const Zoir,
    allocator: Allocator,

    fn node(self: Walker, idx: Zoir.Node.Index) Zoir.Node {
        return idx.get(self.zoir);
    }

    /// Field count of a struct literal (`.{}` counts as an empty struct), or
    /// null when the node is not a struct.
    fn fieldCount(self: Walker, idx: Zoir.Node.Index) ?usize {
        return switch (self.node(idx)) {
            .struct_literal => |s| s.names.len,
            .empty_literal => 0,
            else => null,
        };
    }

    /// Value node of the struct field `name`, or null when absent.
    fn field(self: Walker, idx: Zoir.Node.Index, name: []const u8) ?Zoir.Node.Index {
        const s = switch (self.node(idx)) {
            .struct_literal => |s| s,
            else => return null,
        };
        for (s.names, 0..) |field_name, i| {
            if (std.mem.eql(u8, field_name.get(self.zoir), name)) return s.vals.at(@intCast(i));
        }
        return null;
    }

    /// Element count of a tuple (`.{}` is an empty tuple), or null when the
    /// node is not a tuple.
    fn elementCount(self: Walker, idx: Zoir.Node.Index) ?usize {
        return switch (self.node(idx)) {
            .array_literal => |range| range.len,
            .empty_literal => 0,
            else => null,
        };
    }

    /// The `i`th tuple element; callers bound `i` by `elementCount`.
    fn element(self: Walker, idx: Zoir.Node.Index, i: usize) Zoir.Node.Index {
        return switch (self.node(idx)) {
            .array_literal => |range| range.at(@intCast(i)),
            else => unreachable,
        };
    }

    /// A non-negative integer that fits a step or package index.
    fn index(self: Walker, idx: Zoir.Node.Index) ?u32 {
        return switch (self.node(idx)) {
            .int_literal => |int| switch (int) {
                .small => |small| std.math.cast(u32, small),
                .big => |big| big.toInt(u32) catch null,
            },
            else => null,
        };
    }

    /// Copies a string literal, or returns null for any other node.
    fn string(self: Walker, idx: Zoir.Node.Index) Allocator.Error!?[]const u8 {
        return switch (self.node(idx)) {
            .string_literal => |text| try self.allocator.dupe(u8, text),
            else => null,
        };
    }

    /// Copies an enum literal name (`.root` -> `root`), or returns null.
    fn enumName(self: Walker, idx: Zoir.Node.Index) Allocator.Error!?[]const u8 {
        return switch (self.node(idx)) {
            .enum_literal => |name| try self.allocator.dupe(u8, name.get(self.zoir)),
            else => null,
        };
    }

    /// String or enum field value copied into the result allocator.
    fn textField(self: Walker, idx: Zoir.Node.Index, name: []const u8) Allocator.Error!?[]const u8 {
        const value = self.field(idx, name) orelse return null;
        if (try self.string(value)) |text| return text;
        return self.enumName(value);
    }

    fn parseSteps(self: Walker, idx: Zoir.Node.Index, count: usize) ParseError![]const Step {
        const steps = try self.allocator.alloc(Step, count);
        for (steps, 0..) |*slot, i| slot.* = try self.parseStep(self.element(idx, i), @intCast(i));
        return steps;
    }

    fn parseStep(self: Walker, idx: Zoir.Node.Index, step_index: u32) ParseError!Step {
        if (self.fieldCount(idx) == null) return error.UnexpectedShape;
        const name = (try self.textField(idx, "name")) orelse return error.UnexpectedShape;
        var result: Step = .{
            .index = step_index,
            .name = name,
            .tag = "unknown",
            .owner = .root,
            .deps = &.{},
        };
        if (self.field(idx, "owner")) |owner| {
            if (self.index(owner)) |package| result.owner = .{ .dependency = package };
        }
        if (self.field(idx, "deps")) |deps| result.deps = try self.parseIndices(deps);
        const extended = self.field(idx, "extended") orelse return result;
        if (self.field(extended, "flags")) |flags| {
            if (try self.textField(flags, "tag")) |tag| result.tag = tag;
        }
        if (std.mem.eql(u8, result.tag, "top_level")) {
            result.description = try self.textField(extended, "description");
        } else if (std.mem.eql(u8, result.tag, "compile")) {
            const flags3 = self.field(extended, "flags3");
            result.compile = .{
                .kind = (if (flags3) |f| try self.textField(f, "kind") else null) orelse "unknown",
                .root_name = (try self.textField(extended, "root_name")) orelse name,
                .root_module = if (self.field(extended, "root_module")) |m| self.index(m) else null,
            };
        } else if (std.mem.eql(u8, result.tag, "run")) {
            if (self.field(extended, "producer")) |producer| result.producer = self.index(producer);
        }
        return result;
    }

    fn parseIndices(self: Walker, idx: Zoir.Node.Index) ParseError![]const u32 {
        const count = self.elementCount(idx) orelse return error.UnexpectedShape;
        const out = try self.allocator.alloc(u32, count);
        for (out, 0..) |*slot, i| slot.* = self.index(self.element(idx, i)) orelse return error.UnexpectedShape;
        return out;
    }

    fn parseTopLevelSteps(self: Walker, idx: Zoir.Node.Index) ParseError![]const TopLevelStep {
        const s = switch (self.node(idx)) {
            .struct_literal => |s| s,
            .empty_literal => return &.{},
            else => return error.UnexpectedShape,
        };
        const out = try self.allocator.alloc(TopLevelStep, s.names.len);
        for (out, s.names, 0..) |*slot, field_name, i| {
            slot.* = .{
                .name = try self.allocator.dupe(u8, field_name.get(self.zoir)),
                .step = self.index(s.vals.at(@intCast(i))) orelse return error.UnexpectedShape,
            };
        }
        return out;
    }

    fn parseOptions(self: Walker, idx: Zoir.Node.Index) ParseError![]const Option {
        const count = self.elementCount(idx) orelse return error.UnexpectedShape;
        const out = try self.allocator.alloc(Option, count);
        for (out, 0..) |*slot, i| {
            const item = self.element(idx, i);
            slot.* = .{
                .name = (try self.textField(item, "name")) orelse return error.UnexpectedShape,
                .description = (try self.textField(item, "description")) orelse "",
                .type_name = (try self.textField(item, "type")) orelse "unknown",
            };
        }
        return out;
    }

    fn parseStrings(self: Walker, idx: Zoir.Node.Index) ParseError![]const []const u8 {
        const count = self.elementCount(idx) orelse return error.UnexpectedShape;
        const out = try self.allocator.alloc([]const u8, count);
        for (out, 0..) |*slot, i| slot.* = (try self.string(self.element(idx, i))) orelse return error.UnexpectedShape;
        return out;
    }

    fn parsePathDeps(self: Walker, idx: Zoir.Node.Index) ParseError![]const PathDep {
        const count = self.elementCount(idx) orelse return error.UnexpectedShape;
        const out = try self.allocator.alloc(PathDep, count);
        for (out, 0..) |*slot, i| {
            const item = self.element(idx, i);
            slot.* = .{
                .base = (try self.textField(item, "base")) orelse "unknown",
                .sub = (try self.textField(item, "sub")) orelse "",
            };
        }
        return out;
    }

    fn parseSystemIntegrations(self: Walker, idx: Zoir.Node.Index) ParseError![]const SystemIntegration {
        const count = self.elementCount(idx) orelse return error.UnexpectedShape;
        const out = try self.allocator.alloc(SystemIntegration, count);
        for (out, 0..) |*slot, i| {
            const item = self.element(idx, i);
            const status_node = self.field(item, "status");
            const status: []const u8 = blk: {
                const value = status_node orelse break :blk "unknown";
                if (try self.enumName(value)) |name| break :blk name;
                // A status outside the named values renders as an integer.
                break :blk switch (self.index(value) orelse break :blk "unknown") {
                    0 => "disabled",
                    1 => "enabled",
                    else => "unknown",
                };
            };
            slot.* = .{
                .name = (try self.textField(item, "name")) orelse return error.UnexpectedShape,
                .status = status,
            };
        }
        return out;
    }
};
