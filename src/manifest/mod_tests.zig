//! Pins the public contract of mod.zig: entry counts, name uniqueness,
//! schema field types, planning policy invariants, and risk-hint policy.
const std = @import("std");
const subject = @import("mod.zig");
const types = @import("types.zig");
const derivations = @import("derivations.zig");
const tooling = subject.tooling;
const tool_catalog_render = subject.tool_catalog_render;
const version = subject.version;
const ToolGroup = subject.ToolGroup;
const ToolRisk = subject.ToolRisk;
const StaticAnalysisTier = subject.StaticAnalysisTier;
const FileCommandPlan = subject.FileCommandPlan;
const CommandPlan = subject.CommandPlan;
const ZlsPlan = subject.ZlsPlan;
const PlanPolicy = subject.PlanPolicy;
const ToolDefinition = subject.ToolDefinition;
const GroupSpec = subject.GroupSpec;
const ToolId = subject.ToolId;
const ToolMeta = subject.ToolMeta;
const ToolEntry = subject.ToolEntry;
const definitions = subject.definitions;
const group_specs = subject.group_specs;
const entries = subject.entries;
const specs = subject.specs;
const entryFor = subject.entryFor;
const find = subject.find;
const findEntry = subject.findEntry;
const groupFor = subject.groupFor;
const groupName = subject.groupName;
const groupKeywords = subject.groupKeywords;
const riskFor = subject.riskFor;
const planFor = subject.planFor;
const staticAnalysisTierFor = subject.staticAnalysisTierFor;
const commandPlanFor = subject.commandPlanFor;
const planKind = subject.planKind;
const riskLevel = subject.riskLevel;
const riskValue = subject.riskValue;
const readOnlyHintFor = subject.readOnlyHintFor;
const idempotentHintFor = subject.idempotentHintFor;
const destructiveHintFor = subject.destructiveHintFor;

test "manifest declares one entry for each tool id" {
    try std.testing.expectEqual(@typeInfo(ToolId).@"enum".field_names.len, entries.len);
    try std.testing.expectEqual(entries.len, specs.len);
}
test "tool names are unique" {
    for (specs, 0..) |left, left_index| {
        for (specs[left_index + 1 ..]) |right| {
            try std.testing.expect(!std.mem.eql(u8, left.name, right.name));
        }
    }
}
test "tool schemas use validator-supported JSON field types" {
    for (specs) |spec| {
        for (spec.input_schema.fields) |field| {
            try std.testing.expect(tooling.isFieldJsonType(field[1]));
            // Every array declares its element schema (enforced at comptime too).
            const hint = tooling.hintFor(spec.input_schema, field);
            try std.testing.expectEqual(std.mem.eql(u8, field[1], "array"), hint.items != null);
        }
    }
}
test "only zigars_tool_call declares an object-typed argument" {
    for (specs) |spec| {
        for (spec.input_schema.fields) |field| {
            if (!std.mem.eql(u8, field[1], "object")) continue;
            try std.testing.expectEqualStrings("zigars_tool_call", spec.name);
            try std.testing.expectEqualStrings("arguments", field[0]);
        }
    }
}
test "tool call dispatches exactly the read-only-hint tools except itself" {
    var callable: usize = 0;
    for (entries) |entry| {
        // ZLS read requests keep readOnlyHint despite talking to the ZLS
        // backend; the meta-call still refuses every backend-running tool.
        const expected = readOnlyHintFor(entry.meta) and !entry.risk.executes_backend and entry.id != .zigars_tool_call;
        try std.testing.expectEqual(expected, subject.callableViaToolCall(entry.id));
        if (!subject.callableViaToolCall(entry.id)) continue;
        callable += 1;
        // A dispatchable tool never spawns a process or changes state.
        const risk = entry.risk;
        try std.testing.expect(!risk.executes_project_code and !risk.executes_user_command and !risk.executes_backend);
        try std.testing.expect(!risk.writes_source and !risk.writes_artifacts and !risk.mutates_lsp_state);
        try std.testing.expect(idempotentHintFor(entry.meta) and !destructiveHintFor(entry.meta));
    }
    try std.testing.expect(callable > 0);
    try std.testing.expect(subject.callableViaToolCall(.zigars_tool_search));
    try std.testing.expect(subject.callableViaToolCall(.zig_builtin_list));
    try std.testing.expect(!subject.callableViaToolCall(.zigars_tool_call));
    try std.testing.expect(!subject.callableViaToolCall(.zig_build));
    try std.testing.expect(!subject.callableViaToolCall(.zig_format));
    try std.testing.expect(!subject.callableViaToolCall(.zig_profile_run));
    try std.testing.expect(!subject.callableViaToolCall(.zigars_doctor));
}
test "meta-tools are registered in every profile and advertised as read-only" {
    inline for (.{ ToolId.zigars_tool_search, ToolId.zigars_tool_call }) |id| {
        try std.testing.expectEqual(subject.ToolProfile.core, subject.minimalProfileFor(id));
        for (std.enums.values(subject.ToolProfile)) |profile| try std.testing.expect(subject.idInProfile(id, profile));
        const meta = entryFor(id).meta;
        try std.testing.expect(readOnlyHintFor(meta));
        try std.testing.expect(idempotentHintFor(meta));
        try std.testing.expect(!destructiveHintFor(meta));
    }
    try std.testing.expectEqual(subject.ToolProfile.standard, subject.minimalProfileFor(.zig_imports));
    try std.testing.expectEqual(subject.ToolProfile.full, subject.minimalProfileFor(.zig_flamegraph));
}
test "tool planning policies expose exact command plans only for exact commands" {
    for (entries) |entry| {
        try std.testing.expect(planKind(entry.plan).len > 0);
        switch (entry.plan) {
            .exact_command => try std.testing.expect(commandPlanFor(entry.id) != null),
            else => try std.testing.expect(commandPlanFor(entry.id) == null),
        }
    }
}
test "static analysis product tools expose capability tiers" {
    for (entries) |entry| {
        if (entry.group == .static_analysis or entry.group == .zwanzig) {
            try std.testing.expect(entry.static_analysis_tier != null);
        } else {
            try std.testing.expect(entry.static_analysis_tier == null);
        }
    }
    try std.testing.expectEqual(StaticAnalysisTier.parser_backed, staticAnalysisTierFor(.zig_decl_summary).?);
    try std.testing.expectEqual(StaticAnalysisTier.zlint_backed, staticAnalysisTierFor(.zig_zlint).?);
    try std.testing.expectEqual(StaticAnalysisTier.zwanzig_backed, staticAnalysisTierFor(.zig_zwanzig).?);
}
test "risk metadata distinguishes read-only annotations from code execution" {
    // Spot-checks representative tools from each risk level so that mis-classified
    // tools fail loudly rather than silently producing wrong MCP hints.
    //
    // A user-command executor cannot be raw read-only: validateDefinition rejects
    // that combination and the declaration was flipped to read_only=false.
    try std.testing.expect(!find("zig_profile_run").?.read_only);
    const profile_risk = riskFor(.zig_profile_run);
    try std.testing.expect(profile_risk.executes_user_command);
    try std.testing.expectEqualStrings("high", riskLevel(profile_risk));
    try std.testing.expect(!readOnlyHintFor(find("zig_profile_run").?));
    try std.testing.expect(!idempotentHintFor(find("zig_profile_run").?));
    try std.testing.expect(destructiveHintFor(find("zig_profile_run").?));

    const build_risk = riskFor(.zig_build);
    try std.testing.expect(build_risk.executes_project_code);
    try std.testing.expectEqualStrings("medium", riskLevel(build_risk));
    try std.testing.expect(!readOnlyHintFor(find("zig_build").?));
    try std.testing.expect(!idempotentHintFor(find("zig_build").?));
    try std.testing.expect(destructiveHintFor(find("zig_build").?));

    const validation_risk = riskFor(.zigars_validate_patch);
    try std.testing.expect(validation_risk.executes_project_code);
    try std.testing.expect(validation_risk.writes_artifacts);

    const triage_risk = riskFor(.zig_test_failure_triage);
    try std.testing.expect(triage_risk.executes_project_code);

    const fmt = find("zig_format").?;
    try std.testing.expect(riskFor(.zig_format).writes_require_apply);
    try std.testing.expect(riskFor(.zig_format).writes_artifacts);
    // zig_format runs `zig fmt` via CoreCommandContext and never touches ZLS, so
    // it must not advertise LSP-state mutation in its raw risk flags.
    try std.testing.expect(!riskFor(.zig_format).mutates_lsp_state);
    // zig_format writes source, so capability dominates the apply-gate preview:
    // destructiveHint must be true even though the tool previews by default.
    try std.testing.expect(destructiveHintFor(fmt));
    try std.testing.expect(!readOnlyHintFor(fmt));

    // A ZLS read request syncs the document into zigars' in-memory ZLS
    // session (mutates_lsp_state), but that changes nothing in the user's
    // environment: it is read-only, non-destructive, and idempotent.
    const hover = find("zig_hover").?;
    try std.testing.expect(hover.read_only);
    try std.testing.expect(riskFor(.zig_hover).mutates_lsp_state);
    try std.testing.expect(readOnlyHintFor(hover));
    try std.testing.expect(idempotentHintFor(hover));
    try std.testing.expect(!destructiveHintFor(hover));

    const code_actions = find("zig_code_actions").?;
    try std.testing.expect(code_actions.read_only);
    try std.testing.expect(riskFor(.zig_code_actions).mutates_lsp_state);
    try std.testing.expect(readOnlyHintFor(code_actions));
    try std.testing.expect(!destructiveHintFor(code_actions));

    // Explicit document-state tools stay non-read-only.
    try std.testing.expect(!readOnlyHintFor(find("zig_document_change").?));
    try std.testing.expect(destructiveHintFor(find("zig_document_change").?));

    const matrix_risk = riskFor(.zig_matrix_check);
    try std.testing.expect(matrix_risk.executes_user_command);
    try std.testing.expectEqualStrings("high", riskLevel(matrix_risk));
    try std.testing.expect(!readOnlyHintFor(find("zig_matrix_check").?));
    try std.testing.expect(destructiveHintFor(find("zig_matrix_check").?));

    // zig_version spawns the configured Zig and ZLS, so it is not advertised as
    // read-only (clients may auto-approve read-only tools), but repeating it has
    // no further effect and it changes nothing.
    try std.testing.expect(riskFor(.zig_version).executes_backend);
    try std.testing.expect(!readOnlyHintFor(find("zig_version").?));
    try std.testing.expect(idempotentHintFor(find("zig_version").?));
    try std.testing.expect(!destructiveHintFor(find("zig_version").?));

    // Pure analysis stays read-only.
    try std.testing.expect(readOnlyHintFor(find("zig_allocations").?));
    try std.testing.expect(idempotentHintFor(find("zig_allocations").?));

    // Parser-backed tools run the configured `zig version` (cached) and, on a
    // parser/toolchain release mismatch, `zig ast-check`: they spawn a backend,
    // so they are not advertised as read-only, but they stay idempotent and
    // non-destructive.
    try std.testing.expect(riskFor(.zig_decl_summary).executes_backend);
    try std.testing.expect(!readOnlyHintFor(find("zig_decl_summary").?));
    try std.testing.expect(idempotentHintFor(find("zig_decl_summary").?));
    try std.testing.expect(!destructiveHintFor(find("zig_decl_summary").?));
}
test "parser-backed tools declare the toolchain cross-check backend" {
    for (entries) |entry| {
        const tier = entry.static_analysis_tier orelse continue;
        if (tier != .parser_backed) continue;
        try std.testing.expect(entry.risk.executes_backend);
        try std.testing.expect(!entry.risk.executes_project_code);
        try std.testing.expect(!entry.risk.executes_user_command);
        const reason = switch (entry.plan) {
            .dynamic_command, .workspace_artifact => |text| text,
            else => return error.ParserToolPlanMustNameTheCrossCheck,
        };
        try std.testing.expect(std.mem.indexOf(u8, reason, "zig ast-check") != null);
    }
}
test "tools that spawn a backend never advertise readOnlyHint" {
    for (entries) |entry| {
        const risk = entry.risk;
        // ZLS read requests query the long-lived ZLS session instead of
        // spawning a process per call (see annotations.readOnlyHintFor).
        if (derivations.isZlsReadRequest(entry.plan)) continue;
        if (risk.executes_backend or risk.executes_user_command) {
            try std.testing.expect(!readOnlyHintFor(entry.meta));
        }
    }
    // The ZVM probe runs the configured ZVM four times: honest metadata says it
    // executes a backend, is not read-only to clients, and is idempotent.
    const zvm = find("zigars_zvm_probe").?;
    try std.testing.expect(riskFor(.zigars_zvm_probe).executes_backend);
    try std.testing.expect(!readOnlyHintFor(zvm));
    try std.testing.expect(idempotentHintFor(zvm));
    try std.testing.expect(!destructiveHintFor(zvm));
}
test "manifest lookup returns null for unknown tools" {
    try std.testing.expect(find("missing_tool") == null);
    try std.testing.expect(findEntry("missing_tool") == null);
}

test "registered tool counts follow the nested profiles" {
    const registeredToolCount = subject.registeredToolCount;
    const core = registeredToolCount(.core);
    const standard = registeredToolCount(.standard);
    // `full` registers every entry; each smaller profile registers a subset
    // that still includes both meta-tools.
    try std.testing.expectEqual(entries.len, registeredToolCount(.full));
    try std.testing.expect(core < standard and standard < entries.len);
    try std.testing.expect(subject.idInProfile(.zigars_tool_search, .core) and subject.idInProfile(.zigars_tool_call, .core));
}
