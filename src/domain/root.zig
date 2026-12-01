//! Domain-level facades and shared value helpers used by higher layers.
//! Import this module to reach all sub-domain roots without knowing internal paths.
pub const profiling = @import("profiling/root.zig");
pub const editing = @import("editing/root.zig");
pub const zig = @import("zig/root.zig");
pub const diagnostics = @import("diagnostics/root.zig");
pub const performance = @import("performance/root.zig");
pub const release = @import("release/root.zig");
pub const trust = @import("trust.zig");
pub const resource_uri = @import("resource_uri.zig");
pub const cancellation = @import("cancellation");

test {
    _ = profiling;
    _ = editing;
    _ = zig;
    _ = diagnostics;
    _ = performance;
    _ = release;
    _ = trust;
    _ = resource_uri;
    _ = cancellation;
    _ = @import("evidence_tests.zig");
    _ = @import("trust_tests.zig");
    _ = @import("resource_uri_tests.zig");
}
