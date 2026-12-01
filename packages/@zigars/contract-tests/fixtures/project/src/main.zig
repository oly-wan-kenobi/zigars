//! Executable entry point of the contract-test fixture project.
const std = @import("std");
const fixture = @import("contract_fixture");

pub fn main() void {
    std.debug.print("2 + 3 = {d}\n", .{fixture.add(2, 3)});
}
