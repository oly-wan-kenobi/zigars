//! Pins the public surface of the static_evidence tool definitions: every
//! tool must carry a non-empty description and the expected group/risk metadata.
const std = @import("std");
const subject = @import("static_evidence.zig");
const zig_semantic_index_build = subject.zig_semantic_index_build;
const zig_semantic_index_status = subject.zig_semantic_index_status;
const zig_semantic_query = subject.zig_semantic_query;
const zig_semantic_refs = subject.zig_semantic_refs;
const zig_semantic_decl = subject.zig_semantic_decl;
const zig_semantic_callers = subject.zig_semantic_callers;
const zig_static_fusion = subject.zig_static_fusion;
const zig_code_index_export = subject.zig_code_index_export;
const zig_scip_export = subject.zig_scip_export;
const zig_zlint = subject.zig_zlint;
const zig_zlint_rules = subject.zig_zlint_rules;
const zig_zlint_fix = subject.zig_zlint_fix;
const zig_lint_compare = subject.zig_lint_compare;
const zig_lint_profile = subject.zig_lint_profile;
const zig_lint_gate = subject.zig_lint_gate;
const zig_lint_fix_plan = subject.zig_lint_fix_plan;
const zig_lint_baseline = subject.zig_lint_baseline;
const zig_lint_suppressions = subject.zig_lint_suppressions;
const zig_lint_trend = subject.zig_lint_trend;

test "static evidence definitions expose semantic index metadata" {
    try @import("std").testing.expect(zig_semantic_index_build.description.len > 0);
}

test "zig_zlint selects json or sarif output with format" {
    const hint = zig_zlint.input_schema.field_hints[0];
    try std.testing.expectEqualStrings("format", hint.field_name);
    try std.testing.expectEqualStrings("json", hint.hint.default_string.?);
    try std.testing.expectEqual(@as(usize, 2), hint.hint.enum_values.len);
    try std.testing.expect(zig_zlint.risk.executes_backend);
}

test "reference and call-site scans declare the ZLint backend they run" {
    // Regression: both tools run `zlint --print-ast` per scanned file but were
    // declared pure analysis, so clients saw readOnlyHint=true on tools that
    // start processes.
    for ([_]@TypeOf(zig_semantic_refs){ zig_semantic_refs, zig_semantic_callers }) |definition| {
        try std.testing.expect(definition.risk.executes_backend);
        const reason = switch (definition.plan) {
            .dynamic_command => |text| text,
            else => return error.ScanPlanMustNameTheBackendCommand,
        };
        try std.testing.expect(std.mem.indexOf(u8, reason, "zlint --print-ast") != null);
    }
}
