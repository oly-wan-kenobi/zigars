//! Command timeout policy shared by the manifest (schema hints), bootstrap
//! (per-tool defaults), and app use cases (per-call clamping).
//!
//! Quick probes use the server default (`--timeout-ms`, 30 s unless
//! configured). Long-running tools that compile or run project code default to
//! `long_running_timeout_ms` (5 min), or to the server default when that is
//! larger: a cold `zig translate-c`, `zig build`, or `zig test` on Zig 0.16/0.17
//! routinely takes longer than 30 s. A per-call `timeout_ms` overrides either
//! default and is limited to `max_timeout_ms` (1 h).
const std = @import("std");

/// Largest accepted per-call `timeout_ms`, in milliseconds (1 hour).
pub const max_timeout_ms: i64 = 60 * 60 * 1000;
/// Server-wide default command timeout when `--timeout-ms` is not given.
pub const default_timeout_ms: i64 = 30_000;
/// Default for long-running tools (build, test, translate-c, validation runs,
/// dependency fetches, and tools that run project code).
pub const long_running_timeout_ms: i64 = 300_000;

/// Timeout class of a tool.
pub const Class = enum {
    /// Uses the server default (`--timeout-ms`).
    standard,
    /// Uses `long_running_timeout_ms`, or the server default when larger.
    long_running,
};

/// Default command timeout for one tool call: the server default, raised to
/// the tool's own default when the tool declares a larger one.
pub fn toolDefault(server_default_ms: i64, tool_default_ms: ?i64) i64 {
    const tool_ms = tool_default_ms orelse return server_default_ms;
    return @max(server_default_ms, tool_ms);
}

/// Clamps a requested per-call timeout into `1..max_timeout_ms`.
pub fn clampPerCall(requested_ms: i64) i64 {
    return @max(1, @min(requested_ms, max_timeout_ms));
}

test "tool defaults raise but never lower the server default" {
    try std.testing.expectEqual(default_timeout_ms, toolDefault(default_timeout_ms, null));
    try std.testing.expectEqual(long_running_timeout_ms, toolDefault(default_timeout_ms, long_running_timeout_ms));
    // An operator who configured a larger server default keeps it for long tools.
    try std.testing.expectEqual(@as(i64, 600_000), toolDefault(600_000, long_running_timeout_ms));
    // A small server default still lets long-running tools use their own default.
    try std.testing.expectEqual(long_running_timeout_ms, toolDefault(5_000, long_running_timeout_ms));
}

test "per-call timeouts are clamped to one hour" {
    try std.testing.expectEqual(@as(i64, 1), clampPerCall(0));
    try std.testing.expectEqual(@as(i64, 1), clampPerCall(-5));
    try std.testing.expectEqual(@as(i64, 1234), clampPerCall(1234));
    try std.testing.expectEqual(max_timeout_ms, clampPerCall(max_timeout_ms));
    try std.testing.expectEqual(max_timeout_ms, clampPerCall(max_timeout_ms + 1));
    try std.testing.expectEqual(max_timeout_ms, clampPerCall(std.math.maxInt(i64)));
}
