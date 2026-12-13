//! Lint intelligence use-case: runs the optional ZLint and zwanzig backends through the
//! command port, normalizes their output into a common finding shape, and reconciles the
//! two into deterministic consensus/disagreement, gate, baseline, suppression, and trend
//! views. Backend execution is apply-gated (fixes preview unless apply=true) and every
//! backend-derived result is tagged optional_backend; failures return structured error
//! envelopes rather than raising.
const std = @import("std");

const app_context = @import("../../context.zig");
const ports = @import("../../ports.zig");
const support = @import("../usecase_support.zig");
const artifact_paths = @import("../../../domain/artifact_paths.zig");
const backend_contracts = @import("../../../domain/zig/backend_contracts.zig");
const compiler_output = @import("../../../domain/zig/compiler_output.zig");

// Implementation helpers extracted to lint_intelligence_support.zig.
const lint_support = @import("lint_intelligence_support.zig");
pub const LintError = lint_support.LintError;
const argvContains = lint_support.argvContains;
const argvValue = lint_support.argvValue;
const backendErrorKind = lint_support.backendErrorKind;
const backendErrorValue = lint_support.backendErrorValue;
const collectCompilerLines = lint_support.collectCompilerLines;
const commandErrorSummaryValue = lint_support.commandErrorSummaryValue;
const commandErrorValue = lint_support.commandErrorValue;
const commandResultValue = lint_support.commandResultValue;
const commandString = lint_support.commandString;
const commandTermValue = lint_support.commandTermValue;
const commandTimeout = lint_support.commandTimeout;
const comparisonKey = lint_support.comparisonKey;
const compilerInsightsValue = lint_support.compilerInsightsValue;
const compilerLineValue = lint_support.compilerLineValue;
const compilerNextActions = lint_support.compilerNextActions;
const compilerNextCommand = lint_support.compilerNextCommand;
const failureSummaryValue = lint_support.failureSummaryValue;
const findByComparisonKey = lint_support.findByComparisonKey;
const findingValue = lint_support.findingValue;
const fingerprintValue = lint_support.fingerprintValue;
const graphCommandFailedValue = lint_support.graphCommandFailedValue;
const graphOutputBaseErrorValue = lint_support.graphOutputBaseErrorValue;
const graphOutputInspectErrorValue = lint_support.graphOutputInspectErrorValue;
const graphOutputMissingValue = lint_support.graphOutputMissingValue;
const integerField = lint_support.integerField;
const likelyFailureScopeValue = lint_support.likelyFailureScopeValue;
const locationValue = lint_support.locationValue;
const ownedString = lint_support.ownedString;
const putStreamFields = lint_support.putStreamFields;
const requireCommandRunner = lint_support.requireCommandRunner;
const safeTextAlloc = lint_support.safeTextAlloc;
const serializeAlloc = lint_support.serializeAlloc;
const serializeString = lint_support.serializeString;
const serializeValue = lint_support.serializeValue;
const severityOf = lint_support.severityOf;
const stringArrayValue = lint_support.stringArrayValue;
const stringField = lint_support.stringField;
const summaryValue = lint_support.summaryValue;

pub const command_output_limit = lint_support.command_output_limit;
pub const command_output_limit_mode = lint_support.command_output_limit_mode;

/// Defines the allowed finding source variants accepted by this workflow.
pub const FindingSource = enum { zlint, zwanzig };

/// Carries zlint command data across use case and port boundaries.
pub const ZlintCommand = struct {
    executable: []const u8,
    path: []const u8,
    config: ?[]const u8 = null,
    rules: ?[]const u8 = null,
    extra: []const []const u8 = &.{},
};

/// Carries zlint diagnostics request data across use case and port boundaries.
pub const ZlintDiagnosticsRequest = struct {
    tool_name: []const u8,
    path: []const u8 = ".",
    config: ?[]const u8 = null,
    rules: ?[]const u8 = null,
    extra: []const []const u8 = &.{},
    timeout_ms: ?u64 = null,
    sarif: bool = false,
};

/// Carries zlint rules request data across use case and port boundaries.
pub const ZlintRulesRequest = struct {
    timeout_ms: ?u64 = null,
};

/// Carries zlint fix request data across use case and port boundaries.
pub const ZlintFixRequest = struct {
    path: []const u8 = ".",
    config: ?[]const u8 = null,
    rules: ?[]const u8 = null,
    extra: []const []const u8 = &.{},
    dangerous: bool = false,
    apply: bool = false,
    timeout_ms: ?u64 = null,
};

/// Carries zwanzig lint command data across use case and port boundaries.
pub const ZwanzigLintCommand = struct {
    executable: []const u8,
    format: backend_contracts.ZwanzigLintFormat,
    path: []const u8,
    config: ?[]const u8 = null,
    rules_do: ?[]const u8 = null,
    rules_skip: ?[]const u8 = null,
    extra: []const []const u8 = &.{},
};

/// Carries zwanzig graph command data across use case and port boundaries.
pub const ZwanzigGraphCommand = struct {
    executable: []const u8,
    mode: backend_contracts.ZwanzigGraphMode,
    source_path: []const u8,
    output_dir: []const u8,
    extra: []const []const u8 = &.{},
};

/// Carries zwanzig lint request data across use case and port boundaries.
pub const ZwanzigLintRequest = struct {
    tool_name: []const u8,
    format: backend_contracts.ZwanzigLintFormat,
    path: []const u8 = ".",
    config: ?[]const u8 = null,
    rules_do: ?[]const u8 = null,
    rules_skip: ?[]const u8 = null,
    extra: []const []const u8 = &.{},
    timeout_ms: ?u64 = null,
};

/// Carries zwanzig graph request data across use case and port boundaries.
pub const ZwanzigGraphRequest = struct {
    mode: backend_contracts.ZwanzigGraphMode,
    path: []const u8,
    output: []const u8,
    extra: []const []const u8 = &.{},
    timeout_ms: ?u64 = null,
    /// Allows an output directory outside `.zigars-cache/` and `zig-out/`.
    apply: bool = false,
};

/// Represents graph outcome alternatives carried across the workflow boundary.
pub const GraphOutcome = union(enum) {
    value: std.json.Value,
    error_value: std.json.Value,
    /// The output directory needs apply=true; nothing ran. Carries the
    /// caller's `output` argument.
    output_requires_apply: []const u8,
};

/// Carries lint profile data across use case and port boundaries.
pub const LintProfile = struct {
    allow_warnings: bool,
    max_warnings: i64,
    require_backend: bool,
};

/// A caller-supplied backend argument that zigars will not forward to ZLint or
/// zwanzig. There is no shell here, so tokens cannot inject commands, but they
/// can inject backend *flags*: `--fix` rewrites source files from a tool that
/// has no apply gate, `@file` pulls in arguments nobody checked, and a path
/// operand makes the backend read (or, for graph dumps, write) outside the
/// workspace.
pub const ArgRejection = struct {
    /// Tool argument that carried the token: `args`, `rules`, `rules_do`, or
    /// `rules_skip`.
    field: []const u8,
    /// The offending token or value. Borrows the request.
    arg: []const u8,
    reason: Reason,

    /// Why the token was refused; drives the error text adapters report.
    pub const Reason = enum {
        response_file,
        source_mutating_flag,
        wrapper_owned_flag,
        outside_path,
        rule_list,

        /// Stable snake_case code for structured results.
        pub fn code(self: Reason) []const u8 {
            return @tagName(self);
        }

        /// Short description of the accepted shape, for the `expected` field
        /// of an invalid-argument error.
        pub fn expected(self: Reason) []const u8 {
            return switch (self) {
                .response_file => "backend arguments spelled out in full (no @file response files)",
                .source_mutating_flag => "backend arguments that do not modify source files (no --fix, --fix-dangerously, or similar)",
                .wrapper_owned_flag => "backend arguments other than the ones zigars sets itself (output format, config, rule selection, stdin, and output or dump locations)",
                .outside_path => "workspace-relative path operands without '..' components",
                .rule_list => "comma-separated rule names (letters, digits, '_', '-', '.', ':')",
            };
        }

        /// Actionable next step for the caller.
        pub fn resolution(self: Reason) []const u8 {
            return switch (self) {
                .response_file => "Pass the arguments themselves; a token starting with '@' would make the backend read more arguments from a file zigars never checked.",
                .source_mutating_flag => "Drop the flag. Source-mutating lint fixes run only through zig_zlint_fix with apply=true (and dangerous=true for --fix-dangerously), which previews the exact command first.",
                .wrapper_owned_flag => "Drop the flag and use the tool's own arguments instead: format, config, rules/rules_do/rules_skip, path, and (for zig_analysis_graphs) mode and output.",
                .outside_path => "Pass paths relative to the workspace root, without '..' components or symlinks that leave the workspace.",
                .rule_list => "Pass rule names separated by commas, for example unused-decls,no-catch-return; flags and paths are not rule names.",
            };
        }
    };
};

/// One rule-selection argument and its value, for `checkBackendArgs`.
pub const RuleList = struct {
    field: []const u8,
    value: ?[]const u8,
};

/// Flags (by name, the part before any `=`) that make a lint backend rewrite
/// source files. Anything starting with `--fix` or `-fix` is refused as well.
const source_mutating_flags = [_][]const u8{
    "--write",
    "--apply",
    "--in-place",
    "--inplace",
    "--autofix",
    "--auto-fix",
};

/// Flags zigars passes itself, or whose effect belongs to a dedicated tool
/// argument: a second `--format` breaks result parsing, `--config` would skip
/// the sandbox check of the `config` argument, and output or dump locations
/// are only reachable through zig_analysis_graphs' gated `output`. Anything
/// starting with `--dump` is refused as well.
const wrapper_owned_flags = [_][]const u8{
    "--format",
    "-f",
    "--config",
    "--rules",
    "--do",
    "--skip",
    "--stdin",
    "-S",
    "--output",
    "-o",
    "--out",
    "--out-dir",
    "--outfile",
};

/// The single-letter flags among `wrapper_owned_flags` (`-f`, `-S`, `-o`).
const wrapper_owned_short_letters = "fSo";

/// True when a single-dash token (`-x...`, the part before any `=`) spells a
/// wrapper-owned short flag in a form other than the bare flag: with its
/// value glued on (`-fjson`, `-o/abs/path`, `-Sx`), or inside the leading run
/// of letters that argument parsers read as a cluster of short switches
/// (`-vo out.json`, `-vo/abs/path`). Matching only the bare spelling let
/// these through unchecked.
fn spellsWrapperOwnedShortFlag(name: []const u8) bool {
    if (name.len <= 2 or name[0] != '-' or name[1] == '-') return false;
    for (name[1..]) |byte| {
        if (!std.ascii.isAlphabetic(byte)) return false;
        if (std.mem.indexOfScalar(u8, wrapper_owned_short_letters, byte) != null) return true;
    }
    return false;
}

/// The value glued onto a single-dash token (`-I/usr/include` gives
/// `/usr/include`, `-vx../out` gives `../out`): what follows its leading run
/// of letters, or null when nothing does or the token is not a single-dash
/// short-flag spelling. `name` is the part before any `=`.
fn gluedShortValue(name: []const u8) ?[]const u8 {
    if (name.len <= 2 or name[0] != '-' or name[1] == '-') return null;
    for (name[1..], 1..) |byte, index| {
        if (!std.ascii.isAlphabetic(byte)) return name[index..];
    }
    return null;
}

/// Checks the free-form `args` tokens for a lint backend without touching the
/// filesystem. Returns the first token that may not be forwarded, or null.
pub fn checkExtraArgs(extra: []const []const u8) ?ArgRejection {
    for (extra) |arg| {
        if (arg.len == 0) continue;
        if (arg[0] == '@') return .{ .field = "args", .arg = arg, .reason = .response_file };
        if (arg[0] != '-') {
            if (pathEscapesWorkspace(arg)) return .{ .field = "args", .arg = arg, .reason = .outside_path };
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, arg, '=');
        const name = if (eq) |index| arg[0..index] else arg;
        if (std.mem.startsWith(u8, name, "--fix") or std.mem.startsWith(u8, name, "-fix")) {
            return .{ .field = "args", .arg = arg, .reason = .source_mutating_flag };
        }
        for (source_mutating_flags) |flag| {
            if (std.mem.eql(u8, name, flag)) return .{ .field = "args", .arg = arg, .reason = .source_mutating_flag };
        }
        if (std.mem.startsWith(u8, name, "--dump")) return .{ .field = "args", .arg = arg, .reason = .wrapper_owned_flag };
        for (wrapper_owned_flags) |flag| {
            if (std.mem.eql(u8, name, flag)) return .{ .field = "args", .arg = arg, .reason = .wrapper_owned_flag };
        }
        if (spellsWrapperOwnedShortFlag(name)) return .{ .field = "args", .arg = arg, .reason = .wrapper_owned_flag };
        if (gluedShortValue(name)) |value| {
            if (value[0] == '@') return .{ .field = "args", .arg = arg, .reason = .response_file };
            if (pathEscapesWorkspace(value)) return .{ .field = "args", .arg = arg, .reason = .outside_path };
        }
        if (eq) |index| {
            const value = arg[index + 1 ..];
            if (value.len > 0 and value[0] == '@') return .{ .field = "args", .arg = arg, .reason = .response_file };
            if (pathEscapesWorkspace(value)) return .{ .field = "args", .arg = arg, .reason = .outside_path };
        }
    }
    return null;
}

/// Checks one rule-selection value. A backend may treat its rule flag as a
/// switch (ZLint's `--rules` lists the catalog), in which case the value lands
/// in argv as a bare operand; so it has to look like rule names, not like a
/// flag or a path.
pub fn checkRuleList(field: []const u8, value: []const u8) ?ArgRejection {
    const rejection: ArgRejection = .{ .field = field, .arg = value, .reason = .rule_list };
    if (value.len == 0) return null;
    if (!std.ascii.isAlphanumeric(value[0]) and value[0] != '_') return rejection;
    for (value) |byte| {
        if (std.ascii.isAlphanumeric(byte)) continue;
        switch (byte) {
            '_', '-', '.', ',', ':' => {},
            else => return rejection,
        }
    }
    return null;
}

/// Full argument policy for one backend invocation: the rule lists, the
/// lexical `args` check, and a workspace-store resolution of every operand so
/// a symlink inside the workspace cannot lead the backend out of it. Returns
/// the first rejection, or null when every token may be forwarded.
pub fn checkBackendArgs(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    rule_lists: []const RuleList,
    extra: []const []const u8,
) error{OutOfMemory}!?ArgRejection {
    for (rule_lists) |list| {
        const value = list.value orelse continue;
        if (checkRuleList(list.field, value)) |rejection| return rejection;
    }
    if (checkExtraArgs(extra)) |rejection| return rejection;
    for (extra) |arg| {
        if (arg.len == 0) continue;
        const operand = if (arg[0] != '-')
            arg
        else if (std.mem.indexOfScalar(u8, arg, '=')) |index|
            arg[index + 1 ..]
        else if (gluedShortValue(arg)) |value|
            value
        else
            continue;
        if (operand.len == 0) continue;
        // Only an escape is a rejection; a value that is not a path at all
        // (a number, a rule name) resolves to a harmless workspace path, and
        // other resolver failures are left for the backend to report.
        const resolved = context.workspace_store.resolve(allocator, .{ .path = operand, .provenance = "static_analysis.lint_extra_arg" }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.PathOutsideWorkspace => return .{ .field = "args", .arg = arg, .reason = .outside_path },
            else => continue,
        };
        resolved.deinit(allocator);
    }
    return null;
}

/// True for an absolute path (POSIX or Windows spelling), a `~` home
/// reference, or any path with a `..` component.
fn pathEscapesWorkspace(path: []const u8) bool {
    if (path.len == 0) return false;
    if (path[0] == '~') return true;
    if (std.fs.path.isAbsolutePosix(path) or std.fs.path.isAbsoluteWindows(path)) return true;
    var components = std.mem.tokenizeAny(u8, path, "/\\");
    while (components.next()) |component| {
        if (std.mem.eql(u8, component, "..")) return true;
    }
    return false;
}

/// Use-case guard behind `checkBackendArgs`. Adapters run the check first so
/// they can name the offending token in an argument error; any other caller
/// that reaches a backend run with a refused token gets InvalidRequest, and
/// nothing is executed.
fn requireForwardableArgs(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    rule_lists: []const RuleList,
    extra: []const []const u8,
) LintError!void {
    if (try checkBackendArgs(allocator, context, rule_lists, extra)) |_| return error.InvalidRequest;
}

/// Constructs zlint argv data from caller-owned inputs, propagating allocation failures.
pub fn buildZlintArgv(allocator: std.mem.Allocator, spec: ZlintCommand) ![]const []const u8 {
    // Construct this value in a single path so required fields cannot drift.
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(allocator);
    try list.appendSlice(allocator, &.{ spec.executable, "--format", "json" });
    if (spec.config) |config| try list.appendSlice(allocator, &.{ "--config", config });
    if (spec.rules) |rules| try list.appendSlice(allocator, &.{ "--rules", rules });
    try list.append(allocator, spec.path);
    try list.appendSlice(allocator, spec.extra);
    return list.toOwnedSlice(allocator);
}

/// Constructs zlint fix argv data from caller-owned inputs, propagating allocation failures.
pub fn buildZlintFixArgv(allocator: std.mem.Allocator, spec: ZlintCommand, dangerous: bool) ![]const []const u8 {
    // Construct this value in a single path so required fields cannot drift.
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(allocator);
    try list.appendSlice(allocator, &.{ spec.executable, "--format", "json", if (dangerous) "--fix-dangerously" else "--fix" });
    if (spec.config) |config| try list.appendSlice(allocator, &.{ "--config", config });
    if (spec.rules) |rules| try list.appendSlice(allocator, &.{ "--rules", rules });
    try list.append(allocator, spec.path);
    try list.appendSlice(allocator, spec.extra);
    return list.toOwnedSlice(allocator);
}

/// Constructs zwanzig lint argv data from caller-owned inputs, propagating allocation failures.
pub fn buildZwanzigLintArgv(allocator: std.mem.Allocator, spec: ZwanzigLintCommand) ![]const []const u8 {
    // Construct this value in a single path so required fields cannot drift.
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(allocator);
    try list.appendSlice(allocator, &.{ spec.executable, "--format", spec.format.name() });
    if (spec.config) |config| try list.appendSlice(allocator, &.{ "--config", config });
    if (spec.rules_do) |rules| try list.appendSlice(allocator, &.{ "--do", rules });
    if (spec.rules_skip) |rules| try list.appendSlice(allocator, &.{ "--skip", rules });
    try list.append(allocator, spec.path);
    try list.appendSlice(allocator, spec.extra);
    return list.toOwnedSlice(allocator);
}

/// Constructs zwanzig graph argv data from caller-owned inputs, propagating allocation failures.
pub fn buildZwanzigGraphArgv(allocator: std.mem.Allocator, spec: ZwanzigGraphCommand) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(allocator);
    try list.appendSlice(allocator, &.{ spec.executable, spec.mode.flag(), spec.output_dir, spec.source_path });
    try list.appendSlice(allocator, spec.extra);
    return list.toOwnedSlice(allocator);
}

/// Runs ZLint diagnostics over a sandbox-resolved path and returns normalized
/// findings (or SARIF when `request.sarif`). A non-zero exit that still printed
/// findings is a findings result carrying `backend_exit_code`, because linters
/// signal "found something" through their exit status. Backend launch failures,
/// failed runs without findings, timeouts, output past the capture limit, and
/// unparseable output each map to a structured error value rather than an error
/// return; MissingCommandRunner, a refused `rules`/`extra` token
/// (InvalidRequest), sandbox failures, and OOM propagate.
/// Returns an allocator-owned result object.
pub fn runZlintDiagnostics(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: ZlintDiagnosticsRequest) LintError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const command_runner = try requireCommandRunner(context);
    try requireForwardableArgs(allocator, context, &.{.{ .field = "rules", .value = request.rules }}, request.extra);
    const resolved_config = if (request.config) |path| try context.workspace_store.resolve(allocator, .{ .path = path, .provenance = "static_analysis.zlint_config" }) else null;
    defer if (resolved_config) |resolved| resolved.deinit(allocator);
    const resolved_path = try context.workspace_store.resolve(allocator, .{ .path = request.path, .provenance = "static_analysis.zlint_path" });
    defer resolved_path.deinit(allocator);

    const argv = try buildZlintArgv(allocator, .{
        .executable = context.tool_paths.zlint,
        .path = resolved_path.path,
        .config = if (resolved_config) |resolved| resolved.path else null,
        .rules = request.rules,
        .extra = request.extra,
    });
    defer allocator.free(argv);

    const result = command_runner.run(allocator, .{
        .argv = argv,
        .cwd = context.workspace.root,
        .timeout_ms = request.timeout_ms,
        .provenance = "static_analysis.zlint",
    }) catch |err| return backendErrorValue(allocator, "zlint", "diagnostics", err, "confirm --zlint-path points to an executable ZLint binary or omit ZLint-backed tools");
    defer result.deinit(allocator);
    // A capture cut off at the limit is not parseable JSON and a timed-out run
    // is not a complete one; both are failures whatever the exit status says.
    if (result.timed_out or result.stdout_truncated) return backendCommandFailedValue(allocator, request.tool_name, "diagnostics", result);
    const term = result.effectiveTerm();
    const findings = if (term.failed())
        // stdout is parsed before the exit status is believed: a linter that
        // reports error-level findings usually exits non-zero as well, and
        // that is the case callers most need the findings for.
        (try findingsFromFailedExit(allocator, term, result.stdout, .zlint)) orelse
            return backendCommandFailedValue(allocator, request.tool_name, "diagnostics", result)
    else
        (normalizeFindingsText(allocator, result.stdout, .zlint) catch return malformedBackendOutputValue(allocator, request.tool_name, result.stdout, result.stderr)).array;
    var value = if (request.sarif)
        try sarifResultValue(allocator, request.tool_name, findings)
    else
        try lintFindingsResultValue(allocator, request.tool_name, "zlint", findings);
    if (term.failed()) try putBackendExitCode(allocator, &value, term);
    return value;
}

/// Findings a backend printed before exiting with a non-zero status. Null when
/// the process did not exit on its own (signal, stop) or stdout holds no
/// findings; the run is then a backend failure.
fn findingsFromFailedExit(allocator: std.mem.Allocator, term: ports.CommandTerm, stdout: []const u8, source: FindingSource) error{OutOfMemory}!?std.json.Array {
    if (term != .exited) return null;
    const value = normalizeFindingsText(allocator, stdout, source) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (value.array.items.len == 0) return null;
    return value.array;
}

/// Records the backend's exit status on a result object that is reported as a
/// success although the backend exited non-zero.
fn putBackendExitCode(allocator: std.mem.Allocator, value: *std.json.Value, term: ports.CommandTerm) !void {
    const code = term.exitCode() orelse return;
    switch (value.*) {
        .object => |*obj| try obj.put(allocator, "backend_exit_code", .{ .integer = code }),
        else => {},
    }
}

/// Fetches the ZLint rule catalog, but first probes `--help` because not every
/// ZLint build exposes a rules flag: when unsupported it returns a capability
/// report instead of failing. Backend failures map to structured error values.
/// Returns an allocator-owned result object.
pub fn runZlintRules(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: ZlintRulesRequest) LintError!std.json.Value {
    const command_runner = try requireCommandRunner(context);
    // Capability-probe --help first; older ZLint builds lack --rules entirely.
    const help_argv = [_][]const u8{ context.tool_paths.zlint, "--help" };
    const help = command_runner.run(allocator, .{
        .argv = help_argv[0..],
        .cwd = context.workspace.root,
        .timeout_ms = request.timeout_ms,
        .provenance = "static_analysis.zlint_rules_help",
    }) catch |err| return backendErrorValue(allocator, "zlint", "rules", err, "confirm --zlint-path points to an executable ZLint binary");
    defer help.deinit(allocator);
    if (help.effectiveTerm().failed() or help.timed_out) return backendCommandFailedValue(allocator, "zig_zlint_rules", "help", help);
    if (!zlintHelpSupportsRules(help.stdout)) return zlintRulesUnavailableValue(allocator, help.stdout);

    const argv = [_][]const u8{ context.tool_paths.zlint, "--rules", "--format", "json" };
    const result = command_runner.run(allocator, .{
        .argv = argv[0..],
        .cwd = context.workspace.root,
        .timeout_ms = request.timeout_ms,
        .provenance = "static_analysis.zlint_rules",
    }) catch |err| return backendErrorValue(allocator, "zlint", "rules", err, "confirm --zlint-path points to an executable ZLint binary that supports --rules --format json");
    defer result.deinit(allocator);
    if (result.effectiveTerm().failed() or result.timed_out or result.stdout_truncated) return backendCommandFailedValue(allocator, "zig_zlint_rules", "rules", result);
    const rules = normalizeRulesText(allocator, result.stdout) catch return malformedBackendOutputValue(allocator, "zig_zlint_rules", result.stdout, result.stderr);
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_zlint_rules" });
    try obj.put(allocator, "backend", .{ .string = "zlint" });
    try obj.put(allocator, "optional_backend", .{ .bool = true });
    try obj.put(allocator, "rules", rules);
    try obj.put(allocator, "rule_count", .{ .integer = @intCast(rules.array.items.len) });
    return .{ .object = obj };
}

/// Applies ZLint fixes. Source-mutating: with `apply` false it returns a preview
/// of the exact argv and never invokes the backend; with `apply` true it runs
/// ZLint (which edits workspace files) and reports post-fix findings. `dangerous`
/// selects --fix-dangerously over --fix; a fix flag smuggled in through `extra`
/// is refused (InvalidRequest) in both modes. Once the backend has been started
/// the source may have changed whatever happens next, so every applied-mode
/// result says so: unparseable output is `findings_parse_failed` (not "nothing
/// left"), and a failed run carries `source_may_be_modified`.
/// Returns an allocator-owned result object.
pub fn runZlintFix(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: ZlintFixRequest) LintError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    try requireForwardableArgs(allocator, context, &.{.{ .field = "rules", .value = request.rules }}, request.extra);
    const resolved_config = if (request.config) |path| try context.workspace_store.resolve(allocator, .{ .path = path, .provenance = "static_analysis.zlint_fix_config" }) else null;
    defer if (resolved_config) |resolved| resolved.deinit(allocator);
    const resolved_path = try context.workspace_store.resolve(allocator, .{ .path = request.path, .provenance = "static_analysis.zlint_fix_path" });
    defer resolved_path.deinit(allocator);
    const argv = try buildZlintFixArgv(allocator, .{
        .executable = context.tool_paths.zlint,
        .path = resolved_path.path,
        .config = if (resolved_config) |resolved| resolved.path else null,
        .rules = request.rules,
        .extra = request.extra,
    }, request.dangerous);
    defer allocator.free(argv);
    if (!request.apply) return zlintFixPreviewValue(allocator, argv, request.dangerous);

    const command_runner = try requireCommandRunner(context);
    const result = command_runner.run(allocator, .{
        .argv = argv,
        .cwd = context.workspace.root,
        .timeout_ms = request.timeout_ms,
        .provenance = "static_analysis.zlint_fix",
    }) catch |err| return backendErrorValue(allocator, "zlint", "fix", err, "confirm --zlint-path points to an executable ZLint binary that supports --fix");
    defer result.deinit(allocator);
    const term = result.effectiveTerm();
    if (result.timed_out or term.failed()) {
        // Same rule as diagnostics: findings left over after the fix pass are
        // a result even when ZLint exits non-zero because of them.
        if (!result.timed_out and !result.stdout_truncated) {
            if (try findingsFromFailedExit(allocator, term, result.stdout, .zlint)) |findings| {
                var value = try zlintFixAppliedValue(allocator, argv, request.dangerous, result, findings);
                try putBackendExitCode(allocator, &value, term);
                return value;
            }
        }
        return zlintFixFailedValue(allocator, argv, request.dangerous, result);
    }
    // Output that is cut off or not findings JSON leaves the remaining
    // findings unknown; it must not be reported as an empty list.
    const findings: ?std.json.Array = if (result.stdout_truncated)
        null
    else if (normalizeFindingsText(allocator, result.stdout, .zlint)) |value|
        value.array
    else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    return zlintFixAppliedValue(allocator, argv, request.dangerous, result, findings);
}

/// Runs the optional zwanzig linter over a sandbox-resolved path and returns the
/// captured command result tagged with backend metadata. Backend failures map to
/// structured command-error values; a refused rule list or `extra` token is
/// InvalidRequest. Returns an allocator-owned result object.
pub fn runZwanzigLint(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: ZwanzigLintRequest) LintError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const command_runner = try requireCommandRunner(context);
    try requireForwardableArgs(allocator, context, &.{
        .{ .field = "rules_do", .value = request.rules_do },
        .{ .field = "rules_skip", .value = request.rules_skip },
    }, request.extra);
    const resolved_config = if (request.config) |path| try context.workspace_store.resolve(allocator, .{ .path = path, .provenance = "static_analysis.zwanzig_config" }) else null;
    defer if (resolved_config) |resolved| resolved.deinit(allocator);
    const resolved_path = try context.workspace_store.resolve(allocator, .{ .path = request.path, .provenance = "static_analysis.zwanzig_path" });
    defer resolved_path.deinit(allocator);
    const argv = try buildZwanzigLintArgv(allocator, .{
        .executable = context.tool_paths.zwanzig,
        .format = request.format,
        .path = resolved_path.path,
        .config = if (resolved_config) |resolved| resolved.path else null,
        .rules_do = request.rules_do,
        .rules_skip = request.rules_skip,
        .extra = request.extra,
    });
    defer allocator.free(argv);
    return runZwanzigCommand(allocator, context, command_runner, argv, "zwanzig lint", request.tool_name, request.timeout_ms);
}

/// Probes zwanzig's `--help` as a stand-in rules/capability listing (zwanzig has
/// no dedicated rules dump). Returns an allocator-owned result object.
pub fn runZwanzigRules(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, timeout_ms: ?u64) LintError!std.json.Value {
    const command_runner = try requireCommandRunner(context);
    return runZwanzigCommand(allocator, context, command_runner, &.{ context.tool_paths.zwanzig, "--help" }, "zwanzig rules/help", "zig_zwanzig_rules", timeout_ms);
}

/// Shared zwanzig command runner: executes `argv`, normalizes the outcome into a
/// command result/error value, and stamps tool/backend/optional_backend metadata.
fn runZwanzigCommand(
    allocator: std.mem.Allocator,
    context: app_context.StaticAnalysisContext,
    command_runner: ports.CommandRunner,
    argv: []const []const u8,
    title: []const u8,
    tool_name: []const u8,
    requested_timeout_ms: ?u64,
) LintError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const timeout_ms = commandTimeout(context, requested_timeout_ms);
    const result = command_runner.run(allocator, .{
        .argv = argv,
        .cwd = context.workspace.root,
        .timeout_ms = timeout_ms,
        .provenance = "static_analysis.zwanzig",
    }) catch |err| return zwanzigResultWithMetadata(allocator, try commandErrorValue(allocator, title, argv, context.workspace.root, timeout_ms, err), tool_name);
    defer result.deinit(allocator);
    return zwanzigResultWithMetadata(allocator, try commandResultValue(allocator, title, argv, context.workspace.root, timeout_ms, result), tool_name);
}

/// Implements zwanzig result with metadata workflow logic using caller-owned inputs.
fn zwanzigResultWithMetadata(allocator: std.mem.Allocator, value: std.json.Value, tool_name: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = switch (value) {
        .object => |o| o,
        else => return value,
    };
    try obj.put(allocator, "tool", .{ .string = tool_name });
    try obj.put(allocator, "backend", .{ .string = "zwanzig" });
    try obj.put(allocator, "optional_backend", .{ .bool = true });
    return .{ .object = obj };
}

/// Generates zwanzig DOT graphs into a sandbox-resolved output directory, then
/// verifies at least one `.dot` file landed there before reporting success.
/// Returns a `GraphOutcome.value` on success or `.error_value` for backend
/// failure, missing output, or an unreadable output dir. Allocator-owned result.
pub fn runZwanzigGraph(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, request: ZwanzigGraphRequest) LintError!GraphOutcome {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const command_runner = try requireCommandRunner(context);
    // Checked before the output directory is created: a second `--dump-*`
    // flag in `extra` would write graphs somewhere `output` never vetted.
    try requireForwardableArgs(allocator, context, &.{}, request.extra);
    const resolved_path = try context.workspace_store.resolve(allocator, .{ .path = request.path, .provenance = "static_analysis.zwanzig_graph_path" });
    defer resolved_path.deinit(allocator);
    const resolved_output = try context.workspace_store.resolve(allocator, .{ .path = request.output, .for_output = true, .provenance = "static_analysis.zwanzig_graph_output" });
    defer resolved_output.deinit(allocator);
    // zwanzig writes DOT files into the directory, so the artifact output
    // policy runs on the canonical directory before anything is created:
    // `.git/` is refused outright, and a directory outside the artifact roots
    // needs apply=true.
    switch (artifact_paths.checkResolvedOutput(context.workspace.root, resolved_output.path, "", request.apply)) {
        .allowed => {},
        .protected_source => return error.ProtectedSourcePath,
        .requires_apply => return .{ .output_requires_apply = request.output },
    }
    _ = try context.workspace_store.ensureDir(.{ .path = request.output, .provenance = "static_analysis.zwanzig_graph_output" });
    const argv = try buildZwanzigGraphArgv(allocator, .{
        .executable = context.tool_paths.zwanzig,
        .mode = request.mode,
        .source_path = resolved_path.path,
        .output_dir = resolved_output.path,
        .extra = request.extra,
    });
    defer allocator.free(argv);
    const timeout_ms = commandTimeout(context, request.timeout_ms);
    const result = command_runner.run(allocator, .{
        .argv = argv,
        .cwd = context.workspace.root,
        .timeout_ms = timeout_ms,
        .provenance = "static_analysis.zwanzig_graph",
    }) catch |err| return .{ .value = try backendErrorValue(allocator, "zwanzig", "analysis_graphs", err, "confirm --zwanzig-path points to an executable zwanzig binary and the source path is readable") };
    defer result.deinit(allocator);
    if (result.effectiveTerm().failed() or result.timed_out) {
        return .{ .error_value = try graphCommandFailedValue(allocator, argv, context.workspace.root, timeout_ms, result) };
    }
    const dot_scan = context.workspace_store.scanDirectory(allocator, .{ .path = request.output, .suffix = ".dot", .provenance = "static_analysis.zwanzig_graph_verify" }) catch |err| {
        return .{ .error_value = try graphOutputInspectErrorValue(allocator, request.output, err) };
    };
    defer dot_scan.deinit(allocator);
    if (dot_scan.entries.len == 0) return .{ .error_value = try graphOutputMissingValue(allocator, request.output) };

    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_analysis_graphs" });
    try obj.put(allocator, "backend", .{ .string = "zwanzig" });
    try obj.put(allocator, "optional_backend", .{ .bool = true });
    try obj.put(allocator, "mode", .{ .string = request.mode.name() });
    try obj.put(allocator, "mode_flag", .{ .string = request.mode.flag() });
    try obj.put(allocator, "path", try ownedString(allocator, request.path));
    try obj.put(allocator, "output", try ownedString(allocator, request.output));
    try obj.put(allocator, "output_abs", try ownedString(allocator, resolved_output.path));
    return .{ .value = .{ .object = obj } };
}

/// Implements zlint help supports rules workflow logic using caller-owned inputs.
pub fn zlintHelpSupportsRules(help: []const u8) bool {
    return std.mem.indexOf(u8, help, "--rules") != null;
}

/// Most bytes of one backend stream echoed back in a failure result. A capture
/// can reach `command_output_limit` (1 MiB) per stream, and a result that
/// repeats all of it helps nobody: the head is enough to see what went wrong.
pub const failure_preview_bytes: usize = 16 * 1024;

/// Puts the head of a captured stream on `obj` as `<name>`, with
/// `<name>_bytes` (captured length), `<name>_preview_truncated` (the head is
/// shorter than the capture) and `<name>_truncated` (the capture itself
/// stopped at zigars' output limit). Invalid UTF-8, including a sequence cut
/// by the preview boundary, becomes U+FFFD so the value stays valid JSON text.
fn putStreamPreview(allocator: std.mem.Allocator, obj: *std.json.ObjectMap, comptime name: []const u8, bytes: []const u8, capture_truncated: bool) !void {
    const head = bytes[0..@min(bytes.len, failure_preview_bytes)];
    try obj.put(allocator, name, .{ .string = (try safeTextAlloc(allocator, head)).text });
    try obj.put(allocator, name ++ "_bytes", .{ .integer = @intCast(bytes.len) });
    try obj.put(allocator, name ++ "_preview_truncated", .{ .bool = head.len < bytes.len });
    try obj.put(allocator, name ++ "_truncated", .{ .bool = capture_truncated });
}

/// Result for a ZLint run that failed: a non-zero exit or signal without
/// usable findings, a timeout, or output past the capture limit
/// (`error_kind: "output_limit"`). Streams are bounded previews; allocation
/// failures propagate.
fn backendCommandFailedValue(allocator: std.mem.Allocator, tool_name: []const u8, operation: []const u8, result: ports.CommandResult) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const output_limit_exceeded = result.stdout_truncated or result.stderr_truncated;
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = tool_name });
    try obj.put(allocator, "ok", .{ .bool = false });
    try obj.put(allocator, "backend", .{ .string = "zlint" });
    try obj.put(allocator, "optional_backend", .{ .bool = true });
    try obj.put(allocator, "operation", try ownedString(allocator, operation));
    try obj.put(allocator, "error_kind", .{ .string = if (output_limit_exceeded) "output_limit" else "command_failed" });
    try obj.put(allocator, "term", try commandTermValue(allocator, result.effectiveTerm()));
    try obj.put(allocator, "timed_out", .{ .bool = result.timed_out });
    try putStreamPreview(allocator, &obj, "stdout", result.stdout, result.stdout_truncated);
    try putStreamPreview(allocator, &obj, "stderr", result.stderr, result.stderr_truncated);
    try obj.put(allocator, "output_limit_exceeded", .{ .bool = output_limit_exceeded });
    if (output_limit_exceeded) {
        try obj.put(allocator, "output_limit_bytes", .{ .integer = @intCast(command_output_limit) });
        try obj.put(allocator, "output_limit_mode", .{ .string = command_output_limit_mode });
        try obj.put(allocator, "resolution", .{ .string = "ZLint wrote more than zigars captures per stream (output_limit_bytes), so its JSON was cut off and cannot be read as findings. Lint a narrower path or select fewer rules." });
    } else {
        try obj.put(allocator, "resolution", .{ .string = "Inspect ZLint stdout/stderr and confirm the selected path, config, and rules are supported by the configured binary." });
    }
    return .{ .object = obj };
}

/// Serializes zlint rules unavailable fields into an allocator-owned JSON value; allocation failures propagate.
fn zlintRulesUnavailableValue(allocator: std.mem.Allocator, help: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_zlint_rules" });
    try obj.put(allocator, "ok", .{ .bool = true });
    try obj.put(allocator, "backend", .{ .string = "zlint" });
    try obj.put(allocator, "optional_backend", .{ .bool = true });
    try obj.put(allocator, "rules_available", .{ .bool = false });
    try obj.put(allocator, "rules", .{ .array = std.json.Array.init(allocator) });
    try obj.put(allocator, "rule_count", .{ .integer = 0 });
    try obj.put(allocator, "capabilities", try zlintCapabilitiesValue(allocator, help));
    try obj.put(allocator, "resolution", .{ .string = "The configured ZLint binary does not expose a rule-catalog flag; diagnostics, SARIF conversion, AST refs, and apply-gated fixes can still be used when supported." });
    return .{ .object = obj };
}

/// Serializes zlint capabilities fields into an allocator-owned JSON value; allocation failures propagate.
fn zlintCapabilitiesValue(allocator: std.mem.Allocator, help: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "format_json", .{ .bool = std.mem.indexOf(u8, help, "--format") != null });
    try obj.put(allocator, "fix", .{ .bool = std.mem.indexOf(u8, help, "--fix") != null });
    try obj.put(allocator, "fix_dangerously", .{ .bool = std.mem.indexOf(u8, help, "--fix-dangerously") != null });
    try obj.put(allocator, "print_ast", .{ .bool = std.mem.indexOf(u8, help, "--print-ast") != null });
    try obj.put(allocator, "rules", .{ .bool = zlintHelpSupportsRules(help) });
    try obj.put(allocator, "help_preview", try ownedString(allocator, help[0..@min(help.len, 2048)]));
    return .{ .object = obj };
}

/// Serializes malformed backend output fields into an allocator-owned JSON value; allocation failures propagate.
fn malformedBackendOutputValue(allocator: std.mem.Allocator, tool_name: []const u8, stdout: []const u8, stderr: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = tool_name });
    try obj.put(allocator, "ok", .{ .bool = false });
    try obj.put(allocator, "backend", .{ .string = "zlint" });
    try obj.put(allocator, "optional_backend", .{ .bool = true });
    try obj.put(allocator, "error_kind", .{ .string = "backend_output_malformed" });
    try obj.put(allocator, "stdout_preview", try ownedString(allocator, stdout[0..@min(stdout.len, 4096)]));
    try obj.put(allocator, "stderr_preview", try ownedString(allocator, stderr[0..@min(stderr.len, 4096)]));
    try obj.put(allocator, "resolution", .{ .string = "Confirm the configured ZLint binary emits JSON with a findings, diagnostics, or rules array." });
    return .{ .object = obj };
}

/// Serializes lint findings result fields into an allocator-owned JSON value; allocation failures propagate.
fn lintFindingsResultValue(allocator: std.mem.Allocator, tool_name: []const u8, backend: []const u8, findings: std.json.Array) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = tool_name });
    try obj.put(allocator, "ok", .{ .bool = true });
    try obj.put(allocator, "backend", try ownedString(allocator, backend));
    try obj.put(allocator, "optional_backend", .{ .bool = true });
    try obj.put(allocator, "findings", .{ .array = findings });
    try obj.put(allocator, "summary", try summaryValue(allocator, findings));
    try obj.put(allocator, "evidence_sources", try stringArrayValue(allocator, &.{"zlint"}));
    return .{ .object = obj };
}

/// Serializes zlint fix preview fields into an allocator-owned JSON value; allocation failures propagate.
fn zlintFixPreviewValue(allocator: std.mem.Allocator, argv: []const []const u8, dangerous: bool) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_zlint_fix" });
    try obj.put(allocator, "backend", .{ .string = "zlint" });
    try obj.put(allocator, "optional_backend", .{ .bool = true });
    try obj.put(allocator, "apply", .{ .bool = false });
    try obj.put(allocator, "applied", .{ .bool = false });
    try obj.put(allocator, "requires_apply", .{ .bool = true });
    try obj.put(allocator, "dangerous", .{ .bool = dangerous });
    try obj.put(allocator, "argv", try argvValue(allocator, argv));
    try obj.put(allocator, "resolution", .{ .string = "Review the ZLint fix command and rerun with apply=true to let ZLint mutate workspace source files." });
    return .{ .object = obj };
}

/// Result for a ZLint fix run that completed. `findings` is what ZLint still
/// reports after fixing, or null when its output could not be read as findings
/// (not JSON, or cut off at the capture limit): the result then says
/// `findings_parse_failed` and carries no `summary`, because "unknown" must not
/// read as "zero findings left". Allocation failures propagate.
fn zlintFixAppliedValue(allocator: std.mem.Allocator, argv: []const []const u8, dangerous: bool, result: ports.CommandResult, findings: ?std.json.Array) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_zlint_fix" });
    try obj.put(allocator, "ok", .{ .bool = true });
    try obj.put(allocator, "backend", .{ .string = "zlint" });
    try obj.put(allocator, "optional_backend", .{ .bool = true });
    try obj.put(allocator, "apply", .{ .bool = true });
    try obj.put(allocator, "applied", .{ .bool = true });
    try obj.put(allocator, "dangerous", .{ .bool = dangerous });
    try obj.put(allocator, "argv", try argvValue(allocator, argv));
    try obj.put(allocator, "stdout_preview", try ownedString(allocator, result.stdout[0..@min(result.stdout.len, 4096)]));
    try obj.put(allocator, "stderr_preview", try ownedString(allocator, result.stderr[0..@min(result.stderr.len, 4096)]));
    try obj.put(allocator, "findings_parse_failed", .{ .bool = findings == null });
    if (findings) |remaining| {
        try obj.put(allocator, "findings_after_fix", .{ .array = remaining });
        try obj.put(allocator, "summary", try summaryValue(allocator, remaining));
    } else {
        try obj.put(allocator, "findings_after_fix", .null);
        try obj.put(allocator, "source_may_be_modified", .{ .bool = true });
        try obj.put(allocator, "output_limit_exceeded", .{ .bool = result.stdout_truncated });
        try obj.put(allocator, "resolution", .{ .string = "ZLint ran with its fix flag, but its output could not be read as findings, so what remains is unknown (not zero). Review the edits (for example git diff) and run zig_zlint on the same path to see the remaining findings." });
    }
    return .{ .object = obj };
}

/// Result for a ZLint fix run that failed or timed out after it was started.
/// The command-failure fields are the same as for diagnostics; on top of them
/// the result states that the backend was launched in fix mode, so files under
/// the selected path may already have been rewritten.
fn zlintFixFailedValue(allocator: std.mem.Allocator, argv: []const []const u8, dangerous: bool, result: ports.CommandResult) !std.json.Value {
    var value = try backendCommandFailedValue(allocator, "zig_zlint_fix", "fix", result);
    const obj = &value.object;
    try obj.put(allocator, "apply", .{ .bool = true });
    try obj.put(allocator, "source_may_be_modified", .{ .bool = true });
    try obj.put(allocator, "dangerous", .{ .bool = dangerous });
    try obj.put(allocator, "argv", try argvValue(allocator, argv));
    try obj.put(allocator, "resolution", .{ .string = "ZLint was started with its fix flag and then failed, so it may already have rewritten files under the selected path. Review the working tree (for example git diff) before retrying, then inspect stdout/stderr for the failure." });
    return value;
}

/// Parses backend JSON (accepting top-level array, or a `findings`/`diagnostics`/
/// `results` array) and normalizes each entry into the common finding shape with a
/// stable comparison_key and fingerprint. Empty/blank input yields an empty array.
/// Returns an allocator-owned array value.
pub fn normalizeFindingsText(allocator: std.mem.Allocator, text: []const u8, source: FindingSource) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var findings = std.json.Array.init(allocator);
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) return .{ .array = findings };
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
    defer parsed.deinit();
    const raw = findingsArray(allocator, parsed.value);
    for (raw.items) |item| try findings.append(try normalizeFindingValue(allocator, item, source));
    return .{ .array = findings };
}

/// Implements findings array workflow logic using caller-owned inputs.
fn findingsArray(allocator: std.mem.Allocator, value: std.json.Value) std.json.Array {
    // Keep this logic centralized so callers observe one consistent behavior path.
    switch (value) {
        .array => |array| return array,
        .object => |obj| {
            if (obj.get("findings")) |v| if (v == .array) return v.array;
            if (obj.get("diagnostics")) |v| if (v == .array) return v.array;
            if (obj.get("results")) |v| if (v == .array) return v.array;
        },
        else => {},
    }
    return std.json.Array.init(allocator);
}

/// Serializes normalize finding fields into an allocator-owned JSON value; allocation failures propagate.
fn normalizeFindingValue(allocator: std.mem.Allocator, value: std.json.Value, source: FindingSource) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const obj = switch (value) {
        .object => |o| o,
        else => std.json.ObjectMap.empty,
    };
    const location = switch (obj.get("location") orelse .null) {
        .object => |o| o,
        else => std.json.ObjectMap.empty,
    };
    const file = stringField(obj, "path") orelse stringField(obj, "file") orelse stringField(location, "file") orelse stringField(location, "path") orelse "unknown";
    const line: usize = @intCast(@max(integerField(obj, "line") orelse integerField(location, "line") orelse 1, 1));
    const column: usize = @intCast(@max(integerField(obj, "column") orelse integerField(location, "column") orelse 1, 1));
    const rule = stringField(obj, "rule") orelse stringField(obj, "rule_id") orelse stringField(obj, "code") orelse "unknown";
    const severity = stringField(obj, "severity") orelse stringField(obj, "level") orelse "info";
    const message = stringField(obj, "message") orelse stringField(obj, "title") orelse stringField(obj, "detail") orelse "";
    const finding = try findingValue(allocator, if (source == .zlint) "zlint" else "zwanzig", rule, severity, file, line, column, message, "high");
    var out = finding.object;
    try out.put(allocator, "comparison_key", .{ .string = try std.fmt.allocPrint(allocator, "{s}:{s}:{d}", .{ rule, file, line }) });
    try out.put(allocator, "fingerprint", try fingerprintValue(allocator, .{ .object = out }));
    return .{ .object = out };
}

/// Parses a ZLint rule catalog (array or `{ "rules": [...] }`) into uniform rule
/// objects with id/severity/category/description defaults. Blank input yields an
/// empty array. Returns an allocator-owned array value.
pub fn normalizeRulesText(allocator: std.mem.Allocator, text: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var rules = std.json.Array.init(allocator);
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) return .{ .array = rules };
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
    defer parsed.deinit();
    const raw = switch (parsed.value) {
        .array => |array| array,
        .object => |obj| switch (obj.get("rules") orelse .null) {
            .array => |array| array,
            else => std.json.Array.init(allocator),
        },
        else => std.json.Array.init(allocator),
    };
    for (raw.items) |item| {
        const obj = switch (item) {
            .object => |o| o,
            else => continue,
        };
        var rule = std.json.ObjectMap.empty;
        try rule.put(allocator, "id", if (stringField(obj, "id") orelse stringField(obj, "rule")) |id| try ownedString(allocator, id) else .null);
        try rule.put(allocator, "severity", if (stringField(obj, "severity")) |severity| try ownedString(allocator, severity) else .{ .string = "info" });
        try rule.put(allocator, "category", if (stringField(obj, "category")) |category| try ownedString(allocator, category) else .null);
        try rule.put(allocator, "description", if (stringField(obj, "description") orelse stringField(obj, "message")) |description| try ownedString(allocator, description) else .null);
        try rule.put(allocator, "source", .{ .string = "zlint" });
        try rules.append(.{ .object = rule });
    }
    return .{ .array = rules };
}

/// Serializes sarif result fields into an allocator-owned JSON value; allocation failures propagate.
fn sarifResultValue(allocator: std.mem.Allocator, tool_name: []const u8, findings: std.json.Array) !std.json.Value {
    var results = std.json.Array.init(allocator);
    for (findings.items) |finding| try results.append(try sarifFindingValue(allocator, finding));
    var driver = std.json.ObjectMap.empty;
    try driver.put(allocator, "name", .{ .string = "ZLint" });
    try driver.put(allocator, "informationUri", .{ .string = "https://github.com/" });
    var tool = std.json.ObjectMap.empty;
    try tool.put(allocator, "driver", .{ .object = driver });
    var run = std.json.ObjectMap.empty;
    try run.put(allocator, "tool", .{ .object = tool });
    try run.put(allocator, "results", .{ .array = results });
    var runs = std.json.Array.init(allocator);
    try runs.append(.{ .object = run });
    var sarif = std.json.ObjectMap.empty;
    try sarif.put(allocator, "version", .{ .string = "2.1.0" });
    try sarif.put(allocator, "$schema", .{ .string = "https://json.schemastore.org/sarif-2.1.0.json" });
    try sarif.put(allocator, "runs", .{ .array = runs });
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = tool_name });
    try obj.put(allocator, "backend", .{ .string = "zlint" });
    try obj.put(allocator, "sarif", .{ .object = sarif });
    try obj.put(allocator, "summary", try summaryValue(allocator, findings));
    return .{ .object = obj };
}

/// Serializes sarif finding fields into an allocator-owned JSON value; allocation failures propagate.
fn sarifFindingValue(allocator: std.mem.Allocator, finding: std.json.Value) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const obj = finding.object;
    const loc = if (obj.get("location")) |value| switch (value) {
        .object => |o| o,
        else => std.json.ObjectMap.empty,
    } else std.json.ObjectMap.empty;
    var region = std.json.ObjectMap.empty;
    try region.put(allocator, "startLine", .{ .integer = integerField(loc, "line") orelse 1 });
    try region.put(allocator, "startColumn", .{ .integer = integerField(loc, "column") orelse 1 });
    var artifact = std.json.ObjectMap.empty;
    try artifact.put(allocator, "uri", if (stringField(loc, "file")) |file| try ownedString(allocator, file) else .{ .string = "unknown" });
    var physical = std.json.ObjectMap.empty;
    try physical.put(allocator, "artifactLocation", .{ .object = artifact });
    try physical.put(allocator, "region", .{ .object = region });
    var location = std.json.ObjectMap.empty;
    try location.put(allocator, "physicalLocation", .{ .object = physical });
    var locations = std.json.Array.init(allocator);
    try locations.append(.{ .object = location });
    var message = std.json.ObjectMap.empty;
    try message.put(allocator, "text", if (stringField(obj, "message")) |text| try ownedString(allocator, text) else .{ .string = "" });
    var out = std.json.ObjectMap.empty;
    try out.put(allocator, "ruleId", if (stringField(obj, "rule")) |rule| try ownedString(allocator, rule) else .{ .string = "unknown" });
    try out.put(allocator, "level", try ownedString(allocator, sarifLevel(stringField(obj, "severity") orelse "info")));
    try out.put(allocator, "message", .{ .object = message });
    try out.put(allocator, "locations", .{ .array = locations });
    return .{ .object = out };
}

/// Implements sarif level workflow logic using caller-owned inputs.
fn sarifLevel(severity: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(severity, "error")) return "error";
    if (std.ascii.eqlIgnoreCase(severity, "warning") or std.ascii.eqlIgnoreCase(severity, "warn")) return "warning";
    return "note";
}

/// Reconciles normalized zlint and zwanzig findings by comparison_key into four
/// buckets: consensus (same key and severity, high confidence), disagreements
/// (same key, differing severity), and each backend's findings unique to it.
/// Returns an allocator-owned result object.
pub fn lintCompareValue(allocator: std.mem.Allocator, zlint: std.json.Array, zwanzig: std.json.Array) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var consensus = std.json.Array.init(allocator);
    var disagreements = std.json.Array.init(allocator);
    var zlint_only = std.json.Array.init(allocator);
    var zwanzig_only = std.json.Array.init(allocator);
    for (zlint.items) |left| {
        if (findByComparisonKey(zwanzig, comparisonKey(left))) |right| {
            if (std.mem.eql(u8, severityOf(left), severityOf(right))) {
                var item = std.json.ObjectMap.empty;
                try item.put(allocator, "source", .{ .string = "consensus" });
                try item.put(allocator, "confidence", .{ .string = "high" });
                try item.put(allocator, "zlint", left);
                try item.put(allocator, "zwanzig", right);
                try consensus.append(.{ .object = item });
            } else {
                try disagreements.append(try pairValue(allocator, left, right));
            }
        } else try zlint_only.append(left);
    }
    for (zwanzig.items) |right| if (findByComparisonKey(zlint, comparisonKey(right)) == null) try zwanzig_only.append(right);
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_lint_compare" });
    try obj.put(allocator, "consensus", .{ .array = consensus });
    try obj.put(allocator, "disagreements", .{ .array = disagreements });
    try obj.put(allocator, "zlint_only", .{ .array = zlint_only });
    try obj.put(allocator, "zwanzig_only", .{ .array = zwanzig_only });
    try obj.put(allocator, "summary", try compareSummaryValue(allocator, consensus, disagreements, zlint_only, zwanzig_only));
    return .{ .object = obj };
}

/// Serializes pair fields into an allocator-owned JSON value; allocation failures propagate.
fn pairValue(allocator: std.mem.Allocator, left: std.json.Value, right: std.json.Value) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "source", .{ .string = "disagreement" });
    try obj.put(allocator, "confidence", .{ .string = "medium" });
    try obj.put(allocator, "zlint", left);
    try obj.put(allocator, "zwanzig", right);
    return .{ .object = obj };
}

/// Serializes compare summary fields into an allocator-owned JSON value; allocation failures propagate.
fn compareSummaryValue(allocator: std.mem.Allocator, consensus: std.json.Array, disagreements: std.json.Array, zlint_only: std.json.Array, zwanzig_only: std.json.Array) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "consensus_count", .{ .integer = @intCast(consensus.items.len) });
    try obj.put(allocator, "disagreement_count", .{ .integer = @intCast(disagreements.items.len) });
    try obj.put(allocator, "zlint_only_count", .{ .integer = @intCast(zlint_only.items.len) });
    try obj.put(allocator, "zwanzig_only_count", .{ .integer = @intCast(zwanzig_only.items.len) });
    return .{ .object = obj };
}

/// Serializes lint profile fields into an allocator-owned JSON value; allocation failures propagate.
pub fn lintProfileValue(allocator: std.mem.Allocator, selected: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var profiles = std.json.Array.init(allocator);
    try profiles.append(try profileValue(allocator, "advisory", true, 9999, false));
    try profiles.append(try profileValue(allocator, "standard", false, 25, true));
    try profiles.append(try profileValue(allocator, "strict", false, 0, true));
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_lint_profile" });
    try obj.put(allocator, "selected", try ownedString(allocator, selected));
    try obj.put(allocator, "profiles", .{ .array = profiles });
    return .{ .object = obj };
}

/// Serializes profile fields into an allocator-owned JSON value; allocation failures propagate.
fn profileValue(allocator: std.mem.Allocator, name: []const u8, allow_warnings: bool, max_warnings: i64, require_backend: bool) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "name", try ownedString(allocator, name));
    try obj.put(allocator, "allow_warnings", .{ .bool = allow_warnings });
    try obj.put(allocator, "max_warnings", .{ .integer = max_warnings });
    try obj.put(allocator, "fail_on_error", .{ .bool = true });
    try obj.put(allocator, "require_configured_linter", .{ .bool = require_backend });
    return .{ .object = obj };
}

/// Returns the gate thresholds for a named profile. Unknown names fall back to
/// the `standard` profile (warnings capped at 25, backend required).
pub fn lintProfileDefaults(name: []const u8) LintProfile {
    if (std.mem.eql(u8, name, "advisory")) return .{ .allow_warnings = true, .max_warnings = 9999, .require_backend = false };
    if (std.mem.eql(u8, name, "strict")) return .{ .allow_warnings = false, .max_warnings = 0, .require_backend = true };
    return .{ .allow_warnings = false, .max_warnings = 25, .require_backend = true };
}

/// Evaluates findings against a gate profile. Errors are always blocking; when
/// warnings are not allowed and their count exceeds `max_warnings`, every warning
/// is promoted to blocking too. `passed` is true only when nothing blocks.
/// Returns an allocator-owned result object.
pub fn lintGateValue(allocator: std.mem.Allocator, findings: std.json.Array, profile: []const u8, allow_warnings: bool, max_warnings: i64) !std.json.Value {
    var blocking = std.json.Array.init(allocator);
    var warning_count: i64 = 0;
    for (findings.items) |finding| {
        const severity = severityOf(finding);
        if (std.ascii.eqlIgnoreCase(severity, "error")) try blocking.append(finding);
        if (std.ascii.eqlIgnoreCase(severity, "warning") or std.ascii.eqlIgnoreCase(severity, "warn")) warning_count += 1;
    }
    // Over-budget warnings are all-or-nothing: exceeding the cap promotes every
    // warning to blocking, not just the ones past the threshold.
    if (!allow_warnings and warning_count > max_warnings) for (findings.items) |finding| {
        const severity = severityOf(finding);
        if (std.ascii.eqlIgnoreCase(severity, "warning") or std.ascii.eqlIgnoreCase(severity, "warn")) try blocking.append(finding);
    };
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_lint_gate" });
    try obj.put(allocator, "profile", try ownedString(allocator, profile));
    try obj.put(allocator, "passed", .{ .bool = blocking.items.len == 0 });
    try obj.put(allocator, "blocking_findings", .{ .array = blocking });
    try obj.put(allocator, "summary", try summaryValue(allocator, findings));
    return .{ .object = obj };
}

/// Triages findings into safe/risky/manual fix buckets by message and severity
/// keywords. Preview-only: it never edits files and points callers at the
/// apply-gated `zig_zlint_fix` tool. Returns an allocator-owned result object.
pub fn fixPlanValue(allocator: std.mem.Allocator, findings: std.json.Array) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var safe = std.json.Array.init(allocator);
    var risky = std.json.Array.init(allocator);
    var manual = std.json.Array.init(allocator);
    for (findings.items) |finding| {
        const message = stringField(finding.object, "message") orelse "";
        if (std.mem.indexOf(u8, message, "format") != null or std.mem.indexOf(u8, message, "unused") != null) try safe.append(finding) else if (std.ascii.eqlIgnoreCase(severityOf(finding), "error")) try risky.append(finding) else try manual.append(finding);
    }
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_lint_fix_plan" });
    try obj.put(allocator, "preview_only", .{ .bool = true });
    try obj.put(allocator, "apply_supported", .{ .bool = true });
    try obj.put(allocator, "apply_tool", .{ .string = "zig_zlint_fix" });
    try obj.put(allocator, "safe", .{ .array = safe });
    try obj.put(allocator, "risky", .{ .array = risky });
    try obj.put(allocator, "manual", .{ .array = manual });
    return .{ .object = obj };
}

/// Diffs current findings against a stored baseline (new / accepted / resolved).
/// Source-mutating: writes the recomputed baseline to `output` only when `apply`
/// is true. Returns an allocator-owned result object.
pub fn lintBaseline(allocator: std.mem.Allocator, context: app_context.StaticAnalysisContext, findings: std.json.Array, baseline: std.json.Array, apply: bool, output: []const u8) LintError!std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const value = try baselineValue(allocator, findings, baseline);
    if (apply) {
        const bytes = try serializeAlloc(allocator, value);
        defer allocator.free(bytes);
        _ = try context.workspace_store.write(.{
            .path = output,
            .bytes = bytes,
            .provenance = "static_analysis.lint_baseline",
        });
    }
    return value;
}

/// Partitions findings vs baseline by comparison_key: `new_findings` are absent
/// from the baseline, `accepted_findings` already in it, `resolved_findings` are
/// baseline entries no longer present. Returns an allocator-owned result object.
pub fn baselineValue(allocator: std.mem.Allocator, findings: std.json.Array, baseline: std.json.Array) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var current = std.json.Array.init(allocator);
    var accepted = std.json.Array.init(allocator);
    var resolved = std.json.Array.init(allocator);
    for (findings.items) |finding| if (findByComparisonKey(baseline, comparisonKey(finding)) == null) try current.append(finding) else try accepted.append(finding);
    for (baseline.items) |old| if (findByComparisonKey(findings, comparisonKey(old)) == null) try resolved.append(old);
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_lint_baseline" });
    try obj.put(allocator, "new_findings", .{ .array = current });
    try obj.put(allocator, "accepted_findings", .{ .array = accepted });
    try obj.put(allocator, "resolved_findings", .{ .array = resolved });
    try obj.put(allocator, "baseline_count", .{ .integer = @intCast(findings.items.len) });
    return .{ .object = obj };
}

/// Splits findings into suppressed vs active using a suppressions list (matched by
/// comparison_key), and flags suppressions that no longer match any finding as
/// stale. Returns an allocator-owned result object.
pub fn suppressionsValue(allocator: std.mem.Allocator, findings: std.json.Array, suppressions_text: []const u8) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const suppressions = normalizeFindingsText(allocator, suppressions_text, .zlint) catch std.json.Value{ .array = std.json.Array.init(allocator) };
    var suppressed = std.json.Array.init(allocator);
    var active = std.json.Array.init(allocator);
    var stale = std.json.Array.init(allocator);
    for (findings.items) |finding| if (findByComparisonKey(suppressions.array, comparisonKey(finding)) != null) try suppressed.append(finding) else try active.append(finding);
    for (suppressions.array.items) |suppression| if (findByComparisonKey(findings, comparisonKey(suppression)) == null) try stale.append(suppression);
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_lint_suppressions" });
    try obj.put(allocator, "suppressed", .{ .array = suppressed });
    try obj.put(allocator, "active", .{ .array = active });
    try obj.put(allocator, "stale_suppressions", .{ .array = stale });
    return .{ .object = obj };
}

/// Computes the before/after finding trend by comparison_key: `new_findings`
/// appear only in `after`, `resolved_findings` only in `before`, the rest persist.
/// Returns an allocator-owned result object.
pub fn trendValue(allocator: std.mem.Allocator, before: std.json.Array, after: std.json.Array) !std.json.Value {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var new_findings = std.json.Array.init(allocator);
    var resolved = std.json.Array.init(allocator);
    var persistent = std.json.Array.init(allocator);
    for (after.items) |finding| if (findByComparisonKey(before, comparisonKey(finding)) == null) try new_findings.append(finding) else try persistent.append(finding);
    for (before.items) |finding| if (findByComparisonKey(after, comparisonKey(finding)) == null) try resolved.append(finding);
    var obj = std.json.ObjectMap.empty;
    try obj.put(allocator, "kind", .{ .string = "zig_lint_trend" });
    try obj.put(allocator, "new_findings", .{ .array = new_findings });
    try obj.put(allocator, "resolved_findings", .{ .array = resolved });
    try obj.put(allocator, "persistent_findings", .{ .array = persistent });
    try obj.put(allocator, "before_count", .{ .integer = @intCast(before.items.len) });
    try obj.put(allocator, "after_count", .{ .integer = @intCast(after.items.len) });
    return .{ .object = obj };
}

const command_runner_fake = @import("../../../testing/fakes/command_runner.zig");
const workspace_store_fake = @import("../../../testing/fakes/workspace_store.zig");
const workspace_scanner_fake = @import("../../../testing/fakes/workspace_scanner.zig");

test "zlint diagnostics rules and fixes exercise command-backed outcomes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var commands = command_runner_fake.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var store = workspace_store_fake.FakeWorkspaceStore.init(std.testing.allocator);
    defer store.deinit();
    var scanner = workspace_scanner_fake.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    const context = testStaticContext(&commands, &store, &scanner);

    try store.expectResolve(.{ .path = "zlint.json", .provenance = "static_analysis.zlint_config" }, "/workspace/zlint.json");
    try store.expectResolve(.{ .path = "src", .provenance = "static_analysis.zlint_path" }, "/workspace/src");
    try commands.expectRun(.{
        .argv = &.{ "zlint-test", "--format", "json", "--config", "/workspace/zlint.json", "--rules", "style", "/workspace/src", "--extra" },
        .cwd = "/workspace",
        .timeout_ms = 55,
        .provenance = "static_analysis.zlint",
    }, .{
        .stdout =
        \\{"diagnostics":[{"rule_id":"style.warn","level":"warn","location":{"path":"src/main.zig","line":4,"column":2},"title":"format this"}]}
        ,
    });
    const diagnostics = try runZlintDiagnostics(allocator, context, .{
        .tool_name = "zig_zlint",
        .path = "src",
        .config = "zlint.json",
        .rules = "style",
        .extra = &.{"--extra"},
        .timeout_ms = 55,
        .sarif = true,
    });
    try std.testing.expectEqualStrings("zig_zlint", diagnostics.object.get("kind").?.string);
    try std.testing.expect(diagnostics.object.get("sarif") != null);

    try commands.expectRun(.{
        .argv = &.{ "zlint-test", "--help" },
        .cwd = "/workspace",
        .timeout_ms = 77,
        .provenance = "static_analysis.zlint_rules_help",
    }, .{ .stdout = "Usage\n--rules\n--format\n--fix\n--fix-dangerously\n--print-ast\n" });
    try commands.expectRun(.{
        .argv = &.{ "zlint-test", "--rules", "--format", "json" },
        .cwd = "/workspace",
        .timeout_ms = 77,
        .provenance = "static_analysis.zlint_rules",
    }, .{ .stdout = "{\"rules\":[{\"rule\":\"style.warn\",\"severity\":\"warning\",\"category\":\"style\",\"message\":\"Keep style tidy\"}]}" });
    const rules = try runZlintRules(allocator, context, .{ .timeout_ms = 77 });
    try std.testing.expectEqual(@as(i64, 1), rules.object.get("rule_count").?.integer);

    try store.expectResolve(.{ .path = "src/main.zig", .provenance = "static_analysis.zlint_fix_path" }, "/workspace/src/main.zig");
    const preview = try runZlintFix(allocator, context, .{
        .path = "src/main.zig",
        .rules = "style",
        .dangerous = true,
        .apply = false,
    });
    try std.testing.expect(!preview.object.get("applied").?.bool);
    try std.testing.expect(preview.object.get("dangerous").?.bool);

    try store.expectResolve(.{ .path = "src/main.zig", .provenance = "static_analysis.zlint_fix_path" }, "/workspace/src/main.zig");
    try commands.expectRun(.{
        .argv = &.{ "zlint-test", "--format", "json", "--fix", "--rules", "style", "/workspace/src/main.zig" },
        .cwd = "/workspace",
        .timeout_ms = 88,
        .provenance = "static_analysis.zlint_fix",
    }, .{ .stdout = "[{\"rule\":\"style.warn\",\"severity\":\"info\",\"path\":\"src/main.zig\",\"line\":1,\"message\":\"fixed\"}]", .stderr = "fixed one\n" });
    const applied = try runZlintFix(allocator, context, .{
        .path = "src/main.zig",
        .rules = "style",
        .apply = true,
        .timeout_ms = 88,
    });
    try std.testing.expect(applied.object.get("applied").?.bool);

    try commands.verify();
    try store.verify();
    try scanner.verify();
}

test "lint backends report failures malformed output and zwanzig command metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var commands = command_runner_fake.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var store = workspace_store_fake.FakeWorkspaceStore.init(std.testing.allocator);
    defer store.deinit();
    var scanner = workspace_scanner_fake.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    const context = testStaticContext(&commands, &store, &scanner);

    try store.expectResolve(.{ .path = "bad", .provenance = "static_analysis.zlint_path" }, "/workspace/bad");
    try commands.expectRun(.{
        .argv = &.{ "zlint-test", "--format", "json", "/workspace/bad" },
        .cwd = "/workspace",
        .timeout_ms = null,
        .provenance = "static_analysis.zlint",
    }, .{ .stdout = "not json", .stderr = "\xffbad", .exit_code = 1, .term = .{ .exited = 1 }, .timed_out = true });
    const failed = try runZlintDiagnostics(allocator, context, .{ .tool_name = "zig_zlint", .path = "bad" });
    try std.testing.expectEqualStrings("command_failed", failed.object.get("error_kind").?.string);

    try store.expectResolve(.{ .path = "malformed", .provenance = "static_analysis.zlint_path" }, "/workspace/malformed");
    try commands.expectRun(.{
        .argv = &.{ "zlint-test", "--format", "json", "/workspace/malformed" },
        .cwd = "/workspace",
        .timeout_ms = null,
        .provenance = "static_analysis.zlint",
    }, .{ .stdout = "{not-json", .stderr = "backend wrote junk" });
    const malformed = try runZlintDiagnostics(allocator, context, .{ .tool_name = "zig_zlint", .path = "malformed" });
    try std.testing.expectEqualStrings("backend_output_malformed", malformed.object.get("error_kind").?.string);

    try commands.expectRunError(.{
        .argv = &.{ "zwanzig-test", "--help" },
        .cwd = "/workspace",
        .timeout_ms = 1,
        .provenance = "static_analysis.zwanzig",
    }, error.FileNotFound);
    const rules = try runZwanzigRules(allocator, context, 0);
    try std.testing.expectEqualStrings("command_error", rules.object.get("kind").?.string);
    try std.testing.expectEqualStrings("zig_zwanzig_rules", rules.object.get("tool").?.string);

    try store.expectResolve(.{ .path = "zwanzig.json", .provenance = "static_analysis.zwanzig_config" }, "/workspace/zwanzig.json");
    try store.expectResolve(.{ .path = "src", .provenance = "static_analysis.zwanzig_path" }, "/workspace/src");
    try commands.expectRun(.{
        .argv = &.{ "zwanzig-test", "--format", "json", "--config", "/workspace/zwanzig.json", "--do", "safety", "--skip", "style", "/workspace/src", "--trace" },
        .cwd = "/workspace",
        .timeout_ms = 66,
        .provenance = "static_analysis.zwanzig",
    }, .{
        .stdout = "src/main.zig:1:1: error: bad\nsrc/main.zig:2:1: note: context\n",
        .stderr = "\xff",
        .duration_ms = 9,
        .stdout_truncated = true,
        .stderr_truncated = true,
    });
    const zwanzig = try runZwanzigLint(allocator, context, .{
        .tool_name = "zig_zwanzig",
        .format = .json,
        .path = "src",
        .config = "zwanzig.json",
        .rules_do = "safety",
        .rules_skip = "style",
        .extra = &.{"--trace"},
        .timeout_ms = 66,
    });
    try std.testing.expectEqualStrings("command", zwanzig.object.get("kind").?.string);
    try std.testing.expect(zwanzig.object.get("stdout_truncated").?.bool);
    try std.testing.expect(zwanzig.object.get("failure_summary").?.object.get("suggested_tools").?.array.items.len == 0);

    try commands.verify();
    try store.verify();
    try scanner.verify();
}

test "lint planning values classify baselines suppressions trends and serialization" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const findings = try normalizeFindingsText(allocator,
        \\{"results":[
        \\{"code":"fmt","severity":"warning","file":"src/a.zig","line":"1","column":"2","detail":"format needed"},
        \\{"rule":"panic","severity":"error","path":"src/b.zig","line":3,"message":"panic risk"},
        \\{"rule":"info","severity":"info","path":"README.md","line":1,"message":"manual review"}
        \\]}
    , .zlint);
    const baseline = try normalizeFindingsText(allocator,
        \\[{"rule":"panic","severity":"error","path":"src/b.zig","line":3,"message":"panic risk"},{"rule":"old","severity":"warning","path":"old.zig","line":1,"message":"old"}]
    , .zlint);

    const profiles = try lintProfileValue(allocator, "advisory");
    try std.testing.expectEqual(@as(usize, 3), profiles.object.get("profiles").?.array.items.len);
    const advisory = lintProfileDefaults("advisory");
    try std.testing.expect(advisory.allow_warnings);
    const standard = lintProfileDefaults("standard");
    try std.testing.expect(standard.max_warnings == 25);

    const plan = try fixPlanValue(allocator, findings.array);
    try std.testing.expectEqual(@as(usize, 1), plan.object.get("safe").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), plan.object.get("risky").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), plan.object.get("manual").?.array.items.len);

    const base = try baselineValue(allocator, findings.array, baseline.array);
    try std.testing.expectEqual(@as(usize, 2), base.object.get("new_findings").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), base.object.get("accepted_findings").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), base.object.get("resolved_findings").?.array.items.len);

    const suppressions = try suppressionsValue(allocator, findings.array,
        \\{"findings":[{"rule":"fmt","severity":"warning","path":"src/a.zig","line":1,"message":"format needed"},{"rule":"stale","severity":"info","path":"stale.zig","line":2,"message":"gone"}]}
    );
    try std.testing.expectEqual(@as(usize, 1), suppressions.object.get("suppressed").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 2), suppressions.object.get("active").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), suppressions.object.get("stale_suppressions").?.array.items.len);

    const trend = try trendValue(allocator, baseline.array, findings.array);
    try std.testing.expectEqual(@as(usize, 2), trend.object.get("new_findings").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), trend.object.get("resolved_findings").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), trend.object.get("persistent_findings").?.array.items.len);

    var store = workspace_store_fake.FakeWorkspaceStore.init(std.testing.allocator);
    defer store.deinit();
    var commands = command_runner_fake.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var scanner = workspace_scanner_fake.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    const expected_baseline_bytes = try serializeAlloc(allocator, base);
    try store.expectWrite(.{
        .path = ".zigars-cache/lint-baseline.json",
        .bytes = expected_baseline_bytes,
        .provenance = "static_analysis.lint_baseline",
    }, .{ .bytes_written = 1 });
    const context = testStaticContext(&commands, &store, &scanner);
    _ = try lintBaseline(allocator, context, findings.array, baseline.array, true, ".zigars-cache/lint-baseline.json");
    try store.verify();
}

test "zwanzig graph errors include command and output metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var commands = command_runner_fake.FakeCommandRunner.init(std.testing.allocator);
    defer commands.deinit();
    var store = workspace_store_fake.FakeWorkspaceStore.init(std.testing.allocator);
    defer store.deinit();
    var scanner = workspace_scanner_fake.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner.deinit();
    const context = testStaticContext(&commands, &store, &scanner);

    try store.expectResolve(.{ .path = "src/main.zig", .provenance = "static_analysis.zwanzig_graph_path" }, "/workspace/src/main.zig");
    try store.expectResolve(.{ .path = ".zigars-cache/graphs", .for_output = true, .provenance = "static_analysis.zwanzig_graph_output" }, "/workspace/.zigars-cache/graphs");
    try store.expectEnsureDir(.{ .path = ".zigars-cache/graphs", .provenance = "static_analysis.zwanzig_graph_output" }, .{});
    try commands.expectRun(.{
        .argv = &.{ "zwanzig-test", "--dump-cfg", "/workspace/.zigars-cache/graphs", "/workspace/src/main.zig", "--trace" },
        .cwd = "/workspace",
        .timeout_ms = 42,
        .provenance = "static_analysis.zwanzig_graph",
    }, .{
        .exit_code = 2,
        .term = .{ .exited = 2 },
        .stdout = "bad\xffgraph",
        .stderr = "mode unsupported",
        .stdout_truncated = true,
        .stderr_truncated = true,
    });
    const failed = try runZwanzigGraph(allocator, context, .{
        .mode = .cfg,
        .path = "src/main.zig",
        .output = ".zigars-cache/graphs",
        .extra = &.{"--trace"},
    });
    try std.testing.expect(failed == .error_value);
    const failed_value = failed.error_value;
    try std.testing.expectEqualStrings("zwanzig_graph_command_failed", failed_value.object.get("code").?.string);
    try std.testing.expectEqualStrings("zwanzig-test --dump-cfg /workspace/.zigars-cache/graphs /workspace/src/main.zig --trace", failed_value.object.get("command").?.string);
    try std.testing.expectEqual(@as(i64, 42), failed_value.object.get("timeout_ms").?.integer);
    try std.testing.expect(failed_value.object.get("stdout_invalid_utf8").?.bool);
    try std.testing.expect(failed_value.object.get("stdout_truncated").?.bool);

    try store.expectResolve(.{ .path = "src/scan.zig", .provenance = "static_analysis.zwanzig_graph_path" }, "/workspace/src/scan.zig");
    try store.expectResolve(.{ .path = ".zigars-cache/scan", .for_output = true, .provenance = "static_analysis.zwanzig_graph_output" }, "/workspace/.zigars-cache/scan");
    try store.expectEnsureDir(.{ .path = ".zigars-cache/scan", .provenance = "static_analysis.zwanzig_graph_output" }, .{});
    try commands.expectRun(.{
        .argv = &.{ "zwanzig-test", "--dump-cfg", "/workspace/.zigars-cache/scan", "/workspace/src/scan.zig" },
        .cwd = "/workspace",
        .timeout_ms = 7,
        .provenance = "static_analysis.zwanzig_graph",
    }, .{});
    try store.expectScanDirectoryError(.{
        .path = ".zigars-cache/scan",
        .suffix = ".dot",
        .provenance = "static_analysis.zwanzig_graph_verify",
    }, error.AccessDenied);
    const inspect_failed = try runZwanzigGraph(allocator, context, .{
        .mode = .cfg,
        .path = "src/scan.zig",
        .output = ".zigars-cache/scan",
        .timeout_ms = 7,
    });
    try std.testing.expect(inspect_failed == .error_value);
    const inspect_value = inspect_failed.error_value;
    try std.testing.expectEqualStrings("inspect_output_directory", inspect_value.object.get("phase").?.string);
    try std.testing.expectEqualStrings("permission", inspect_value.object.get("error_kind").?.string);

    try store.expectResolve(.{ .path = "src/empty.zig", .provenance = "static_analysis.zwanzig_graph_path" }, "/workspace/src/empty.zig");
    try store.expectResolve(.{ .path = ".zigars-cache/empty", .for_output = true, .provenance = "static_analysis.zwanzig_graph_output" }, "/workspace/.zigars-cache/empty");
    try store.expectEnsureDir(.{ .path = ".zigars-cache/empty", .provenance = "static_analysis.zwanzig_graph_output" }, .{});
    try commands.expectRun(.{
        .argv = &.{ "zwanzig-test", "--dump-cfg", "/workspace/.zigars-cache/empty", "/workspace/src/empty.zig" },
        .cwd = "/workspace",
        .timeout_ms = 9,
        .provenance = "static_analysis.zwanzig_graph",
    }, .{});
    try store.expectScanDirectory(.{
        .path = ".zigars-cache/empty",
        .suffix = ".dot",
        .provenance = "static_analysis.zwanzig_graph_verify",
    }, &.{});
    const missing = try runZwanzigGraph(allocator, context, .{
        .mode = .cfg,
        .path = "src/empty.zig",
        .output = ".zigars-cache/empty",
        .timeout_ms = 9,
    });
    try std.testing.expect(missing == .error_value);
    const missing_value = missing.error_value;
    try std.testing.expectEqualStrings("backend_output_malformed", missing_value.object.get("code").?.string);
    try std.testing.expectEqualStrings(".zigars-cache/empty", missing_value.object.get("output").?.string);

    try commands.verify();
    try store.verify();
    try scanner.verify();
}

test "lint helper edge branches normalize fallback values and command insight metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const no_findings = try normalizeFindingsText(allocator, "42", .zlint);
    try std.testing.expectEqual(@as(usize, 0), no_findings.array.items.len);

    var finding_obj = std.json.ObjectMap.empty;
    try finding_obj.put(allocator, "rule", .{ .string = "style.note" });
    try finding_obj.put(allocator, "severity", .{ .string = "info" });
    const sarif = try sarifFindingValue(allocator, .{ .object = finding_obj });
    try std.testing.expectEqualStrings("note", sarif.object.get("level").?.string);

    const fingerprint = try fingerprintValue(allocator, .{ .object = finding_obj });
    try std.testing.expectEqualStrings("unknown:style.note:unknown:0:", fingerprint.string);
    try std.testing.expectEqualStrings("", comparisonKey(.null));
    try std.testing.expectEqualStrings("", severityOf(.{ .bool = false }));

    var numbered = std.json.ObjectMap.empty;
    try numbered.put(allocator, "line", .{ .number_string = "17" });
    try numbered.put(allocator, "bad", .{ .number_string = "nan" });
    try std.testing.expectEqual(@as(i64, 17), integerField(numbered, "line").?);
    try std.testing.expect(integerField(numbered, "bad") == null);

    const warning_insights = try compilerInsightsValue(allocator, "", "src/warn.zig:3:2: warning: expected optional\n", &.{ "zig", "build" });
    try std.testing.expectEqual(@as(i64, 1), warning_insights.object.get("warning_count").?.integer);
    try std.testing.expectEqualStrings("zig ast-check src/warn.zig", warning_insights.object.get("next_command").?.string);

    const plain_command = try compilerNextCommand(allocator, .{
        .severity = "warning",
        .path = "README.md",
        .message = "review docs",
        .raw = "README.md: warning: review docs",
    }, &.{ "zig", "build" });
    try std.testing.expectEqualStrings("zig build", plain_command.string);

    const global_actions = try compilerNextActions(allocator, .{
        .severity = "warning",
        .path = null,
        .message = "global warning",
        .raw = "warning: global warning",
    }, 0);
    try std.testing.expect(std.mem.startsWith(u8, global_actions.array.items[0].string, "Address the primary warning"));

    const plain_summary = try failureSummaryValue(allocator, .null, false, &.{ "zig", "build" });
    try std.testing.expect(plain_summary.object.get("primary").? == .null);
    const path_scope = try likelyFailureScopeValue(allocator, .{ .object = blk: {
        var obj = std.json.ObjectMap.empty;
        try obj.put(allocator, "path", .{ .string = "README.md" });
        break :blk obj;
    } });
    try std.testing.expectEqualStrings("path:README.md", path_scope.string);

    try std.testing.expectEqual(@as(u64, 42), commandTimeout(.{
        .workspace = .{ .root = "/workspace" },
        .timeouts = .{ .command_ms = 42 },
        .workspace_store = undefined,
        .workspace_scanner = undefined,
    }, null));

    const signal_term = try commandTermValue(allocator, .signal);
    const stopped_term = try commandTermValue(allocator, .stopped);
    const unknown_term = try commandTermValue(allocator, .unknown);
    try std.testing.expectEqualStrings("signal", signal_term.object.get("kind").?.string);
    try std.testing.expectEqualStrings("stopped", stopped_term.object.get("kind").?.string);
    try std.testing.expectEqualStrings("unknown", unknown_term.object.get("kind").?.string);
}

test "lint serializers and safe text handle lossy bytes and escaped JSON primitives" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const lossy = try safeTextAlloc(allocator, "a\xff\xe2\x82\xac\xe2");
    try std.testing.expect(lossy.invalid_utf8);
    try std.testing.expectEqual(@as(usize, 6), lossy.byte_count);
    try std.testing.expect(std.mem.indexOf(u8, lossy.text, &std.unicode.replacement_character_utf8) != null);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try serializeValue(allocator, &out, .null);
    try out.append(allocator, ' ');
    try serializeValue(allocator, &out, .{ .bool = true });
    try out.append(allocator, ' ');
    try serializeValue(allocator, &out, .{ .float = 1.5 });
    try out.append(allocator, ' ');
    try serializeValue(allocator, &out, .{ .number_string = "27" });
    try std.testing.expectEqualStrings("null true 1.5 27", out.items);

    const escaped = try serializeAlloc(allocator, .{ .string = "\"\\\n\r\t\x01" });
    try std.testing.expectEqualStrings("\"\\\"\\\\\\n\\r\\t\\u0001\"", escaped);
}

test "normalizeFindingsText and normalizeRulesText free the input parse handle (non-arena leak guard)" {
    // These builders are arena-masked in production: they intentionally leak their
    // partial output on OOM. To isolate the `defer parsed.deinit()` fix we run the
    // success path under a tracking allocator, free only the builder-owned output,
    // then assert nothing remains live. Without the deinit, the parse arena chunks
    // stay live and the final assertion fails.
    var tracker = TrackingAllocator.init(std.testing.allocator);
    defer tracker.deinit();
    const allocator = tracker.allocator();

    const findings = try normalizeFindingsText(allocator,
        \\{"findings":[{"rule":"r1","severity":"error","path":"a.zig","line":3,"column":2,"message":"m"}]}
    , .zlint);
    try std.testing.expectEqual(@as(usize, 1), findings.array.items.len);
    tracker.freeJsonValue(findings);

    const findings_array = try normalizeFindingsText(allocator,
        \\[{"rule":"r2","severity":"warning","file":"b.zig","message":"n"}]
    , .zwanzig);
    tracker.freeJsonValue(findings_array);

    const rules = try normalizeRulesText(allocator,
        \\{"rules":[{"id":"r1","severity":"error","category":"c","description":"d"}]}
    );
    try std.testing.expectEqual(@as(usize, 1), rules.array.items.len);
    tracker.freeJsonValue(rules);

    // All builder-owned output was freed; any remaining live bytes are a leaked
    // parse handle (the bug this guards against).
    try std.testing.expectEqual(@as(usize, 0), tracker.liveCount());
}

/// Test allocator that tracks live allocations so a JSON output tree can be freed
/// without touching borrowed/static string slices, isolating internal parse leaks.
const TrackingAllocator = struct {
    backing: std.mem.Allocator,
    live: std.AutoHashMap(usize, void),

    fn init(backing: std.mem.Allocator) TrackingAllocator {
        return .{ .backing = backing, .live = std.AutoHashMap(usize, void).init(backing) };
    }

    fn deinit(self: *TrackingAllocator) void {
        self.live.deinit();
    }

    fn allocator(self: *TrackingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn liveCount(self: *TrackingAllocator) usize {
        return self.live.count();
    }

    /// Frees a JSON value tree, freeing only string slices this allocator handed out.
    fn freeJsonValue(self: *TrackingAllocator, value: std.json.Value) void {
        // Keep this logic centralized so callers observe one consistent behavior path.
        switch (value) {
            .array => |array| {
                for (array.items) |item| self.freeJsonValue(item);
                var owned = array;
                owned.deinit();
            },
            .object => |object| {
                var owned = object;
                var it = owned.iterator();
                while (it.next()) |entry| self.freeJsonValue(entry.value_ptr.*);
                owned.deinit(self.allocator());
            },
            .string => |string| {
                if (string.len != 0 and self.live.contains(@intFromPtr(string.ptr))) {
                    self.allocator().free(string);
                }
            },
            else => {},
        }
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.backing.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.live.put(@intFromPtr(ptr), {}) catch {
            self.backing.rawFree(ptr[0..len], alignment, ret_addr);
            return null;
        };
        return ptr;
    }

    fn resize(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawResize(buf, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        const new_ptr = self.backing.rawRemap(buf, alignment, new_len, ret_addr) orelse return null;
        if (new_ptr != buf.ptr) {
            _ = self.live.remove(@intFromPtr(buf.ptr));
            self.live.put(@intFromPtr(new_ptr), {}) catch {};
        }
        return new_ptr;
    }

    fn free(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        _ = self.live.remove(@intFromPtr(buf.ptr));
        self.backing.rawFree(buf, alignment, ret_addr);
    }
};

test "lint builders and temporary buffers clean up after allocator failure" {
    var argv_buf: [1]u8 = undefined;
    var zlint_fba = std.heap.FixedBufferAllocator.init(&argv_buf);
    try std.testing.expectError(error.OutOfMemory, buildZlintArgv(zlint_fba.allocator(), .{
        .executable = "zlint",
        .path = "src",
        .config = "zlint.json",
        .rules = "style",
        .extra = &.{"--extra"},
    }));

    var fix_fba = std.heap.FixedBufferAllocator.init(&argv_buf);
    try std.testing.expectError(error.OutOfMemory, buildZlintFixArgv(fix_fba.allocator(), .{
        .executable = "zlint",
        .path = "src",
        .config = "zlint.json",
        .rules = "style",
        .extra = &.{"--extra"},
    }, true));

    var lint_fba = std.heap.FixedBufferAllocator.init(&argv_buf);
    try std.testing.expectError(error.OutOfMemory, buildZwanzigLintArgv(lint_fba.allocator(), .{
        .executable = "zwanzig",
        .format = .json,
        .path = "src",
        .config = "zwanzig.json",
        .rules_do = "safety",
        .rules_skip = "style",
        .extra = &.{"--extra"},
    }));

    var graph_fba = std.heap.FixedBufferAllocator.init(&argv_buf);
    try std.testing.expectError(error.OutOfMemory, buildZwanzigGraphArgv(graph_fba.allocator(), .{
        .executable = "zwanzig",
        .mode = .cfg,
        .source_path = "src/main.zig",
        .output_dir = ".zigars-cache/graphs",
        .extra = &.{"--extra"},
    }));

    var text_buf: [2]u8 = undefined;
    var text_fba = std.heap.FixedBufferAllocator.init(&text_buf);
    try std.testing.expectError(error.OutOfMemory, safeTextAlloc(text_fba.allocator(), "\xff"));

    var command_buf: [2]u8 = undefined;
    var command_fba = std.heap.FixedBufferAllocator.init(&command_buf);
    try std.testing.expectError(error.OutOfMemory, commandString(command_fba.allocator(), &.{ "zig", "build" }));

    var serialize_buf: [1]u8 = undefined;
    var serialize_fba = std.heap.FixedBufferAllocator.init(&serialize_buf);
    try std.testing.expectError(error.OutOfMemory, serializeAlloc(serialize_fba.allocator(), .{ .string = "long" }));
}

/// Implements test static context workflow logic using caller-owned inputs.
fn testStaticContext(
    commands: *command_runner_fake.FakeCommandRunner,
    store: *workspace_store_fake.FakeWorkspaceStore,
    scanner: *workspace_scanner_fake.FakeWorkspaceScanner,
) app_context.StaticAnalysisContext {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return .{
        .workspace = .{ .root = "/workspace", .cache_root = "/workspace/.zigars-cache" },
        .tool_paths = .{ .zlint = "zlint-test", .zwanzig = "zwanzig-test" },
        .timeouts = .{ .command_ms = 42 },
        .command_runner = commands.port(),
        .workspace_store = store.port(),
        .workspace_scanner = scanner.port(),
    };
}
