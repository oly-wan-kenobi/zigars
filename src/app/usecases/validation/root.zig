//! Aggregates the validation use cases (validation workflows, project
//! intelligence, and build-protocol events) and wires their tests into one barrel.
pub const workflows = @import("workflows.zig");
pub const project_intelligence = @import("project_intelligence.zig");
pub const build_protocol_events = @import("build_protocol_events.zig");

test {
    _ = workflows;
    _ = project_intelligence;
    _ = build_protocol_events;
    _ = @import("jsonl_log_tests.zig");
    _ = @import("workflows_tests.zig");
    _ = @import("project_intelligence_tests.zig");
    _ = @import("build_protocol_events_tests.zig");
}
