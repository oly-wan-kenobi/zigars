//! Pins the tool-surface profile predicate: profiles nest (core inside
//! standard inside full), full admits every group, the default is core, the
//! named-profile parser round-trips, and each profile yields a non-empty
//! proper subset of the next larger one.
const std = @import("std");
const manifest = @import("mod.zig");
const profiles = @import("profiles.zig");

const ToolGroup = manifest.ToolGroup;
const ToolProfile = profiles.ToolProfile;

test "full profile admits every tool group" {
    inline for (comptime std.meta.fieldNames(ToolGroup)) |field_name| {
        const group = @field(ToolGroup, field_name);
        try std.testing.expect(profiles.groupInProfile(group, .full));
    }
}

test "core is the default profile" {
    try std.testing.expectEqual(ToolProfile.core, profiles.default_profile);
}

test "core profile admits the curated groups and excludes the rest" {
    // Representative members of the core set stay in; heavy non-core surfaces drop.
    try std.testing.expect(profiles.groupInProfile(.discovery, .core));
    try std.testing.expect(profiles.groupInProfile(.core_zig, .core));
    try std.testing.expect(profiles.groupInProfile(.zls, .core));
    try std.testing.expect(profiles.groupInProfile(.docs, .core));
    try std.testing.expect(profiles.groupInProfile(.formatting_and_edits, .core));
    try std.testing.expect(profiles.groupInProfile(.agent_workflows, .core));

    try std.testing.expect(!profiles.groupInProfile(.static_analysis, .core));
    try std.testing.expect(!profiles.groupInProfile(.profiling, .core));
    try std.testing.expect(!profiles.groupInProfile(.dependency_security, .core));
    try std.testing.expect(!profiles.groupInProfile(.observability, .core));
}

test "standard profile adds source analysis and review groups only" {
    for ([_]ToolGroup{ .static_analysis, .zwanzig, .api_lifecycle, .ci_artifacts, .trust_safety }) |group| {
        try std.testing.expect(!profiles.groupInProfile(group, .core));
        try std.testing.expect(profiles.groupInProfile(group, .standard));
        try std.testing.expectEqual(ToolProfile.standard, profiles.minimalProfileFor(group));
    }
    for ([_]ToolGroup{ .profiling, .dependency_security, .environment_profiles, .release_intelligence, .runtime_diagnostics, .performance_workflows, .observability, .public_rollout }) |group| {
        try std.testing.expect(!profiles.groupInProfile(group, .standard));
        try std.testing.expectEqual(ToolProfile.full, profiles.minimalProfileFor(group));
    }
}

test "profiles nest from core to full" {
    inline for (comptime std.meta.fieldNames(ToolGroup)) |field_name| {
        const group = @field(ToolGroup, field_name);
        if (profiles.groupInProfile(group, .core)) try std.testing.expect(profiles.groupInProfile(group, .standard));
        if (profiles.groupInProfile(group, .standard)) try std.testing.expect(profiles.groupInProfile(group, .full));
        // The minimal profile registers the group and no smaller profile does.
        const minimal = profiles.minimalProfileFor(group);
        try std.testing.expect(profiles.groupInProfile(group, minimal));
        for (std.enums.values(ToolProfile)) |profile| {
            if (@backingInt(profile) < @backingInt(minimal)) try std.testing.expect(!profiles.groupInProfile(group, profile));
        }
    }
    try std.testing.expectEqual(ToolProfile.core, profiles.minimalProfileFor(.discovery));
}

test "parseProfile round-trips known names and rejects unknown ones" {
    for (std.enums.values(ToolProfile)) |profile| {
        try std.testing.expectEqual(profile, profiles.parseProfile(profiles.profileName(profile)).?);
    }
    try std.testing.expectEqual(ToolProfile.full, profiles.parseProfile("full").?);
    try std.testing.expectEqual(ToolProfile.standard, profiles.parseProfile("standard").?);
    try std.testing.expectEqual(ToolProfile.core, profiles.parseProfile("core").?);
    try std.testing.expect(profiles.parseProfile("bogus") == null);
    try std.testing.expect(profiles.parseProfile("") == null);
    try std.testing.expect(profiles.parseProfile("Core") == null);
}

test "each profile is a non-empty proper subset of the next larger one" {
    var counts: [std.enums.values(ToolProfile).len]usize = @splat(0);
    for (manifest.entries) |entry| {
        for (std.enums.values(ToolProfile), 0..) |profile, index| {
            if (profiles.groupInProfile(entry.group, profile)) counts[index] += 1;
        }
    }
    try std.testing.expect(counts[0] > 0);
    try std.testing.expect(counts[0] < counts[1]);
    try std.testing.expect(counts[1] < counts[2]);
    try std.testing.expectEqual(manifest.specs.len, counts[2]);
}
