//! Upper bounds for caller-chosen result sizes. The manifest advertises them
//! as JSON Schema `maximum` values (argument validation rejects larger
//! values), and handlers clamp to the same bounds so a direct call cannot
//! request unbounded work either.
const std = @import("std");

/// Largest `limit` (records returned or scanned) any tool accepts.
pub const max_result_limit: i64 = 5000;
/// Largest `max_bytes` an artifact or document read accepts (4 MiB).
pub const max_read_bytes: i64 = 4 * 1024 * 1024;

/// Clamps a requested `limit` into 1..`max_result_limit`.
pub fn clampLimit(requested: i64) usize {
    return @intCast(std.math.clamp(requested, 1, max_result_limit));
}

test "clampLimit keeps limits inside 1..max_result_limit" {
    try std.testing.expectEqual(@as(usize, 1), clampLimit(-3));
    try std.testing.expectEqual(@as(usize, 1), clampLimit(0));
    try std.testing.expectEqual(@as(usize, 40), clampLimit(40));
    try std.testing.expectEqual(@as(usize, max_result_limit), clampLimit(max_result_limit + 1));
}
