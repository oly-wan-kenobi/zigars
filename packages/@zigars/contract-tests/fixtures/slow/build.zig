//! Slow fixture build script. Its install step waits on `sleep`, so a
//! `zig build` tool call stays running long enough for the contract tests to
//! ping, list tools, watch progress, and cancel it mid-call. The runner copies
//! the fixture project, replaces its build.zig with this file, and substitutes
//! the sleep duration for the placeholder below.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const slow = b.addSystemCommand(&.{ "sleep", "SLEEP_SECONDS" });
    slow.has_side_effects = true;
    b.getInstallStep().dependOn(&slow.step);
}
