//! Pins the MCP annotation derivations in annotations.zig: open-world tools,
//! read-only ZLS requests, non-destructive session-state tools, and
//! idempotency declared independently of read-only status.
const std = @import("std");

const manifest = @import("mod.zig");
const annotations = @import("annotations.zig");
const types = @import("types.zig");
const derivations = @import("derivations.zig");

/// Returns the derived annotations of a registered tool.
fn hintsOf(id: manifest.ToolId) annotations.Annotations {
    return annotations.annotationsFor(manifest.entryFor(id).meta);
}

test "tools that run project code, a user command, or a fetch reach an open world" {
    for (manifest.entries) |entry| {
        const risk = entry.risk;
        const hints = annotations.annotationsFor(entry.meta);
        errdefer std.debug.print("{s} has an inconsistent openWorldHint\n", .{entry.name});
        if (risk.executes_project_code or risk.executes_user_command) try std.testing.expect(hints.open_world);
        try std.testing.expectEqual(risk.open_world, hints.open_world);
    }
    // `zig build` may download missing packages; zig_zon_dep_sync runs `zig fetch`.
    try std.testing.expect(hintsOf(.zig_build).open_world);
    try std.testing.expect(hintsOf(.zig_test).open_world);
    try std.testing.expect(hintsOf(.zig_zon_dep_sync).open_world);
    try std.testing.expect(!manifest.riskFor(.zig_zon_dep_sync).executes_user_command);
    // Tracy capture connects to a caller-supplied address.
    try std.testing.expect(hintsOf(.zig_tracy_capture).open_world);
    // Local analysis and manifest-only dependency edits stay closed-world.
    try std.testing.expect(!hintsOf(.zig_allocations).open_world);
    try std.testing.expect(!hintsOf(.zig_deps_add).open_world);
    try std.testing.expect(!hintsOf(.zig_check).open_world);
}

test "ZLS read requests are read-only and non-destructive" {
    const reads = [_]manifest.ToolId{
        .zig_hover,               .zig_definition,        .zig_references,
        .zig_completion,          .zig_signature_help,    .zig_document_symbols,
        .zig_diagnostics,         .zig_rename,            .zig_code_actions,
        .zig_code_action_preview, .zig_workspace_symbols,
    };
    for (reads) |id| {
        const hints = hintsOf(id);
        errdefer std.debug.print("{s} is not advertised as a read\n", .{@tagName(id)});
        try std.testing.expect(derivations.isZlsReadRequest(manifest.planFor(id)));
        try std.testing.expect(hints.read_only);
        try std.testing.expect(!hints.destructive);
        try std.testing.expect(hints.idempotent);
        try std.testing.expect(!hints.open_world);
    }
    // Opening or changing a document is an explicit ZLS state change.
    try std.testing.expect(!derivations.isZlsReadRequest(manifest.planFor(.zig_document_open)));
    try std.testing.expect(!hintsOf(.zig_document_open).read_only);
    try std.testing.expect(!hintsOf(.zig_document_change).read_only);
}

test "session-state tools are neither read-only nor destructive" {
    const session_tools = [_]manifest.ToolId{
        .zigars_resource_subscribe, .zigars_resource_unsubscribe, .zigars_job_cancel,
        .zigars_roots_sync,         .zigars_workspace_select,
    };
    for (session_tools) |id| {
        const hints = hintsOf(id);
        errdefer std.debug.print("{s} has wrong session-state hints\n", .{@tagName(id)});
        try std.testing.expect(manifest.riskFor(id).mutates_session_state);
        try std.testing.expect(!hints.read_only);
        try std.testing.expect(!hints.destructive);
    }
    // Every subscribe call creates another record; unsubscribing twice does not.
    try std.testing.expect(!hintsOf(.zigars_resource_subscribe).idempotent);
    try std.testing.expect(hintsOf(.zigars_resource_unsubscribe).idempotent);
}

test "idempotency is declared per tool, independent of read-only status" {
    // Writers whose repeat converges are idempotent though not read-only.
    for ([_]manifest.ToolId{ .zig_format, .zig_organize_imports, .zigars_patch_session_apply, .zig_sbom, .zig_zon_dep_sync, .zig_document_change }) |id| {
        const hints = hintsOf(id);
        errdefer std.debug.print("{s} should be idempotent\n", .{@tagName(id)});
        try std.testing.expect(!hints.read_only);
        try std.testing.expect(hints.idempotent);
    }
    // Appends, new jobs, shifting line ranges, and project code are not.
    for ([_]manifest.ToolId{ .zigars_decision_record, .zigars_job_start, .zig_extract_decl, .zig_build, .zig_profile_run }) |id| {
        errdefer std.debug.print("{s} should not be idempotent\n", .{@tagName(id)});
        try std.testing.expect(!hintsOf(id).idempotent);
    }
}

test "derived annotations stay mutually consistent" {
    for (manifest.entries) |entry| {
        const hints = annotations.annotationsFor(entry.meta);
        errdefer std.debug.print("{s} has contradictory annotations\n", .{entry.name});
        // A read-only tool changes nothing, so it can neither destroy nor compound.
        if (hints.read_only) {
            try std.testing.expect(!hints.destructive);
            try std.testing.expect(hints.idempotent);
        }
        // Writing source or running project/user code is destructive.
        const risk = entry.risk;
        if (risk.writes_source or risk.executes_project_code or risk.executes_user_command) try std.testing.expect(hints.destructive);
    }
}
