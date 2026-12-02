//! Manifest test harness: imports every manifest sub-test file so they run
//! under a single `zig build test` invocation from the manifest root.

test {
    _ = @import("aggregate_tests.zig");
    _ = @import("annotations_tests.zig");
    _ = @import("all_definitions_tests.zig");
    _ = @import("definitions/adoption_tests.zig");
    _ = @import("definitions/agent_tests.zig");
    _ = @import("definitions/ci_tests.zig");
    _ = @import("definitions/core_tests.zig");
    _ = @import("definitions/diagnostics_tests.zig");
    _ = @import("definitions/discovery_tests.zig");
    _ = @import("definitions/docs_tests.zig");
    _ = @import("definitions/environment_profiles_tests.zig");
    _ = @import("definitions/formatting_tests.zig");
    _ = @import("definitions/meta_tests.zig");
    _ = @import("definitions/foundation_tests.zig");
    _ = @import("definitions/performance_tests.zig");
    _ = @import("definitions/phase6_tests.zig");
    _ = @import("definitions/profiling_tests.zig");
    _ = @import("definitions/runtime_ux_tests.zig");
    _ = @import("definitions/static_analysis_tests.zig");
    _ = @import("definitions/static_evidence_tests.zig");
    _ = @import("definitions/transactional_editing_tests.zig");
    _ = @import("definitions/validation_workflows_tests.zig");
    _ = @import("definitions/zls_tests.zig");
    _ = @import("definitions/zwanzig_tests.zig");
    _ = @import("definitions_tests.zig");
    _ = @import("groups_tests.zig");
    _ = @import("invariants_tests.zig");
    _ = @import("mod_tests.zig");
    _ = @import("profiles_tests.zig");
    _ = @import("tool_catalog_render_tests.zig");
    _ = @import("tooling_tests.zig");
    _ = @import("types_tests.zig");
    _ = @import("version_tests.zig");
}
