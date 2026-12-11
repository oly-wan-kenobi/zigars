//! Pins lint_intelligence behavior: deterministic finding normalization, zlint vs
//! zwanzig consensus comparison, gate/profile/baseline/trend partitioning, and that
//! backend runs stay apply-gated and go through the workspace and command ports.
const std = @import("std");

const app_context = @import("../../context.zig");
const ports = @import("../../ports.zig");
const lint_intelligence = @import("lint_intelligence.zig");
const fakes = @import("../../../testing/fakes/root.zig");

test "normalizes findings and compares consensus" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const text = "{\"findings\":[{\"rule\":\"lint.rule\",\"severity\":\"warning\",\"path\":\"src/main.zig\",\"line\":2,\"column\":3,\"message\":\"warn\"}]}";
    const zlint = try lint_intelligence.normalizeFindingsText(allocator, text, .zlint);
    const zwanzig = try lint_intelligence.normalizeFindingsText(allocator, text, .zwanzig);
    try std.testing.expectEqual(@as(usize, 1), zlint.array.items.len);
    const compared = try lint_intelligence.lintCompareValue(allocator, zlint.array, zwanzig.array);
    try std.testing.expectEqual(@as(i64, 1), compared.object.get("summary").?.object.get("consensus_count").?.integer);
}

test "lint gate blocks errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const findings = try lint_intelligence.normalizeFindingsText(arena.allocator(), "[{\"rule\":\"r\",\"severity\":\"error\",\"path\":\"a.zig\",\"line\":1,\"message\":\"bad\"}]", .zlint);
    const gate = try lint_intelligence.lintGateValue(arena.allocator(), findings.array, "standard", false, 0);
    try std.testing.expect(!gate.object.get("passed").?.bool);
}

test "strict lint profile blocks warnings by default" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const findings = try lint_intelligence.normalizeFindingsText(arena.allocator(), "[{\"rule\":\"r\",\"severity\":\"warning\",\"path\":\"a.zig\",\"line\":1,\"message\":\"warn\"}]", .zlint);
    const defaults = lint_intelligence.lintProfileDefaults("strict");
    const gate = try lint_intelligence.lintGateValue(arena.allocator(), findings.array, "strict", defaults.allow_warnings, defaults.max_warnings);
    try std.testing.expect(!gate.object.get("passed").?.bool);
}

test "zlint rules fallback reflects help capabilities" {
    try std.testing.expect(!lint_intelligence.zlintHelpSupportsRules("Usage: zlint [options]\n--fix\n--print-ast <file>\n"));
    try std.testing.expect(lint_intelligence.zlintHelpSupportsRules("fake\n--rules --format json\n"));
}

test "zwanzig argv builders use supported typed flags" {
    const lint_argv = try lint_intelligence.buildZwanzigLintArgv(std.testing.allocator, .{
        .executable = "zwanzig",
        .format = .sarif,
        .path = "/workspace/src",
        .config = "/workspace/zwanzig.json",
        .rules_do = "empty-catch-engine",
        .rules_skip = "style",
        .extra = &.{"--verbose"},
    });
    defer std.testing.allocator.free(lint_argv);
    const expected = [_][]const u8{ "zwanzig", "--format", "sarif", "--config", "/workspace/zwanzig.json", "--do", "empty-catch-engine", "--skip", "style", "/workspace/src", "--verbose" };
    try std.testing.expectEqual(expected.len, lint_argv.len);
    for (expected, lint_argv) |expected_arg, actual_arg| try std.testing.expectEqualStrings(expected_arg, actual_arg);

    const graph_argv = try lint_intelligence.buildZwanzigGraphArgv(std.testing.allocator, .{
        .executable = "zwanzig",
        .mode = .cfg,
        .source_path = "/workspace/src/main.zig",
        .output_dir = "/workspace/.zigars-cache/graphs",
    });
    defer std.testing.allocator.free(graph_argv);
    try std.testing.expectEqualStrings("--dump-cfg", graph_argv[1]);
}

test "zlint diagnostics classifies command port timeout without MCP result assertions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var command_fake = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command_fake.deinit();
    var store_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer store_fake.deinit();
    var scanner_fake = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner_fake.deinit();

    try store_fake.expectResolve(.{ .path = "src", .provenance = "static_analysis.zlint_path" }, "/workspace/src");
    try command_fake.expectRunError(.{
        .argv = &.{ "zlint-bin", "--format", "json", "/workspace/src" },
        .cwd = "/workspace",
        .timeout_ms = 10,
        .provenance = "static_analysis.zlint",
    }, error.Timeout);

    const value = try lint_intelligence.runZlintDiagnostics(arena.allocator(), .{
        .workspace = .{ .root = "/workspace" },
        .tool_paths = .{ .zlint = "zlint-bin" },
        .command_runner = command_fake.port(),
        .workspace_store = store_fake.port(),
        .workspace_scanner = scanner_fake.port(),
    }, .{
        .tool_name = "zig_zlint",
        .path = "src",
        .timeout_ms = 10,
    });

    try std.testing.expectEqualStrings("backend_error", value.object.get("kind").?.string);
    try std.testing.expectEqualStrings("zlint", value.object.get("backend").?.string);
    try std.testing.expectEqualStrings("timeout", value.object.get("error_kind").?.string);
    try store_fake.verify();
    try command_fake.verify();
}

test "zlint diagnostics success can render SARIF from normalized findings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var command_fake = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command_fake.deinit();
    var store_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer store_fake.deinit();
    var scanner_fake = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner_fake.deinit();

    try store_fake.expectResolve(.{ .path = "src/main.zig", .provenance = "static_analysis.zlint_path" }, "/workspace/src/main.zig");
    try command_fake.expectRun(.{
        .argv = &.{ "zlint-bin", "--format", "json", "/workspace/src/main.zig" },
        .cwd = "/workspace",
        .timeout_ms = 999,
        .provenance = "static_analysis.zlint",
    }, .{
        .stdout =
        \\{"diagnostics":[{"rule_id":"no-empty-catch","level":"error","location":{"path":"src/main.zig","line":5,"column":9},"detail":"empty catch"}]}
        ,
        .duration_ms = 12,
    });

    const value = try lint_intelligence.runZlintDiagnostics(arena.allocator(), .{
        .workspace = .{ .root = "/workspace" },
        .tool_paths = .{ .zlint = "zlint-bin" },
        .command_runner = command_fake.port(),
        .workspace_store = store_fake.port(),
        .workspace_scanner = scanner_fake.port(),
    }, .{
        .tool_name = "zig_zlint",
        .path = "src/main.zig",
        .timeout_ms = 999,
        .sarif = true,
    });

    try std.testing.expectEqualStrings("zig_zlint", value.object.get("kind").?.string);
    const run = value.object.get("sarif").?.object.get("runs").?.array.items[0].object;
    const result = run.get("results").?.array.items[0].object;
    try std.testing.expectEqualStrings("no-empty-catch", result.get("ruleId").?.string);
    try std.testing.expectEqualStrings("error", result.get("level").?.string);
    try store_fake.verify();
    try command_fake.verify();
}

test "zwanzig lint use case resolves inputs and executes through command port" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var command_fake = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command_fake.deinit();
    var store_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer store_fake.deinit();
    var scanner_fake = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner_fake.deinit();

    try store_fake.expectResolve(.{ .path = "zwanzig.toml", .provenance = "static_analysis.zwanzig_config" }, "/workspace/zwanzig.toml");
    try store_fake.expectResolve(.{ .path = "src", .provenance = "static_analysis.zwanzig_path" }, "/workspace/src");
    try command_fake.expectRun(.{
        .argv = &.{ "zwanzig-bin", "--format", "json", "--config", "/workspace/zwanzig.toml", "--do", "rule-a", "--skip", "style", "/workspace/src", "--json-lines" },
        .cwd = "/workspace",
        .timeout_ms = 777,
        .provenance = "static_analysis.zwanzig",
    }, .{
        .stdout = "{\"findings\":[]}\n",
        .duration_ms = 4,
    });

    const value = try lint_intelligence.runZwanzigLint(arena.allocator(), .{
        .workspace = .{ .root = "/workspace" },
        .tool_paths = .{ .zwanzig = "zwanzig-bin" },
        .timeouts = .{ .command_ms = 30_000 },
        .command_runner = command_fake.port(),
        .workspace_store = store_fake.port(),
        .workspace_scanner = scanner_fake.port(),
    }, .{
        .tool_name = "zig_zwanzig",
        .format = .json,
        .path = "src",
        .config = "zwanzig.toml",
        .rules_do = "rule-a",
        .rules_skip = "style",
        .extra = &.{"--json-lines"},
        .timeout_ms = 777,
    });

    try std.testing.expectEqualStrings("zwanzig", value.object.get("backend").?.string);
    try std.testing.expectEqualStrings("zig_zwanzig", value.object.get("tool").?.string);
    try std.testing.expect(value.object.get("ok").?.bool);
    const argv = value.object.get("argv").?.array.items;
    try std.testing.expectEqualStrings("--do", argv[5].string);
    try std.testing.expectEqualStrings("rule-a", argv[6].string);
    try store_fake.verify();
    try command_fake.verify();
}

test "zlint rules use command capability probe before fetching catalog" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var command_fake = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command_fake.deinit();
    var store_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer store_fake.deinit();
    var scanner_fake = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner_fake.deinit();

    try command_fake.expectRun(.{
        .argv = &.{ "zlint-bin", "--help" },
        .cwd = "/workspace",
        .timeout_ms = 222,
        .provenance = "static_analysis.zlint_rules_help",
    }, .{
        .stdout = "usage: zlint --format json --rules --fix --print-ast\n",
    });
    try command_fake.expectRun(.{
        .argv = &.{ "zlint-bin", "--rules", "--format", "json" },
        .cwd = "/workspace",
        .timeout_ms = 222,
        .provenance = "static_analysis.zlint_rules",
    }, .{
        .stdout =
        \\{"rules":[{"id":"no-empty-catch","severity":"warning","category":"style","description":"avoid empty catch"}]}
        ,
    });

    const value = try lint_intelligence.runZlintRules(arena.allocator(), .{
        .workspace = .{ .root = "/workspace" },
        .tool_paths = .{ .zlint = "zlint-bin" },
        .command_runner = command_fake.port(),
        .workspace_store = store_fake.port(),
        .workspace_scanner = scanner_fake.port(),
    }, .{ .timeout_ms = 222 });

    try std.testing.expectEqualStrings("zig_zlint_rules", value.object.get("kind").?.string);
    try std.testing.expectEqual(@as(i64, 1), value.object.get("rule_count").?.integer);
    const rule = value.object.get("rules").?.array.items[0].object;
    try std.testing.expectEqualStrings("no-empty-catch", rule.get("id").?.string);
    try std.testing.expectEqualStrings("zlint", rule.get("source").?.string);
    try command_fake.verify();
    try store_fake.verify();
}

test "zlint rules report unavailable capability from help text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var command_fake = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command_fake.deinit();
    var store_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer store_fake.deinit();
    var scanner_fake = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner_fake.deinit();

    try command_fake.expectRun(.{
        .argv = &.{ "zlint-bin", "--help" },
        .cwd = "/workspace",
        .timeout_ms = 50,
        .provenance = "static_analysis.zlint_rules_help",
    }, .{
        .stdout = "usage: zlint --format json --fix --print-ast\n",
    });

    const value = try lint_intelligence.runZlintRules(arena.allocator(), .{
        .workspace = .{ .root = "/workspace" },
        .tool_paths = .{ .zlint = "zlint-bin" },
        .command_runner = command_fake.port(),
        .workspace_store = store_fake.port(),
        .workspace_scanner = scanner_fake.port(),
    }, .{ .timeout_ms = 50 });

    try std.testing.expect(value.object.get("ok").?.bool);
    try std.testing.expect(!value.object.get("rules_available").?.bool);
    try std.testing.expect(value.object.get("capabilities").?.object.get("format_json").?.bool);
    try std.testing.expect(!value.object.get("capabilities").?.object.get("rules").?.bool);
    try command_fake.verify();
    try store_fake.verify();
}

test "zlint fix preview resolves config and path without executing backend" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var store_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer store_fake.deinit();
    var scanner_fake = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner_fake.deinit();

    try store_fake.expectResolve(.{ .path = "zlint.json", .provenance = "static_analysis.zlint_fix_config" }, "/workspace/zlint.json");
    try store_fake.expectResolve(.{ .path = "src", .provenance = "static_analysis.zlint_fix_path" }, "/workspace/src");

    const value = try lint_intelligence.runZlintFix(arena.allocator(), .{
        .workspace = .{ .root = "/workspace" },
        .tool_paths = .{ .zlint = "zlint-bin" },
        .workspace_store = store_fake.port(),
        .workspace_scanner = scanner_fake.port(),
    }, .{
        .path = "src",
        .config = "zlint.json",
        .rules = "no-empty-catch",
        .extra = &.{"--explain"},
        .dangerous = true,
        .apply = false,
    });

    try std.testing.expectEqualStrings("zig_zlint_fix", value.object.get("kind").?.string);
    try std.testing.expect(!value.object.get("apply").?.bool);
    try std.testing.expect(value.object.get("requires_apply").?.bool);
    try std.testing.expect(value.object.get("dangerous").?.bool);
    const argv = value.object.get("argv").?.array.items;
    try std.testing.expectEqualStrings("--fix-dangerously", argv[3].string);
    try std.testing.expectEqualStrings("--config", argv[4].string);
    try std.testing.expectEqualStrings("/workspace/zlint.json", argv[5].string);
    try std.testing.expectEqualStrings("/workspace/src", argv[8].string);
    try std.testing.expectEqualStrings("--explain", argv[9].string);
    try store_fake.verify();
}

test "zlint fix apply executes backend and returns post-fix findings summary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var command_fake = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command_fake.deinit();
    var store_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer store_fake.deinit();
    var scanner_fake = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner_fake.deinit();

    try store_fake.expectResolve(.{ .path = "src", .provenance = "static_analysis.zlint_fix_path" }, "/workspace/src");
    try command_fake.expectRun(.{
        .argv = &.{ "zlint-bin", "--format", "json", "--fix", "/workspace/src" },
        .cwd = "/workspace",
        .timeout_ms = 10_000,
        .provenance = "static_analysis.zlint_fix",
    }, .{
        .stdout = "{\"findings\":[]}\n",
        .stderr = "fixed 1 file\n",
    });

    const value = try lint_intelligence.runZlintFix(arena.allocator(), .{
        .workspace = .{ .root = "/workspace" },
        .tool_paths = .{ .zlint = "zlint-bin" },
        .command_runner = command_fake.port(),
        .workspace_store = store_fake.port(),
        .workspace_scanner = scanner_fake.port(),
    }, .{
        .path = "src",
        .apply = true,
        .timeout_ms = 10_000,
    });

    try std.testing.expect(value.object.get("applied").?.bool);
    try std.testing.expect(!value.object.get("dangerous").?.bool);
    try std.testing.expectEqual(@as(usize, 0), value.object.get("findings_after_fix").?.array.items.len);
    try std.testing.expectEqual(@as(i64, 0), value.object.get("summary").?.object.get("error_count").?.integer);
    try store_fake.verify();
    try command_fake.verify();
}

test "lint backend argument policy refuses fix flags, response files, owned flags, and outside paths" {
    const Reason = lint_intelligence.ArgRejection.Reason;
    const refused = [_]struct { arg: []const u8, reason: Reason }{
        // Source mutation is reachable only through zig_zlint_fix apply=true.
        .{ .arg = "--fix", .reason = .source_mutating_flag },
        .{ .arg = "--fix-dangerously", .reason = .source_mutating_flag },
        .{ .arg = "--fix=all", .reason = .source_mutating_flag },
        .{ .arg = "-fix", .reason = .source_mutating_flag },
        .{ .arg = "--write", .reason = .source_mutating_flag },
        .{ .arg = "--in-place", .reason = .source_mutating_flag },
        // Response files carry arguments nobody checked.
        .{ .arg = "@/tmp/args.txt", .reason = .response_file },
        .{ .arg = "@args", .reason = .response_file },
        .{ .arg = "--exclude=@list", .reason = .response_file },
        // Flags zigars sets itself, or that belong to a gated argument.
        .{ .arg = "--format", .reason = .wrapper_owned_flag },
        .{ .arg = "--format=sarif", .reason = .wrapper_owned_flag },
        .{ .arg = "--config", .reason = .wrapper_owned_flag },
        .{ .arg = "--config=/etc/zlint.json", .reason = .wrapper_owned_flag },
        .{ .arg = "--rules", .reason = .wrapper_owned_flag },
        .{ .arg = "--stdin", .reason = .wrapper_owned_flag },
        .{ .arg = "--dump-cfg", .reason = .wrapper_owned_flag },
        .{ .arg = "--dump-path-trace=/tmp/out", .reason = .wrapper_owned_flag },
        .{ .arg = "--output", .reason = .wrapper_owned_flag },
        .{ .arg = "-o", .reason = .wrapper_owned_flag },
        // Owned short flags with the value glued on, or inside a cluster of
        // short switches, used to pass because only the bare flag matched.
        .{ .arg = "-o/tmp/escape.json", .reason = .wrapper_owned_flag },
        .{ .arg = "-oreport.json", .reason = .wrapper_owned_flag },
        .{ .arg = "-fjson", .reason = .wrapper_owned_flag },
        .{ .arg = "-fsarif", .reason = .wrapper_owned_flag },
        .{ .arg = "-Sx", .reason = .wrapper_owned_flag },
        .{ .arg = "-vo", .reason = .wrapper_owned_flag },
        .{ .arg = "-vo/tmp/escape", .reason = .wrapper_owned_flag },
        .{ .arg = "-Vf", .reason = .wrapper_owned_flag },
        .{ .arg = "-o=report.json", .reason = .wrapper_owned_flag },
        // A path glued onto any other short flag is held to the workspace.
        .{ .arg = "-I/usr/include", .reason = .outside_path },
        .{ .arg = "-x../outside", .reason = .outside_path },
        .{ .arg = "-V@args", .reason = .response_file },
        // Path operands that leave the workspace.
        .{ .arg = "/etc/passwd", .reason = .outside_path },
        .{ .arg = "../sibling/src", .reason = .outside_path },
        .{ .arg = "src/../../outside.zig", .reason = .outside_path },
        .{ .arg = "~/secrets.zig", .reason = .outside_path },
        .{ .arg = "C:\\Windows\\win.ini", .reason = .outside_path },
        .{ .arg = "--print-ast=/etc/passwd", .reason = .outside_path },
        .{ .arg = "--ignore=../other", .reason = .outside_path },
    };
    for (refused) |case| {
        errdefer std.debug.print("argument: {s}\n", .{case.arg});
        const rejection = lint_intelligence.checkExtraArgs(&.{ "--verbose", case.arg }) orelse return error.TestExpectedRejection;
        try std.testing.expectEqual(case.reason, rejection.reason);
        try std.testing.expectEqualStrings("args", rejection.field);
        try std.testing.expectEqualStrings(case.arg, rejection.arg);
        try std.testing.expect(rejection.reason.expected().len > 0);
        try std.testing.expect(rejection.reason.resolution().len > 0);
    }

    // Ordinary backend switches and workspace-relative operands pass.
    try std.testing.expectEqual(@as(?lint_intelligence.ArgRejection, null), lint_intelligence.checkExtraArgs(&.{
        "--verbose",   "--deny-warnings", "--no-color",  "--max-warnings=10", "--threads", "4",
        "--print-ast", "src/main.zig",    "src/lib.zig", "--ignore=vendor",   "-V",        "",
        "--explain",   "--json-lines",    "--trace",     "--extra",           "-V3",       "-Isrc",
        "-v",          "-q",
    }));

    // A rule list is rule names, never a flag or a path.
    for ([_][]const u8{ "--fix", "-x", "/etc/passwd", "../rules", "style;rm", "a b", "@rules", "style/extra" }) |value| {
        errdefer std.debug.print("rule list: {s}\n", .{value});
        const rejection = lint_intelligence.checkRuleList("rules", value) orelse return error.TestExpectedRejection;
        try std.testing.expectEqual(Reason.rule_list, rejection.reason);
        try std.testing.expectEqualStrings("rules", rejection.field);
    }
    for ([_][]const u8{ "", "style", "no-empty-catch,unused-decls", "ZW001,ZW002", "safety.null_deref", "suspicious:all", "_internal" }) |value| {
        errdefer std.debug.print("rule list: {s}\n", .{value});
        try std.testing.expectEqual(@as(?lint_intelligence.ArgRejection, null), lint_intelligence.checkRuleList("rules", value));
    }
}

test "lint backends refuse injected fix flags and outside paths before running anything" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var command_fake = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command_fake.deinit();
    var store_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer store_fake.deinit();
    var scanner_fake = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner_fake.deinit();
    const context: app_context.StaticAnalysisContext = .{
        .workspace = .{ .root = "/workspace" },
        .tool_paths = .{ .zlint = "zlint-bin", .zwanzig = "zwanzig-bin" },
        .command_runner = command_fake.port(),
        .workspace_store = store_fake.port(),
        .workspace_scanner = scanner_fake.port(),
    };

    // zig_zlint and zig_zwanzig have no apply gate, so a fix flag in args must
    // not reach the backend. No command and no resolve is expected below: the
    // fakes fail the test if the use case gets that far.
    try std.testing.expectError(error.InvalidRequest, lint_intelligence.runZlintDiagnostics(allocator, context, .{
        .tool_name = "zig_zlint",
        .path = "src",
        .extra = &.{"--fix"},
    }));
    try std.testing.expectError(error.InvalidRequest, lint_intelligence.runZlintDiagnostics(allocator, context, .{
        .tool_name = "zig_zlint",
        .path = "src",
        .rules = "--fix-dangerously",
    }));
    try std.testing.expectError(error.InvalidRequest, lint_intelligence.runZwanzigLint(allocator, context, .{
        .tool_name = "zig_zwanzig",
        .format = .json,
        .path = "src",
        .extra = &.{ "--trace", "--fix-dangerously" },
    }));
    try std.testing.expectError(error.InvalidRequest, lint_intelligence.runZwanzigLint(allocator, context, .{
        .tool_name = "zig_zwanzig",
        .format = .json,
        .path = "src",
        .rules_skip = "/etc/passwd",
    }));
    try std.testing.expectError(error.InvalidRequest, lint_intelligence.runZwanzigLint(allocator, context, .{
        .tool_name = "zig_zwanzig",
        .format = .json,
        .path = "src",
        .extra = &.{"@/tmp/zwanzig.args"},
    }));
    // The fix tool picks its own fix flag from `dangerous`; args cannot
    // upgrade a previewed --fix to --fix-dangerously.
    try std.testing.expectError(error.InvalidRequest, lint_intelligence.runZlintFix(allocator, context, .{
        .path = "src",
        .extra = &.{"--fix-dangerously"},
        .apply = false,
    }));
    try std.testing.expectError(error.InvalidRequest, lint_intelligence.runZlintFix(allocator, context, .{
        .path = "src",
        .extra = &.{"/etc/hosts"},
        .apply = true,
    }));
    // A second dump flag would write graphs to a directory `output` never vetted.
    try std.testing.expectError(error.InvalidRequest, lint_intelligence.runZwanzigGraph(allocator, context, .{
        .mode = .cfg,
        .path = "src/main.zig",
        .output = ".zigars-cache/graphs",
        .extra = &.{ "--dump-exploded-graph", "/tmp/out" },
    }));
    try std.testing.expectEqual(@as(usize, 0), command_fake.calls().len);
    try std.testing.expectEqual(@as(usize, 0), store_fake.resolveCalls().len);

    // An operand that looks workspace-relative but resolves outside (a symlink
    // inside the workspace) is caught by the workspace store, both for a bare
    // operand and for an inline flag value.
    try store_fake.expectResolveError(.{ .path = "vendor/link/secret.zig", .provenance = "static_analysis.lint_extra_arg" }, error.PathOutsideWorkspace);
    const bare = (try lint_intelligence.checkBackendArgs(allocator, context, &.{}, &.{ "--verbose", "vendor/link/secret.zig" })) orelse return error.TestExpectedRejection;
    try std.testing.expectEqual(lint_intelligence.ArgRejection.Reason.outside_path, bare.reason);
    try std.testing.expectEqualStrings("vendor/link/secret.zig", bare.arg);

    try store_fake.expectResolveError(.{ .path = "vendor/link", .provenance = "static_analysis.lint_extra_arg" }, error.PathOutsideWorkspace);
    const inline_value = (try lint_intelligence.checkBackendArgs(allocator, context, &.{}, &.{"--print-ast=vendor/link"})) orelse return error.TestExpectedRejection;
    try std.testing.expectEqual(lint_intelligence.ArgRejection.Reason.outside_path, inline_value.reason);
    try std.testing.expectEqualStrings("--print-ast=vendor/link", inline_value.arg);

    // Operands that resolve inside the workspace, and values that are not
    // paths at all (the store reports them missing), are forwarded.
    try store_fake.expectResolve(.{ .path = "src/extra.zig", .provenance = "static_analysis.lint_extra_arg" }, "/workspace/src/extra.zig");
    try store_fake.expectResolveError(.{ .path = "4", .provenance = "static_analysis.lint_extra_arg" }, error.FileNotFound);
    try std.testing.expectEqual(@as(?lint_intelligence.ArgRejection, null), try lint_intelligence.checkBackendArgs(
        allocator,
        context,
        &.{.{ .field = "rules", .value = "style" }},
        &.{ "src/extra.zig", "--threads", "4" },
    ));

    try store_fake.verify();
    try command_fake.verify();
}

test "zlint diagnostics returns findings when the backend exits non-zero because of them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var command_fake = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command_fake.deinit();
    var store_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer store_fake.deinit();
    var scanner_fake = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner_fake.deinit();
    const context: app_context.StaticAnalysisContext = .{
        .workspace = .{ .root = "/workspace" },
        .tool_paths = .{ .zlint = "zlint-bin" },
        .command_runner = command_fake.port(),
        .workspace_store = store_fake.port(),
        .workspace_scanner = scanner_fake.port(),
    };
    const findings_json =
        \\{"findings":[{"rule":"no-empty-catch","severity":"error","path":"src/main.zig","line":5,"column":9,"message":"empty catch"}]}
    ;

    // Exit 1 with findings on stdout is the linter saying "I found errors".
    try store_fake.expectResolve(.{ .path = "src", .provenance = "static_analysis.zlint_path" }, "/workspace/src");
    try command_fake.expectRun(.{
        .argv = &.{ "zlint-bin", "--format", "json", "/workspace/src" },
        .cwd = "/workspace",
        .timeout_ms = null,
        .provenance = "static_analysis.zlint",
    }, .{ .stdout = findings_json, .stderr = "1 error\n", .exit_code = 1, .term = .{ .exited = 1 } });
    const json = try lint_intelligence.runZlintDiagnostics(allocator, context, .{ .tool_name = "zig_zlint", .path = "src" });
    try std.testing.expect(json.object.get("ok").?.bool);
    try std.testing.expect(json.object.get("error_kind") == null);
    try std.testing.expectEqual(@as(usize, 1), json.object.get("findings").?.array.items.len);
    try std.testing.expectEqual(@as(i64, 1), json.object.get("summary").?.object.get("error_count").?.integer);
    try std.testing.expectEqual(@as(i64, 1), json.object.get("backend_exit_code").?.integer);

    try store_fake.expectResolve(.{ .path = "src", .provenance = "static_analysis.zlint_path" }, "/workspace/src");
    try command_fake.expectRun(.{
        .argv = &.{ "zlint-bin", "--format", "json", "/workspace/src" },
        .cwd = "/workspace",
        .timeout_ms = null,
        .provenance = "static_analysis.zlint",
    }, .{ .stdout = findings_json, .exit_code = 1, .term = .{ .exited = 1 } });
    const sarif = try lint_intelligence.runZlintDiagnostics(allocator, context, .{ .tool_name = "zig_zlint", .path = "src", .sarif = true });
    try std.testing.expect(sarif.object.get("sarif") != null);
    try std.testing.expectEqual(@as(i64, 1), sarif.object.get("backend_exit_code").?.integer);

    // A non-zero exit with nothing to report, with output that is not
    // findings, or by signal is still a backend failure.
    const failures = [_]struct { stdout: []const u8, term: ports.CommandTerm }{
        .{ .stdout = "{\"findings\":[]}", .term = .{ .exited = 2 } },
        .{ .stdout = "error: unknown rule", .term = .{ .exited = 2 } },
        .{ .stdout = findings_json, .term = .signal },
    };
    for (failures) |failure| {
        try store_fake.expectResolve(.{ .path = "src", .provenance = "static_analysis.zlint_path" }, "/workspace/src");
        try command_fake.expectRun(.{
            .argv = &.{ "zlint-bin", "--format", "json", "/workspace/src" },
            .cwd = "/workspace",
            .timeout_ms = null,
            .provenance = "static_analysis.zlint",
        }, .{ .stdout = failure.stdout, .term = failure.term });
        const failed = try lint_intelligence.runZlintDiagnostics(allocator, context, .{ .tool_name = "zig_zlint", .path = "src" });
        try std.testing.expect(!failed.object.get("ok").?.bool);
        try std.testing.expectEqualStrings("command_failed", failed.object.get("error_kind").?.string);
        try std.testing.expect(failed.object.get("findings") == null);
        try std.testing.expectEqualStrings(failure.term.name(), failed.object.get("term").?.object.get("kind").?.string);
    }

    try store_fake.verify();
    try command_fake.verify();
}

test "zlint diagnostics reports output past the capture limit with a bounded preview" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var command_fake = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command_fake.deinit();
    var store_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer store_fake.deinit();
    var scanner_fake = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner_fake.deinit();
    const context: app_context.StaticAnalysisContext = .{
        .workspace = .{ .root = "/workspace" },
        .tool_paths = .{ .zlint = "zlint-bin" },
        .command_runner = command_fake.port(),
        .workspace_store = store_fake.port(),
        .workspace_scanner = scanner_fake.port(),
    };

    // A capture that stopped at the limit: a megabyte of findings JSON with
    // no closing bracket, ending in the middle of a multi-byte character.
    const captured = try allocator.alloc(u8, lint_intelligence.command_output_limit);
    @memset(captured, 'x');
    @memcpy(captured[0..13], "{\"findings\":[");
    captured[lint_intelligence.failure_preview_bytes - 1] = 0xC3;

    try store_fake.expectResolve(.{ .path = "src", .provenance = "static_analysis.zlint_path" }, "/workspace/src");
    try command_fake.expectRun(.{
        .argv = &.{ "zlint-bin", "--format", "json", "/workspace/src" },
        .cwd = "/workspace",
        .timeout_ms = null,
        .provenance = "static_analysis.zlint",
    }, .{ .stdout = captured, .stderr = "warning: many findings\n", .stdout_truncated = true });
    const value = try lint_intelligence.runZlintDiagnostics(allocator, context, .{ .tool_name = "zig_zlint", .path = "src" });

    try std.testing.expect(!value.object.get("ok").?.bool);
    try std.testing.expectEqualStrings("output_limit", value.object.get("error_kind").?.string);
    try std.testing.expect(value.object.get("output_limit_exceeded").?.bool);
    try std.testing.expectEqual(@as(i64, @intCast(lint_intelligence.command_output_limit)), value.object.get("output_limit_bytes").?.integer);
    try std.testing.expect(value.object.get("stdout_truncated").?.bool);
    try std.testing.expect(value.object.get("stdout_preview_truncated").?.bool);
    try std.testing.expectEqual(@as(i64, @intCast(captured.len)), value.object.get("stdout_bytes").?.integer);
    const preview = value.object.get("stdout").?.string;
    // The preview is a small head of the capture and stays valid UTF-8 even
    // though the cut landed inside a character.
    try std.testing.expect(preview.len <= lint_intelligence.failure_preview_bytes + 4);
    try std.testing.expect(std.unicode.utf8ValidateSlice(preview));
    try std.testing.expect(std.mem.startsWith(u8, preview, "{\"findings\":["));
    try std.testing.expect(!value.object.get("stderr_truncated").?.bool);
    try std.testing.expect(!value.object.get("stderr_preview_truncated").?.bool);
    try std.testing.expectEqualStrings("warning: many findings\n", value.object.get("stderr").?.string);

    // An ordinary failure keeps its kind, and its streams are bounded too.
    const noisy = try allocator.alloc(u8, lint_intelligence.failure_preview_bytes * 3);
    @memset(noisy, 'e');
    try store_fake.expectResolve(.{ .path = "src", .provenance = "static_analysis.zlint_path" }, "/workspace/src");
    try command_fake.expectRun(.{
        .argv = &.{ "zlint-bin", "--format", "json", "/workspace/src" },
        .cwd = "/workspace",
        .timeout_ms = null,
        .provenance = "static_analysis.zlint",
    }, .{ .stderr = noisy, .exit_code = 3, .term = .{ .exited = 3 } });
    const failed = try lint_intelligence.runZlintDiagnostics(allocator, context, .{ .tool_name = "zig_zlint", .path = "src" });
    try std.testing.expectEqualStrings("command_failed", failed.object.get("error_kind").?.string);
    try std.testing.expect(!failed.object.get("output_limit_exceeded").?.bool);
    try std.testing.expectEqual(lint_intelligence.failure_preview_bytes, failed.object.get("stderr").?.string.len);
    try std.testing.expect(failed.object.get("stderr_preview_truncated").?.bool);
    try std.testing.expectEqual(@as(i64, @intCast(noisy.len)), failed.object.get("stderr_bytes").?.integer);

    try store_fake.verify();
    try command_fake.verify();
}

test "zlint fix does not report unreadable output as zero remaining findings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var command_fake = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command_fake.deinit();
    var store_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer store_fake.deinit();
    var scanner_fake = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner_fake.deinit();
    const context: app_context.StaticAnalysisContext = .{
        .workspace = .{ .root = "/workspace" },
        .tool_paths = .{ .zlint = "zlint-bin" },
        .command_runner = command_fake.port(),
        .workspace_store = store_fake.port(),
        .workspace_scanner = scanner_fake.port(),
    };
    const fix_request: ports.CommandRequest = .{
        .argv = &.{ "zlint-bin", "--format", "json", "--fix", "/workspace/src/main.zig" },
        .cwd = "/workspace",
        .timeout_ms = null,
        .provenance = "static_analysis.zlint_fix",
    };

    // The backend edited the file and printed prose instead of JSON.
    try store_fake.expectResolve(.{ .path = "src/main.zig", .provenance = "static_analysis.zlint_fix_path" }, "/workspace/src/main.zig");
    try command_fake.expectRun(fix_request, .{ .stdout = "Fixed 1 file.\n" });
    const prose = try lint_intelligence.runZlintFix(allocator, context, .{ .path = "src/main.zig", .apply = true });
    try std.testing.expect(prose.object.get("applied").?.bool);
    try std.testing.expect(prose.object.get("findings_parse_failed").?.bool);
    try std.testing.expect(prose.object.get("findings_after_fix").? == .null);
    try std.testing.expect(prose.object.get("summary") == null);
    try std.testing.expect(prose.object.get("source_may_be_modified").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, prose.object.get("resolution").?.string, "zig_zlint") != null);
    try std.testing.expectEqualStrings("Fixed 1 file.\n", prose.object.get("stdout_preview").?.string);

    // Findings JSON cut off at the capture limit is just as unreadable.
    try store_fake.expectResolve(.{ .path = "src/main.zig", .provenance = "static_analysis.zlint_fix_path" }, "/workspace/src/main.zig");
    try command_fake.expectRun(fix_request, .{ .stdout = "[]", .stdout_truncated = true });
    const cut = try lint_intelligence.runZlintFix(allocator, context, .{ .path = "src/main.zig", .apply = true });
    try std.testing.expect(cut.object.get("findings_parse_failed").?.bool);
    try std.testing.expect(cut.object.get("output_limit_exceeded").?.bool);
    try std.testing.expect(cut.object.get("summary") == null);

    // Readable output still gives the remaining findings and a summary.
    try store_fake.expectResolve(.{ .path = "src/main.zig", .provenance = "static_analysis.zlint_fix_path" }, "/workspace/src/main.zig");
    try command_fake.expectRun(fix_request, .{ .stdout = "{\"findings\":[]}" });
    const clean = try lint_intelligence.runZlintFix(allocator, context, .{ .path = "src/main.zig", .apply = true });
    try std.testing.expect(!clean.object.get("findings_parse_failed").?.bool);
    try std.testing.expectEqual(@as(usize, 0), clean.object.get("findings_after_fix").?.array.items.len);
    try std.testing.expectEqual(@as(i64, 0), clean.object.get("summary").?.object.get("finding_count").?.integer);
    try std.testing.expect(clean.object.get("source_may_be_modified") == null);

    try store_fake.verify();
    try command_fake.verify();
}

test "zlint fix that fails after launch says the source may have been modified" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var command_fake = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command_fake.deinit();
    var store_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer store_fake.deinit();
    var scanner_fake = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner_fake.deinit();
    const context: app_context.StaticAnalysisContext = .{
        .workspace = .{ .root = "/workspace" },
        .tool_paths = .{ .zlint = "zlint-bin" },
        .command_runner = command_fake.port(),
        .workspace_store = store_fake.port(),
        .workspace_scanner = scanner_fake.port(),
    };
    const fix_request: ports.CommandRequest = .{
        .argv = &.{ "zlint-bin", "--format", "json", "--fix-dangerously", "/workspace/src/main.zig" },
        .cwd = "/workspace",
        .timeout_ms = null,
        .provenance = "static_analysis.zlint_fix",
    };

    // Edited the file, then exited 2 without findings.
    try store_fake.expectResolve(.{ .path = "src/main.zig", .provenance = "static_analysis.zlint_fix_path" }, "/workspace/src/main.zig");
    try command_fake.expectRun(fix_request, .{ .stderr = "panic: after write\n", .exit_code = 2, .term = .{ .exited = 2 } });
    const failed = try lint_intelligence.runZlintFix(allocator, context, .{ .path = "src/main.zig", .apply = true, .dangerous = true });
    try std.testing.expect(!failed.object.get("ok").?.bool);
    try std.testing.expectEqualStrings("command_failed", failed.object.get("error_kind").?.string);
    try std.testing.expect(failed.object.get("apply").?.bool);
    try std.testing.expect(failed.object.get("source_may_be_modified").?.bool);
    try std.testing.expect(failed.object.get("dangerous").?.bool);
    try std.testing.expectEqualStrings("--fix-dangerously", failed.object.get("argv").?.array.items[3].string);
    try std.testing.expect(std.mem.indexOf(u8, failed.object.get("resolution").?.string, "git diff") != null);
    try std.testing.expectEqual(@as(i64, 2), failed.object.get("term").?.object.get("code").?.integer);

    // A timeout leaves the same doubt.
    try store_fake.expectResolve(.{ .path = "src/main.zig", .provenance = "static_analysis.zlint_fix_path" }, "/workspace/src/main.zig");
    try command_fake.expectRun(fix_request, .{ .stdout = "[]", .timed_out = true });
    const timed_out = try lint_intelligence.runZlintFix(allocator, context, .{ .path = "src/main.zig", .apply = true, .dangerous = true });
    try std.testing.expect(!timed_out.object.get("ok").?.bool);
    try std.testing.expect(timed_out.object.get("timed_out").?.bool);
    try std.testing.expect(timed_out.object.get("source_may_be_modified").?.bool);

    // Exit 1 with the findings that remain is an applied fix, not a failure.
    try store_fake.expectResolve(.{ .path = "src/main.zig", .provenance = "static_analysis.zlint_fix_path" }, "/workspace/src/main.zig");
    try command_fake.expectRun(fix_request, .{
        .stdout = "[{\"rule\":\"unused-decls\",\"severity\":\"error\",\"path\":\"src/main.zig\",\"line\":3,\"message\":\"unused\"}]",
        .exit_code = 1,
        .term = .{ .exited = 1 },
    });
    const remaining = try lint_intelligence.runZlintFix(allocator, context, .{ .path = "src/main.zig", .apply = true, .dangerous = true });
    try std.testing.expect(remaining.object.get("ok").?.bool);
    try std.testing.expect(remaining.object.get("applied").?.bool);
    try std.testing.expect(!remaining.object.get("findings_parse_failed").?.bool);
    try std.testing.expectEqual(@as(usize, 1), remaining.object.get("findings_after_fix").?.array.items.len);
    try std.testing.expectEqual(@as(i64, 1), remaining.object.get("backend_exit_code").?.integer);

    try store_fake.verify();
    try command_fake.verify();
}

test "zwanzig rules command returns compiler insight metadata on failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var command_fake = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer command_fake.deinit();
    var store_fake = fakes.FakeWorkspaceStore.init(std.testing.allocator);
    defer store_fake.deinit();
    var scanner_fake = fakes.FakeWorkspaceScanner.init(std.testing.allocator);
    defer scanner_fake.deinit();

    try command_fake.expectRun(.{
        .argv = &.{ "zwanzig-bin", "--help" },
        .cwd = "/workspace",
        .timeout_ms = 1,
        .provenance = "static_analysis.zwanzig",
    }, .{
        .exit_code = 2,
        .term = .{ .exited = 2 },
        .stderr = "src/main.zig:4:7: error: unable to load 'missing.zig'\nsrc/main.zig:4:7: note: imported here\n",
        .duration_ms = 3,
        .stderr_truncated = true,
    });

    const value = try lint_intelligence.runZwanzigRules(arena.allocator(), .{
        .workspace = .{ .root = "/workspace" },
        .tool_paths = .{ .zwanzig = "zwanzig-bin" },
        .timeouts = .{ .command_ms = 30_000 },
        .command_runner = command_fake.port(),
        .workspace_store = store_fake.port(),
        .workspace_scanner = scanner_fake.port(),
    }, 1);

    try std.testing.expect(!value.object.get("ok").?.bool);
    try std.testing.expect(value.object.get("output_limit_exceeded").?.bool);
    const diagnostics = value.object.get("diagnostics").?.object;
    try std.testing.expectEqual(@as(i64, 1), diagnostics.get("error_count").?.integer);
    try std.testing.expectEqualStrings("missing_file_or_import", diagnostics.get("category").?.string);
    try std.testing.expectEqualStrings("zwanzig", value.object.get("backend").?.string);
    try command_fake.verify();
    try store_fake.verify();
}

test "lint value helpers partition findings through typed comparison keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const zlint = try lint_intelligence.normalizeFindingsText(allocator,
        \\{"findings":[
        \\{"rule":"format-rule","severity":"warning","path":"src/a.zig","line":1,"column":1,"message":"format this"},
        \\{"rule":"panic-rule","severity":"error","path":"src/b.zig","line":2,"column":3,"message":"panic"},
        \\{"rule":"manual-rule","severity":"info","path":"src/c.zig","line":3,"column":5,"message":"review manually"}
        \\]}
    , .zlint);
    const zwanzig = try lint_intelligence.normalizeFindingsText(allocator,
        \\{"results":[
        \\{"rule":"format-rule","severity":"error","path":"src/a.zig","line":1,"column":1,"message":"format mismatch"},
        \\{"rule":"extra-rule","severity":"warning","path":"src/d.zig","line":4,"column":1,"message":"new warning"}
        \\]}
    , .zwanzig);

    const compared = try lint_intelligence.lintCompareValue(allocator, zlint.array, zwanzig.array);
    try std.testing.expectEqual(@as(i64, 1), compared.object.get("summary").?.object.get("disagreement_count").?.integer);
    try std.testing.expectEqual(@as(usize, 2), compared.object.get("zlint_only").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), compared.object.get("zwanzig_only").?.array.items.len);

    const profile = try lint_intelligence.lintProfileValue(allocator, "standard");
    try std.testing.expectEqualStrings("standard", profile.object.get("selected").?.string);
    try std.testing.expectEqual(@as(usize, 3), profile.object.get("profiles").?.array.items.len);

    const gate = try lint_intelligence.lintGateValue(allocator, zlint.array, "standard", false, 0);
    try std.testing.expect(!gate.object.get("passed").?.bool);
    try std.testing.expectEqual(@as(usize, 2), gate.object.get("blocking_findings").?.array.items.len);

    const plan = try lint_intelligence.fixPlanValue(allocator, zlint.array);
    try std.testing.expectEqual(@as(usize, 1), plan.object.get("safe").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), plan.object.get("risky").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), plan.object.get("manual").?.array.items.len);

    const baseline = try lint_intelligence.baselineValue(allocator, zlint.array, zwanzig.array);
    try std.testing.expectEqual(@as(usize, 2), baseline.object.get("new_findings").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), baseline.object.get("accepted_findings").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), baseline.object.get("resolved_findings").?.array.items.len);

    const suppressions = try lint_intelligence.suppressionsValue(allocator, zlint.array,
        \\{"findings":[{"rule":"format-rule","severity":"warning","path":"src/a.zig","line":1,"message":"known"},{"rule":"old-rule","severity":"warning","path":"src/old.zig","line":9,"message":"gone"}]}
    );
    try std.testing.expectEqual(@as(usize, 1), suppressions.object.get("suppressed").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 2), suppressions.object.get("active").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), suppressions.object.get("stale_suppressions").?.array.items.len);

    const trend = try lint_intelligence.trendValue(allocator, zwanzig.array, zlint.array);
    try std.testing.expectEqual(@as(usize, 2), trend.object.get("new_findings").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), trend.object.get("persistent_findings").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), trend.object.get("resolved_findings").?.array.items.len);
}
