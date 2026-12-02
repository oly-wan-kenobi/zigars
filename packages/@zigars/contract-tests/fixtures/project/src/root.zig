//! Library module of the contract-test fixture project.
const std = @import("std");

/// Adds two integers; the contract tests use `add` as a known symbol.
pub fn add(a: i32, b: i32) i32 {
    return a + b;
}

test "add sums its operands" {
    try std.testing.expectEqual(@as(i32, 5), add(2, 3));
}
