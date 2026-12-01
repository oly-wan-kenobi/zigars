//! Named tool-surface profiles: nested subsets of `ToolGroup` selectable at
//! process startup (via `--profile`) to size the registered tool catalog.
//! `core` (the default) registers the everyday Zig development loop,
//! `standard` adds the source-analysis and review surfaces, and `full`
//! registers every group. Each profile contains the previous one, so the
//! smallest profile that registers a group is well defined.
//!
//! The registered list is fixed for the life of the process: MCP 2026-07-28
//! requires tools/list not to vary per connection or as a side effect of
//! other requests, so there is no runtime group enabling. Tools outside the
//! active profile stay reachable through `zigars_tool_search` (every manifest
//! tool) and `zigars_tool_call` (read-only ones only).
const std = @import("std");
const types = @import("types.zig");

const ToolGroup = types.ToolGroup;

/// Tool-surface profile chosen at startup. Drives registration-time filtering,
/// so a tool excluded by the active profile is never registered and is therefore
/// absent from both `tools/list` and a direct `tools/call`. Declared from the
/// smallest to the largest profile; each one contains every group of the
/// profiles declared before it.
pub const ToolProfile = enum {
    /// The everyday Zig development loop. Default.
    core,
    /// `core` plus source analysis and review: static analysis, zwanzig lint,
    /// public API lifecycle, CI report parsing, and trust/safety audits.
    standard,
    /// Every manifest tool group.
    full,
};

/// Profile registered when `--profile` is not given.
pub const default_profile: ToolProfile = .core;

/// Tool groups registered under the `core` profile. Chosen to cover the common
/// inner loop — discovery, build/test/check, formatting and edits, ZLS code
/// intelligence, docs, and agent workflow helpers — while dropping the heavier
/// static-analysis, release, profiling, observability, and dependency surfaces
/// that the larger profiles expose.
const core_groups = [_]ToolGroup{
    .discovery,
    .core_zig,
    .formatting_and_edits,
    .zls,
    .docs,
    .agent_workflows,
};

/// Groups `standard` adds on top of `core_groups`: the surfaces that read,
/// analyze, and review project source and its CI evidence. Toolchain and
/// environment management, dependencies, releases, profiling and performance,
/// runtime diagnostics, observability internals, and rollout stay `full`-only.
const standard_extra_groups = [_]ToolGroup{
    .static_analysis,
    .zwanzig,
    .api_lifecycle,
    .ci_artifacts,
    .trust_safety,
};

/// Returns whether a tool group is registered under the given profile.
/// `full` admits every group; `standard` admits the core and standard groups;
/// `core` admits only `core_groups`.
pub fn groupInProfile(group: ToolGroup, profile: ToolProfile) bool {
    return switch (profile) {
        .full => true,
        .standard => contains(&core_groups, group) or contains(&standard_extra_groups, group),
        .core => contains(&core_groups, group),
    };
}

/// Returns the smallest profile that registers `group`. Because profiles nest,
/// every larger profile registers it too.
pub fn minimalProfileFor(group: ToolGroup) ToolProfile {
    for (std.enums.values(ToolProfile)) |profile| {
        if (groupInProfile(group, profile)) return profile;
    }
    unreachable; // `full` admits every group.
}

/// Parses a `--profile` flag value into a `ToolProfile`, or null when the value
/// names no known profile (the caller maps null to a startup parse error).
pub fn parseProfile(value: []const u8) ?ToolProfile {
    return std.meta.stringToEnum(ToolProfile, value);
}

/// Returns the `--profile` spelling of a profile.
pub fn profileName(profile: ToolProfile) []const u8 {
    return @tagName(profile);
}

/// Returns whether `groups` lists `group`.
fn contains(groups: []const ToolGroup, group: ToolGroup) bool {
    for (groups) |candidate| {
        if (candidate == group) return true;
    }
    return false;
}
